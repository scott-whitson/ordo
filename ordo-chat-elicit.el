;;; ordo-chat-elicit.el --- Answer an agent's questions -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; An agent asks a structured question with an ACP `elicitation/create'
;; request: a `form' mode carries a schema of fields, and the agent waits
;; for an `accept', `decline' or `cancel' reply.  ordo advertises the
;; `form' capability at `initialize', so a bridged ask-the-user tool sends
;; its questions here rather than falling through to a permission request.
;;
;; With `ordo-chat-elicit-mode' on, the questions of every session queue
;; globally, oldest first, and a chat buffer draws each as a card.  When
;; the selected window shows a session with a pending question, its fields
;; are prompted in the minibuffer, one per question, in field order.  The
;; options are shown numbered; typing a number, or the candidate, picks
;; one, and any other input is the person's own typed answer.  A question
;; with options is answered either way: the pick goes in the question's
;; own field, the typed text in its `_custom' companion, and both may be
;; present.  A question without options is read by its type.
;;
;; Quitting a prompt with C-g cancels the elicitation.  C-c C-d inside the
;; prompt defers the whole form, leaving a one-line reminder under the
;; card naming C-c C-e (`ordo-chat-elicit-answer'), which reopens it.
;; Answering every question with nothing replies `decline'.  A session
;; that ends drops its questions.
;;
;; The mode never touches a permission request, and
;; `ordo-chat-permission-mode' never opens its menu for a question: the
;; two hold different entry types.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)
(require 'ordo-session)

(declare-function ordo-chat-buffer "ordo-chat")
(defvar ordo-chat--session)
(defvar ordo-chat-mode-map)

;;;; The queue

(cl-defstruct (ordo-chat-elicit--item
               (:constructor ordo-chat-elicit--item-make (session entry)))
  "A question: SESSION's `elicitation' ENTRY.
OVERLAY is the reminder of a deferred question."
  session entry overlay)

(defvar ordo-chat-elicit--queue nil
  "The questions waiting for an answer, oldest first.")

(defvar ordo-chat-elicit--current nil
  "The question being prompted, or nil.")

(defvar ordo-chat-elicit--timer nil
  "The pending check for a prompt to open, or nil.")

;;;; Reading a schema

(defun ordo-chat-elicit--titled-option (option)
  "Return OPTION, an ACP `EnumOption', as (:value :title :description)."
  (let ((value (plist-get option :const)))
    (list :value value
          :title (or (plist-get option :title) value)
          :description (plist-get option :description))))

(defun ordo-chat-elicit--bare-option (value)
  "Return VALUE, a bare enum value, as (:value :title :description)."
  (list :value value :title value :description nil))

(defun ordo-chat-elicit--options (schema)
  "Return SCHEMA's options, from `oneOf', `enum', `items.anyOf' or `items.enum'.
An untitled spelling, a bare enum, gets its value as its title."
  (let* ((items (plist-get schema :items))
         (titled (or (plist-get schema :oneOf)
                     (and (listp items) (plist-get items :anyOf))))
         (bare (or (plist-get schema :enum)
                   (and (listp items) (plist-get items :enum)))))
    (cond (titled (mapcar #'ordo-chat-elicit--titled-option (append titled nil)))
          (bare (mapcar #'ordo-chat-elicit--bare-option (append bare nil))))))

(defun ordo-chat-elicit--question (name custom schema)
  "Return the question for field NAME with SCHEMA.
CUSTOM is the name of its free-text companion field, or nil."
  (let ((type (plist-get schema :type)))
    (list :name name
          :custom custom
          :type type
          :multi (equal type "array")
          :title (plist-get schema :title)
          :description (plist-get schema :description)
          :options (ordo-chat-elicit--options schema))))

(defun ordo-chat-elicit--questions (schema)
  "Return SCHEMA's questions in field order.
Each is a plist (:name :custom :type :multi :title :description :options).
A field named `_custom' is the free-text companion of the question before
it, so it is folded into that question rather than prompted on its own."
  (let* ((props (plist-get schema :properties))
         ;; A JSON object's keys arrive as keywords, whose `symbol-name'
         ;; keeps the leading colon; the field name must not.
         (names (cl-loop for (name _value) on props by #'cddr
                         collect (string-remove-prefix ":" (symbol-name name))))
         questions)
    (cl-loop for (name value) on props by #'cddr
             for base = (string-remove-prefix ":" (symbol-name name))
             unless (string-suffix-p "_custom" base)
             do (let ((custom (concat base "_custom")))
                  (push (ordo-chat-elicit--question
                         base (and (member custom names) custom) value)
                        questions)))
    (nreverse questions)))

;;;; Rendering a question

(defun ordo-chat-elicit--candidate (option index)
  "Return OPTION's numbered candidate, at 1-based INDEX.
The number is first, so it is visible and can be typed to pick it."
  (let ((title (plist-get option :title))
        (description (plist-get option :description)))
    (string-join (delq nil (list (number-to-string index)
                                 (format "%s" title)
                                 (when description (format "— %s" description))))
                 "  ")))

(defun ordo-chat-elicit--candidates (options)
  "Return OPTIONS as numbered candidates, in order."
  (cl-loop for option in options for index from 1
           collect (ordo-chat-elicit--candidate option index)))

(defun ordo-chat-elicit--render-question (question)
  "Return QUESTION as a heading and its numbered options."
  (let ((title (plist-get question :title))
        (description (plist-get question :description))
        (options (plist-get question :options)))
    (string-join
     (delq nil (append (list title
                             (when (and description (not (equal description title)))
                               description))
                       (ordo-chat-elicit--candidates options)))
     "\n")))

(defun ordo-chat-elicit--prompt-text (question &optional message suffix)
  "Return QUESTION's minibuffer prompt.
MESSAGE, when given, is the question's text, and SUFFIX is appended
before the colon."
  (let ((title (plist-get question :title))
        (description (plist-get question :description)))
    (concat (or title message description "Answer") (or suffix "") ": ")))

;;;; Folding an answer

(defun ordo-chat-elicit--pick (question input)
  "Return the option INPUT names for QUESTION, or nil when it names none.
INPUT is matched, in order: an exact rendered candidate, so an option
titled \"2\" is picked by its title; then a bare in-range integer, as
the 1-based index; then nothing, so the input is the person's own
answer."
  (let* ((options (plist-get question :options))
         (text (string-trim input))
         (candidate (cl-loop for option in options for index from 1
                             when (equal text (ordo-chat-elicit--candidate option index))
                             return option))
         (number (and (string-match-p "\\`[0-9]+\\'" text)
                      (string-to-number text))))
    (or candidate
        (and number (> number 0) (<= number (length options))
             (nth (1- number) options)))))

(defun ordo-chat-elicit--fold (question input)
  "Return QUESTION's content entries for INPUT, a list of (FIELD . VALUE).
INPUT is a string for every type but `array', where it is a list of
strings.  A picked option goes under the question's own field, typed text
under its `_custom' companion.  A field whose type is unsupported is left
out rather than guessed."
  (let ((name (plist-get question :name))
        (custom (plist-get question :custom))
        (type (plist-get question :type))
        (options (plist-get question :options)))
    (cond
     ((and options (plist-get question :multi))
      (let* ((items (delq nil (mapcar #'string-trim (append input nil))))
             (picks (delq nil (mapcar (lambda (item)
                                        (ordo-chat-elicit--pick question item))
                                      items)))
             (typed (string-join (seq-remove (lambda (item)
                                               (ordo-chat-elicit--pick question item))
                                             items)
                                 ", "))
             (entries nil))
        (when picks
          (push (cons name (vconcat (mapcar (lambda (option)
                                              (plist-get option :value))
                                            picks)))
                entries))
        (when (and custom (not (string-empty-p typed)))
          (push (cons custom typed) entries))
        (nreverse entries)))
     (options
      (let* ((text (string-trim (format "%s" input)))
             (option (ordo-chat-elicit--pick question text)))
        (cond
         (option (list (cons name (plist-get option :value))))
         ((and custom (not (string-empty-p text))) (list (cons custom text)))
         (t nil))))
     ((equal type "string")
      (let ((text (string-trim (format "%s" input))))
        (unless (string-empty-p text) (list (cons name text)))))
     ((member type '("integer" "number"))
      (let ((text (string-trim (format "%s" input))))
        (when (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" text)
          (list (cons name (string-to-number text))))))
     ((equal type "boolean")
      (pcase (downcase (string-trim (format "%s" input)))
        ((or "y" "yes" "true" "t") (list (cons name t)))
        ((or "n" "no" "false" "f") (list (cons name :json-false)))
        (_ nil)))
     (t nil))))

(defun ordo-chat-elicit--plist (entries)
  "Return ENTRIES, an alist of (FIELD . VALUE), as a plist keyed by keyword."
  (cl-loop for (field . value) in entries
           append (list (intern (concat ":" field)) value)))

;;;; Prompting

(defvar ordo-chat-elicit--prompt-tag 'ordo-chat-elicit--defer
  "The tag `ordo-chat-elicit--defer' throws to leave a form for later.")

(defun ordo-chat-elicit--defer ()
  "Leave the elicitation being prompted, to answer later."
  (interactive)
  (throw ordo-chat-elicit--prompt-tag t))

(defun ordo-chat-elicit--read (reader)
  "Call READER, a minibuffer reader, with C-c C-d deferring the form."
  (minibuffer-with-setup-hook
      (lambda ()
        (let ((map (copy-keymap (current-local-map))))
          (define-key map (kbd "C-c C-d") #'ordo-chat-elicit--defer)
          (use-local-map map)))
    (funcall reader)))

(defun ordo-chat-elicit--ask (question &optional message)
  "Prompt for QUESTION and return its content entries.
MESSAGE, when given, is the question's own text.  Returns nil when the
question is left unanswered or its type is unsupported."
  (let ((type (plist-get question :type))
        (options (plist-get question :options)))
    (cond
     ((and options (plist-get question :multi))
      (ordo-chat-elicit--fold
       question
       (ordo-chat-elicit--read
        (lambda ()
          (completing-read-multiple
           (ordo-chat-elicit--prompt-text question message " (comma-separated)")
           (ordo-chat-elicit--candidates options) nil nil)))))
     (options
      (ordo-chat-elicit--fold
       question
       (ordo-chat-elicit--read
        (lambda ()
          (completing-read (ordo-chat-elicit--prompt-text question message)
                           (ordo-chat-elicit--candidates options) nil nil)))))
     ((equal type "string")
      (ordo-chat-elicit--fold
       question
       (ordo-chat-elicit--read
        (lambda () (read-string (ordo-chat-elicit--prompt-text question message))))))
     ((member type '("integer" "number"))
      (ordo-chat-elicit--fold
       question
       (ordo-chat-elicit--read
        (lambda ()
          (format "%s" (read-number (ordo-chat-elicit--prompt-text question message)))))))
     ((equal type "boolean")
      (ordo-chat-elicit--fold
       question
       (ordo-chat-elicit--read
        (lambda () (read-string (ordo-chat-elicit--prompt-text question message " (yes/no)"))))))
     (t nil))))

(defun ordo-chat-elicit--prompt (item)
  "Prompt for ITEM's questions and answer its session.
Quitting a prompt, or an error while reading one, cancels the
elicitation, so its request never stays held.  Deferring returns non-nil
so the caller leaves a reminder.  Leaving every question empty declines."
  (catch ordo-chat-elicit--prompt-tag
    (condition-case nil
        (let* ((session (ordo-chat-elicit--item-session item))
               (entry (ordo-chat-elicit--item-entry item))
               (questions (ordo-chat-elicit--questions (plist-get entry :schema)))
               (message (and (= 1 (length questions)) (plist-get entry :message)))
               (entries nil))
          (dolist (question questions)
            (setq entries (append entries (ordo-chat-elicit--ask question message))))
          (if entries
              (ordo-session-answer-elicitation session "accept"
                                               (ordo-chat-elicit--plist entries))
            (ordo-session-answer-elicitation session "decline" nil))
          nil)
      ((quit error)
       (ordo-session-answer-elicitation
        (ordo-chat-elicit--item-session item) "cancel" nil)
       nil))))

;;;; Keeping the queue in step

(defun ordo-chat-elicit--drop (pred)
  "Remove the queued questions PRED holds for, with their reminders."
  (dolist (item (seq-filter pred ordo-chat-elicit--queue))
    (ordo-chat-elicit--unremind item))
  (setq ordo-chat-elicit--queue (seq-remove pred ordo-chat-elicit--queue)))

(defun ordo-chat-elicit--on-event (session event entry)
  "Keep the queue in step with SESSION's EVENT on ENTRY."
  (pcase event
    ((or 'entry-added 'entry-updated)
     (when (eq (plist-get entry :type) 'elicitation)
       (if (plist-get entry :answer)
           (ordo-chat-elicit--drop
            (lambda (item) (eq (ordo-chat-elicit--item-entry item) entry)))
         (when (eq event 'entry-added)
           (setq ordo-chat-elicit--queue
                 (append ordo-chat-elicit--queue
                         (list (ordo-chat-elicit--item-make session entry))))
           (ordo-chat-elicit--schedule)))))
    ('ended
     (ordo-chat-elicit--drop
      (lambda (item) (eq (ordo-chat-elicit--item-session item) session)))))
  ;; The chat buffer may have redrawn a card under its reminder.
  (dolist (item ordo-chat-elicit--queue)
    (when (and (eq (ordo-chat-elicit--item-session item) session)
               (ordo-chat-elicit--item-overlay item))
      (ordo-chat-elicit--remind item))))

;;;; Reminders

(defun ordo-chat-elicit--card-end (item)
  "Return where ITEM's card ends in its chat buffer, which is current."
  (let ((suffix (format "-elicit-%s"
                        (plist-get (ordo-chat-elicit--item-entry item) :id))))
    (save-excursion
      (goto-char (point-max))
      (when-let* ((match (text-property-search-backward
                          'ordo-ui-state suffix
                          (lambda (suffix state)
                            (string-suffix-p suffix (or (map-elt state :qualified-id) ""))))))
        (prop-match-end match)))))

(defun ordo-chat-elicit--remind (item)
  "Draw, or redraw, the reminder of deferred ITEM under its card."
  (ordo-chat-elicit--unremind item)
  (when-let* ((buffer (ordo-chat-buffer (ordo-chat-elicit--item-session item))))
    (with-current-buffer buffer
      (when-let* ((end (ordo-chat-elicit--card-end item)))
        (let ((overlay (make-overlay end end)))
          (overlay-put overlay 'ordo-chat-elicit t)
          (overlay-put overlay 'after-string
                       (concat "\n    "
                               (propertize
                                (substitute-command-keys
                                 "Question deferred: \\<ordo-chat-mode-map>\\[ordo-chat-elicit-answer] answers it")
                                'face 'ordo-warning)))
          (setf (ordo-chat-elicit--item-overlay item) overlay))))))

(defun ordo-chat-elicit--unremind (item)
  "Remove ITEM's reminder, if it has one."
  (when-let* ((overlay (ordo-chat-elicit--item-overlay item)))
    (delete-overlay overlay)
    (setf (ordo-chat-elicit--item-overlay item) nil)))

;;;; Opening a prompt

(defun ordo-chat-elicit--schedule (&rest _)
  "Check soon, outside any hook or process filter, for a prompt to open."
  (unless ordo-chat-elicit--timer
    (setq ordo-chat-elicit--timer
          (run-at-time 0 nil #'ordo-chat-elicit--check))))

(defun ordo-chat-elicit--check ()
  "Prompt for the oldest question the selected window's buffer shows.
A deferred question waits for C-c C-e."
  (setq ordo-chat-elicit--timer nil)
  (unless ordo-chat-elicit--current
    (let ((buffer (window-buffer (selected-window))))
      (when-let* ((item (seq-find (lambda (item)
                                    (and (not (ordo-chat-elicit--item-overlay item))
                                         (eq (ordo-chat-buffer
                                              (ordo-chat-elicit--item-session item))
                                             buffer)))
                                  ordo-chat-elicit--queue)))
        (ordo-chat-elicit--open item)))))

(defun ordo-chat-elicit--open (item)
  "Prompt for ITEM and answer its session, leaving a reminder on deferral.
The current question is cleared on every exit, an error included, so a
later question is not deadlocked behind it."
  (setq ordo-chat-elicit--current item)
  (unwind-protect
      (when (ordo-chat-elicit--prompt item)
        (ordo-chat-elicit--remind item))
    (setq ordo-chat-elicit--current nil))
  (ordo-chat-elicit--schedule))

;;;; Commands

(defun ordo-chat-elicit--item-for (session)
  "Return the queued question of SESSION, making one from its head."
  (or (seq-find (lambda (item)
                  (eq (ordo-chat-elicit--item-session item) session))
                ordo-chat-elicit--queue)
      (when-let* ((head (car (ordo-session-elicitations session))))
        (ordo-chat-elicit--item-make
         session
         (seq-find (lambda (entry) (eql (plist-get entry :id) (plist-get head :entry-id)))
                   (ordo-session-entries session))))))

(defun ordo-chat-elicit-answer ()
  "Answer this chat buffer's pending question in the minibuffer."
  (interactive)
  (unless (car (ordo-session-elicitations ordo-chat--session))
    (user-error "No question is pending"))
  (let ((item (ordo-chat-elicit--item-for ordo-chat--session)))
    (ordo-chat-elicit--unremind item)
    (ordo-chat-elicit--open item)))

;;;; The mode

;;;###autoload
(define-minor-mode ordo-chat-elicit-mode
  "Answer agents' questions from the minibuffer.
While on, elicitation requests from every session queue globally, and
when the selected window shows a session with a pending question its
fields are prompted in the minibuffer, one per question."
  :global t
  :group 'ordo
  (ordo-chat-elicit--drop #'always)
  (setq ordo-chat-elicit--current nil)
  (if ordo-chat-elicit-mode
      (progn
        ;; After the chat buffers' own subscribers, so a card is drawn
        ;; before its reminder looks for it.
        (add-hook 'ordo-session-events-functions #'ordo-chat-elicit--on-event 90)
        (add-hook 'window-selection-change-functions #'ordo-chat-elicit--schedule))
    (remove-hook 'ordo-session-events-functions #'ordo-chat-elicit--on-event)
    (remove-hook 'window-selection-change-functions #'ordo-chat-elicit--schedule)))

(provide 'ordo-chat-elicit)
;;; ordo-chat-elicit.el ends here
