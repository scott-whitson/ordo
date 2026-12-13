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
;; A question with choices does not always arrive as an elicitation.
;; pi's `select' reaches a client over `session/request_permission', with
;; one option per choice and every one of them `allow_once': there is
;; nothing to permit, so nothing is refused, and rendering that as the
;; allow/reject decision menu would be wrong.  Such a request is a
;; question here, asked in the same numbered prompt, and the reply names
;; the chosen row's own option id.  Its free-text half is pi's own last
;; choice ("N. Type something."): taking it makes pi ask an
;; `elicitation/create' of its own, which this file answers like any
;; other question.
;;
;; Quitting a prompt with C-g cancels the elicitation.  C-c C-d inside the
;; prompt defers the whole form, leaving a one-line reminder under the
;; card naming C-c C-e (`ordo-chat-elicit-answer'), which reopens it.
;; Answering every question with nothing replies `decline'.  A session
;; that ends drops its questions.
;;
;; `ordo-chat-permission-mode' never opens its menu for a question: a
;; request whose options are a question's choices is not queued for it.
;; A real permission request is untouched by this file.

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
  "A question: SESSION's ENTRY, an elicitation or a question-shaped permission.
OVERLAY is the reminder of a deferred question."
  session entry overlay)

(defconst ordo-chat-elicit--choice-field "_choice"
  "The field a question-shaped permission's answer is folded into.
Its value is the chosen option's own id, which the permission reply
carries.  The name is local to this file: a permission sends no content.")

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

(defun ordo-chat-elicit--choices-p (options)
  "Return non-nil when OPTIONS are a question's choices, not a permission's.
A permission request offers a reject variant, because there is something
to refuse.  A question's choices are all the same allow-once kind,
because there is nothing to permit: that is how pi's `select' reaches a
client over the permission channel."
  (let ((kinds (delq nil (mapcar (lambda (option) (plist-get option :kind))
                                 (append options nil)))))
    (and kinds (seq-every-p (lambda (kind) (equal kind "allow_once")) kinds))))

(defun ordo-chat-elicit--permission-question (entry)
  "Return permission ENTRY, a question with choices, as a question.
Its rows are pi's own option names, which pi already numbers, and each
row's value is that option's id, so the reply names the row the person
picked rather than the first of its kind."
  (let ((tool (plist-get entry :toolCall)))
    (list :name ordo-chat-elicit--choice-field
          :custom nil
          :type "string"
          :multi nil
          :title (or (plist-get tool :title) (plist-get entry :title) "Question")
          :description nil
          :options (mapcar (lambda (option)
                             (list :value (plist-get option :optionId)
                                   :title (plist-get option :name)
                                   :description nil))
                           (append (plist-get entry :options) nil)))))

(defun ordo-chat-elicit--entry-questions (entry)
  "Return ENTRY's questions: a schema's, or a question-shaped permission's."
  (if (eq (plist-get entry :type) 'permission)
      (list (ordo-chat-elicit--permission-question entry))
    (ordo-chat-elicit--questions (plist-get entry :schema))))

(defun ordo-chat-elicit--question-entry-p (entry)
  "Return non-nil when ENTRY is a question to be asked in a prompt.
Every elicitation is; a permission request is when its options are a
question's choices."
  (or (eq (plist-get entry :type) 'elicitation)
      (and (eq (plist-get entry :type) 'permission)
           (ordo-chat-elicit--choices-p (plist-get entry :options)))))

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
  "Call READER, a minibuffer reader, with \\[ordo-chat-elicit--defer] deferring the form."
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

(defun ordo-chat-elicit--answer-permission (session entry entries)
  "Answer SESSION's permission ENTRY with ENTRIES, the prompt's answer.
ENTRIES holds the chosen row's option id under
`ordo-chat-elicit--choice-field', or nothing when the person gave no
choice.  A question's choices all carry one kind, so the permission path
-- which answers by kind -- cannot tell them apart; the request is
narrowed to the chosen option for that reply, and to none of them when
there is no choice, which the path sends as `cancelled'.  The reply on
the wire is the one the path already builds."
  (let* ((id (cdr (assq ordo-chat-elicit--choice-field entries)))
         (option (cl-find id (append (plist-get entry :options) nil)
                          :test #'equal
                          :key (lambda (o) (plist-get o :optionId))))
         (head (car (ordo-session-permissions session))))
    (when (and head (eql (plist-get head :entry-id) (plist-get entry :id)))
      (setcar (ordo-session-permissions session)
              (plist-put (copy-sequence head) :request
                         (plist-put (copy-sequence (plist-get head :request))
                                    :options (and option (list option)))))
      (ordo-session-answer session 'allow))))

(defun ordo-chat-elicit--answer-elicitation (session entry action content)
  "Answer SESSION's elicitation ENTRY with ACTION and CONTENT.
Only while ENTRY is still the head of SESSION's elicitations: a prompt
can outlive its question, when the turn ends while it is open, and its
answer must not go to the question asked after it."
  (when (eql (plist-get (car (ordo-session-elicitations session)) :entry-id)
             (plist-get entry :id))
    (ordo-session-answer-elicitation session action content)))

(defun ordo-chat-elicit--prompt (item)
  "Prompt for ITEM's questions and answer its session.
An elicitation's questions come from its schema and are answered over the
elicitation channel.  A permission request that is a question with
choices is answered over the permission channel, with the picked row's
own option id.  Quitting a prompt, or an error while reading one,
cancels the ask, so its request never stays held.  Deferring returns
non-nil so the caller leaves a reminder.  Leaving every question empty
declines an elicitation, and cancels a question-shaped permission: the
agent hears that no choice was made, which is what pi's own dismissal
means."
  (let ((session (ordo-chat-elicit--item-session item))
        (entry (ordo-chat-elicit--item-entry item))
        (permission (eq (plist-get (ordo-chat-elicit--item-entry item) :type)
                        'permission)))
    (catch ordo-chat-elicit--prompt-tag
      (condition-case nil
          (let* ((questions (ordo-chat-elicit--entry-questions entry))
                 (message (and (= 1 (length questions)) (plist-get entry :message)))
                 (entries nil))
            (dolist (question questions)
              (setq entries (append entries (ordo-chat-elicit--ask question message))))
            (if permission
                (ordo-chat-elicit--answer-permission session entry entries)
              (if entries
                  (ordo-chat-elicit--answer-elicitation
                   session entry "accept" (ordo-chat-elicit--plist entries))
                (ordo-chat-elicit--answer-elicitation session entry "decline" nil)))
            nil)
        ((quit error)
         (if permission
             (ordo-chat-elicit--answer-permission session entry nil)
           (ordo-chat-elicit--answer-elicitation session entry "cancel" nil))
         nil)))))

;;;; Keeping a queue in step
;;
;; The questions here and the requests of `ordo-chat-permission' wait the
;; same way: one global queue each, an item per card, a reminder under a
;; deferred card.  These helpers serve both, so each takes the variable
;; that holds its queue.

(defun ordo-chat-elicit--drop-from (queue pred)
  "Remove from the list in variable QUEUE the items PRED holds for.
Their reminders go with them."
  (dolist (item (seq-filter pred (symbol-value queue)))
    (ordo-chat-elicit--unremind item))
  (set queue (seq-remove pred (symbol-value queue))))

(defun ordo-chat-elicit--track (queue session event entry wanted schedule remind)
  "Keep the list in variable QUEUE in step with SESSION's EVENT on ENTRY.
WANTED is non-nil when ENTRY is one of this queue's.  An answered entry
leaves the queue, and so does everything of a session that ended.  An
entry just shown joins it, once: the same entry twice -- an update, or a
redraw -- does not make a second item.  SCHEDULE is then called to open
it.  REMIND redraws the reminder of a deferred item, which the chat
buffer may have redrawn the card under."
  (pcase event
    ((or 'entry-added 'entry-updated)
     (when wanted
       (cond
        ((plist-get entry :answer)
         (ordo-chat-elicit--drop-from
          queue (lambda (item) (eq (ordo-chat-elicit--item-entry item) entry))))
        ((and (eq event 'entry-added)
              (not (seq-some (lambda (item)
                               (and (eq (ordo-chat-elicit--item-session item) session)
                                    (eql (plist-get (ordo-chat-elicit--item-entry item) :id)
                                         (plist-get entry :id))))
                             (symbol-value queue))))
         (set queue (append (symbol-value queue)
                            (list (ordo-chat-elicit--item-make session entry))))
         (funcall schedule)))))
    ('ended
     (ordo-chat-elicit--drop-from
      queue (lambda (item) (eq (ordo-chat-elicit--item-session item) session)))))
  (dolist (item (symbol-value queue))
    (when (and (eq (ordo-chat-elicit--item-session item) session)
               (ordo-chat-elicit--item-overlay item))
      (funcall remind item))))

(defun ordo-chat-elicit--next (queue buffer)
  "Return the oldest item of the list QUEUE that BUFFER shows, or nil.
A deferred item, which has a reminder, waits for its own key."
  (seq-find (lambda (item)
              (and (not (ordo-chat-elicit--item-overlay item))
                   (eq (ordo-chat-buffer (ordo-chat-elicit--item-session item)) buffer)))
            queue))

(defun ordo-chat-elicit--drop (pred)
  "Remove the queued questions PRED holds for, with their reminders."
  (ordo-chat-elicit--drop-from 'ordo-chat-elicit--queue pred))

(defun ordo-chat-elicit--on-event (session event entry)
  "Keep the queue in step with SESSION's EVENT on ENTRY."
  (ordo-chat-elicit--track 'ordo-chat-elicit--queue session event entry
                           (ordo-chat-elicit--question-entry-p entry)
                           #'ordo-chat-elicit--schedule #'ordo-chat-elicit--remind))

;;;; Reminders

(defun ordo-chat-elicit--card-end (item)
  "Return where ITEM's card ends in its chat buffer, which is current.
A permission request, question-shaped or not, is drawn on its card slot,
so its reminder is attached there; see `ordo-chat--draw-permission-card'."
  (let* ((entry (ordo-chat-elicit--item-entry item))
         (tool (plist-get entry :toolCall))
         (suffix (if (eq (plist-get entry :type) 'permission)
                     (format "-permission-%s"
                             (or (plist-get tool :toolCallId) (format "entry-%s"
                                                                      (plist-get entry :id))))
                   (format "-elicit-%s" (plist-get entry :id)))))
    (save-excursion
      (goto-char (point-max))
      (when-let* ((match (text-property-search-backward
                          'ordo-ui-state suffix
                          (lambda (suffix state)
                            (string-suffix-p suffix (or (map-elt state :qualified-id) ""))))))
        (prop-match-end match)))))

(defun ordo-chat-elicit--remind-with (item tag text)
  "Draw, or redraw, the reminder of deferred ITEM under its card.
TAG is the overlay property that marks it and TEXT what it says, with
its keys still to be substituted."
  (ordo-chat-elicit--unremind item)
  (when-let* ((buffer (ordo-chat-buffer (ordo-chat-elicit--item-session item))))
    (with-current-buffer buffer
      (when-let* ((end (ordo-chat-elicit--card-end item)))
        (let ((overlay (make-overlay end end)))
          (overlay-put overlay tag t)
          (overlay-put overlay 'after-string
                       (concat "\n    "
                               (propertize (substitute-command-keys text)
                                           'face 'ordo-warning)))
          (setf (ordo-chat-elicit--item-overlay item) overlay))))))

(defun ordo-chat-elicit--remind (item)
  "Draw, or redraw, the reminder of deferred ITEM under its card."
  (ordo-chat-elicit--remind-with
   item 'ordo-chat-elicit
   "Question deferred: \\<ordo-chat-mode-map>\\[ordo-chat-elicit-answer] answers it"))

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
A deferred question waits for \\[ordo-chat-elicit-answer]."
  (setq ordo-chat-elicit--timer nil)
  (unless ordo-chat-elicit--current
    (when-let* ((item (ordo-chat-elicit--next ordo-chat-elicit--queue
                                              (window-buffer (selected-window)))))
      (ordo-chat-elicit--open item))))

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

(defun ordo-chat-elicit--pending-p (session)
  "Return non-nil when SESSION has a question waiting for an answer.
That is a pending elicitation, or a permission request whose options are
a question's choices."
  (or (car (ordo-session-elicitations session))
      (when-let* ((head (car (ordo-session-permissions session))))
        (ordo-chat-elicit--choices-p (plist-get head :options)))))

(defun ordo-chat-elicit--item-for (session)
  "Return the queued question of SESSION, making one from its head."
  (or (seq-find (lambda (item)
                  (eq (ordo-chat-elicit--item-session item) session))
                ordo-chat-elicit--queue)
      (when-let* ((head (car (ordo-session-elicitations session))))
        (ordo-chat-elicit--item-make
         session
         (seq-find (lambda (entry) (eql (plist-get entry :id) (plist-get head :entry-id)))
                   (ordo-session-entries session))))
      (let ((permission (car (ordo-session-permissions session))))
        (when (and permission
                   (ordo-chat-elicit--choices-p (plist-get permission :options)))
          (let ((entry (seq-find (lambda (e) (eql (plist-get e :id)
                                                 (plist-get permission :entry-id)))
                                 (ordo-session-entries session))))
            (when entry (ordo-chat-elicit--item-make session entry)))))))

(defun ordo-chat-elicit-answer ()
  "Answer this chat buffer's pending question in the minibuffer.
A question that travelled as a permission request is asked the same way."
  (interactive)
  (unless (ordo-chat-elicit--pending-p ordo-chat--session)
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
