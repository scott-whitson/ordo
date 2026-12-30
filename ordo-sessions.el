;;; ordo-sessions.el --- start and manage agent sessions from Emacs -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The commands a person types.  `ordo-session-new' makes a session, starts
;; its agent and shows its chat buffer.  It lives apart from `ordo-session'
;; because it must know the ACP backend, which the session model must not.
;;
;; A backend is chosen by name.  `ordo-session-backends' maps a name to a
;; command, and this file is the one place that turns the pair into an
;; `ordo-acp-backend'.  A plain `ordo-session-new' asks nothing: it repeats
;; the agent and model used last, and before any uses the project's backend
;; (`ordo-session-project-backends', else `ordo-session-default-backend').
;; A prefix argument picks an agent and model, then a directory.
;;
;; `ordo-sessions' shows a side pane of every session, grouped by project.
;; The pane is a view: it reads sessions through `ordo-session-all' and
;; subscribes to `ordo-session-events-functions', and never touches a
;; session's private state.  A row is three cells and no more: the status
;; mark, the session's title, and how long ago it last changed.  Nothing
;; in a row is a file read; the one read a redraw makes is the store's
;; own directory, to pick up a transcript the database has no row for
;; (`ordo-session-adopt-transcripts').  Sessions are ordered by when they
;; were created, newest first, within a project and for the projects
;; themselves, so a row stays where it is while its session works.  Events arrive
;; in bursts (one per streamed chunk), so the subscriber only arms a short
;; idle timer and the redraw happens once.  An event does not say that a
;; status changed, only that something might have, so the redraw reads
;; every status afresh.
;;
;; A session titled NAME@PROJECT is a crew member's.  Those sit under one
;; Crews heading after the projects, folded until TAB or RET opens it.  The
;; sessions of an agent in `ordo-sessions-fold-backends' get such a heading
;; of their own, named after the agent.

;;; Code:

(require 'ordo-session)
(require 'ordo-acp)
(require 'ordo-chat)
(require 'project)
(require 'cl-lib)
(require 'subr-x)

(defun ordo-session--root (dir)
  "Return DIR as an absolute directory name with a trailing slash."
  (file-name-as-directory (expand-file-name dir)))

(defun ordo-session-backend-for (project)
  "Return the name of the backend PROJECT's sessions use.
That is the entry of `ordo-session-project-backends' for PROJECT's root,
else `ordo-session-default-backend'."
  (let ((root (ordo-session--root project)))
    (or (cdr (cl-find root ordo-session-project-backends
                      :key (lambda (cell) (ordo-session--root (car cell)))
                      :test #'equal))
        ordo-session-default-backend)))

;; The pane buffer's `default-directory' is that of whichever buffer first
;; made the pane, so it says nothing about where the person is working.
(defun ordo-session--project-to-offer ()
  "Return the project directory a new session starts in.
In the sessions pane that is the project of the row at point (a heading's
directory, or a session's project), else of the buffer in the selected
non-side window.  Elsewhere it is the current buffer's.  The project is
the directory's project root, else the directory itself."
  (let* ((in-pane (derived-mode-p 'ordo-sessions-mode))
         (row (and in-pane (tabulated-list-get-id)))
         (row-project (cond ((ordo-session-p row) (ordo-session-project row))
                            ((stringp row) row)))
         (window (and in-pane (ordo-sessions--main-window)))
         (dir (if window
                  (buffer-local-value 'default-directory (window-buffer window))
                default-directory)))
    (or row-project (ordo-session--project-of dir))))

(defun ordo-session--project-of (dir)
  "Return DIR's project root, else DIR, as an absolute directory name."
  (ordo-session--root (let ((default-directory (ordo-session--root dir)))
                       (if-let* ((current (project-current)))
                           (project-root current)
                         default-directory))))

;;;;; Agents and their models
;;
;; The agent cache (`ordo-session--agents', in ordo-session.el) holds each
;; agent's models and the agent and model used last.  The C-u picker offers
;; the cached pairs; a plain `ordo-session-new' repeats the last one.

(defun ordo-session--installed-p (name)
  "Return non-nil when agent NAME can start.
That is a provider in `ordo-session-providers', which needs no program,
or an agent in `ordo-session-backends' whose program is on PATH."
  (or (and (assoc name ordo-session-providers) t)
      (let ((program (cadr (assoc name ordo-session-backends))))
        (and program (executable-find program)))))

(defun ordo-session--pick-agent ()
  "Read an agent and model, and return (NAME . MODEL), MODEL nil for default.
The choices are every installed agent's default and its cached models,
then each provider's models: its `:models', else the cached ones, as a
native session's start prefers them.  A
provider whose list is not known yet, because no session of it has
started, offers its default, which takes the first model it serves."
  (let* ((cache (plist-get (ordo-session--agents) :models))
         (pairs (lambda (name models)
                  (mapcar (lambda (model)
                            (cons (format "%s · %s" name model) (cons name model)))
                          models)))
         (choices
          (append
           (cl-loop for (name) in ordo-session-backends
                    when (ordo-session--installed-p name)
                    collect (cons (format "%s · default" name) (cons name nil))
                    and append (funcall pairs name (cdr (assoc name cache))))
           (cl-loop for (name . spec) in ordo-session-providers
                    for models = (or (plist-get spec :models) (cdr (assoc name cache)))
                    append (if models
                               (funcall pairs name models)
                             (list (cons (format "%s · default" name) (cons name nil)))))))
         (last (plist-get (ordo-session--agents) :last))
         (default (car (rassoc last choices))))
    (unless choices
      (user-error "No agent in `ordo-session-backends' is on PATH"))
    (cdr (assoc (completing-read "Agent: " choices nil t nil nil default)
                choices))))

;;;###autoload
(defun ordo-session-new (&optional pick backend project model)
  "Start an agent session and show its chat buffer.
It starts at once, in the current project, with the agent and model
used last; before any, with the project's backend (see
`ordo-session-backend-for') and that agent's default model.
With prefix argument PICK, choose an agent and model, then a directory.
BACKEND, a name in `ordo-session-backends', with MODEL, a model id or nil
for the agent's default, and PROJECT, a directory, override the choices.
The title is the project's directory name until the first prompt names the
session, or until the agent sends a title of its own; see
`ordo-session--name-from-prompt'.  Return the chat buffer."
  (interactive "P")
  (let* ((choice (cond (backend (cons backend model))
                       (pick (ordo-session--pick-agent))))
         (project (cond (project)
                        (pick (ordo-session--project-of
                               (read-directory-name
                                (format "Start %s in: " (car choice))
                                (ordo-session--project-to-offer) nil t)))
                        (t (ordo-session--project-to-offer))))
         (_ (unless (file-directory-p project)
              (user-error "No such project directory: %s" project)))
         (last (plist-get (ordo-session--agents) :last))
         (choice (or choice
                     (and (ordo-session--installed-p (car last)) last)
                     (list (ordo-session-backend-for project))))
         (name (car choice))
         (backend (ordo-session-make-backend name))
         (_ (unless (ordo-session--installed-p name)
              (user-error "Cannot start %s: `%s' is not on PATH (see `ordo-session-backends')"
                          name (cadr (assoc name ordo-session-backends)))))
         (session (ordo-session-create
                   backend project
                   (file-name-nondirectory
                    (directory-file-name (expand-file-name project))))))
    (setf (ordo-session-model session) (cdr choice))
    (puthash session (cdr choice) ordo-session--started)
    (ordo-backend-start backend session)
    ;; After the start, which a failed write must not prevent.  An agent
    ;; that never reports a model would otherwise leave no last-used.
    (ordo-session--agents-put :last choice)
    (let ((buffer (condition-case err
                      (ordo-chat-open session)
                    ;; With no buffer and no row, nothing could end it.
                    (error (ordo-session--forget-blank session)
                           (signal (car err) (cdr err))))))
      (pop-to-buffer buffer)
      buffer)))

(defun ordo-session--forget-blank (session)
  "End SESSION and drop its record, if it is blank."
  (when (ordo-session-blank-p session)
    (when (ordo-session-running-p session)
      (ordo-session-end session))
    (remhash (ordo-session-id session) ordo-session--registry)))

;;;; The sessions pane

(defconst ordo-sessions--buffer-name "*ordo sessions*")

(defconst ordo-sessions--marks
  '((working . "●") (needs-you . "◐") (idle . "○")
    (done . "✓") (failed . "✗") (starting . "…"))
  "The mark column for each session status.")

(defvar ordo-sessions--loaded nil
  "Non-nil once the stored sessions have been registered in this Emacs.")

(defvar ordo-sessions--timer nil
  "The pending timer that will redraw the pane, or nil.")

(defconst ordo-sessions--redraw-interval 1.0
  "The least number of seconds between two redraws events ask for.
An agent that streams sends an event burst many times a second, and a
redraw sorts and prints every session.")

(defvar ordo-sessions--redrawn 0
  "When `ordo-sessions--refresh' last redrew the pane, as `float-time'.")

(defvar ordo-sessions--listed nil
  "The session directory and its modification time when it was last read.
A redraw reads the directory again only when one of them has moved; nil
makes the next redraw read it whatever they are.")

(defvar ordo-sessions-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map "c" #'ordo-session-new)
    (define-key map (kbd "RET") #'ordo-sessions-open)
    (define-key map (kbd "TAB") #'ordo-sessions-toggle-fold)
    ;; Meow's motion state takes `j' and `k' for the same moves before
    ;; this map sees them, so ending a session is `x'.
    (define-key map "j" #'next-line)
    (define-key map "k" #'previous-line)
    (define-key map "x" #'ordo-sessions-end)
    (define-key map "R" #'ordo-sessions-rename)
    (define-key map "d" #'ordo-sessions-delete)
    (define-key map "m" #'ordo-session-distill)
    map)
  "Keymap for `ordo-sessions-mode'; `g' comes from `tabulated-list-mode'.")

(defconst ordo-sessions--width 24
  "The pane's width: columns of 1, 16 and 4, and one of padding beside each.
It is the width of the text area, so a fringe, a margin or a divider
takes nothing from the age column.")

(define-derived-mode ordo-sessions-mode tabulated-list-mode "ordo sessions"
  "Major mode listing every agent session, grouped by project."
  ;; Three columns and no more: the mark, the title, and the age.
  ;; The title column fits "New home session", the longest start row, and
  ;; four columns hold an age up to 999 days.  The pane's width is their
  ;; sum with the padding: see `ordo-sessions--width'.  A vector is
  ;; self-quoting, so the format is built here.
  (setq tabulated-list-format (vector (list "" 1 nil)
                                      (list "Session" 16 nil)
                                      (list "Age" 4 nil))
        tabulated-list-padding 1
        tabulated-list-entries #'ordo-sessions--rows)
  ;; Line numbers would take columns the age needs.
  (display-line-numbers-mode -1)
  (tabulated-list-init-header)
  ;; `g' reads the directory whatever its stamp says.
  (add-hook 'tabulated-list-revert-hook #'ordo-sessions--forget-listing nil t)
  (add-hook 'kill-buffer-hook #'ordo-sessions--unsubscribe nil t))

(defun ordo-sessions--forget-listing ()
  "Make the next redraw read `ordo-session-directory' again."
  (setq ordo-sessions--listed nil))

(defun ordo-sessions--adopt ()
  "Adopt the transcripts the database does not know, if the store changed.
A file added, removed or renamed moves the directory's modification
time, so a redraw with the same stamp as the last costs one `stat' and
lists nothing.  A file edited in place does not move it: `g' reads the
directory regardless."
  (let ((stamp (cons ordo-session-directory
                     (file-attribute-modification-time
                      (file-attributes ordo-session-directory)))))
    (unless (equal stamp ordo-sessions--listed)
      (ordo-session-adopt-transcripts)
      (setq ordo-sessions--listed stamp))))

(defun ordo-sessions--newer-p (a b)
  "Return non-nil when session A was created after session B.
The order uses the creation time, which never moves.  Every event moves
the last-change time, so two busy sessions ordered by it swap rows."
  (> (ordo-session-created a) (ordo-session-created b)))

(defun ordo-sessions--newest (sessions)
  "Return the creation time of the newest of SESSIONS."
  (apply #'max (mapcar #'ordo-session-created sessions)))

(defun ordo-sessions--sort-group (sessions)
  "Return SESSIONS, a project's group, newest created first."
  (sort (copy-sequence sessions) #'ordo-sessions--newer-p))

(defun ordo-sessions--age (session)
  "Return how long ago SESSION last changed, as a short string."
  (let* ((ago (- (float-time) (ordo-session-modified session)))
         (seconds (max 0 (round ago))))
    (cond ((< seconds 60) (format "%ds" seconds))
          ((< seconds 3600) (format "%dm" (/ seconds 60)))
          ((< seconds 86400) (format "%dh" (/ seconds 3600)))
          (t (format "%dd" (/ seconds 86400))))))

(defvar ordo-sessions--ending nil
  "The session `ordo-sessions-end' is ending now, or nil.")

(defun ordo-sessions--row (session)
  "Return the `tabulated-list-entries' entry for SESSION.
Its three cells are the status mark, the title and the age.  The session
being ended has the mark ⊘ and a struck-out title."
  (let ((ending (eq session ordo-sessions--ending))
        (title (ordo-session-title session)))
    (list session
          (vector (if ending "⊘"
                    (alist-get (ordo-session-status session) ordo-sessions--marks "?"))
                  (if ending
                      (propertize title 'face '(:inherit shadow :strike-through t))
                    title)
                  (ordo-sessions--age session)))))

;; The pane is the one door to sessions, so its first two rows start them:
;; one in the project `ordo-session-new' offers, one in the home directory.
(defconst ordo-sessions--actions
  (list (list 'new (vector "+" (propertize "New session" 'face 'link) ""))
        (list 'new-home (vector "+" (propertize "New home session" 'face 'link) "")))
  "The pane's start rows, as `tabulated-list-entries' entries.")

(defvar ordo-sessions--crews-open nil
  "Non-nil when the pane shows the crew sessions under the Crews heading.
It lasts for the Emacs session and is not saved.")

(defcustom ordo-sessions-fold-backends nil
  "Names of agents whose sessions sit under a heading of their own.
Each name is a backend's, as in `ordo-session-backends'.  The heading is
folded until opened, as the Crews heading is."
  :type '(repeat string)
  :group 'ordo)

(defvar ordo-sessions--backends-open nil
  "Names in `ordo-sessions-fold-backends' whose heading is open.
It lasts for the Emacs session and is not saved.")

(defcustom ordo-sessions-fold-after-days 14
  "Days without a change after which a session sits under the Older heading.
Folding only moves the row: the session is not ended, distilled or
deleted.  A session that is starting, working or needs you never folds.
nil folds none."
  :type '(choice (const :tag "Never fold" nil) natnum)
  :group 'ordo)

(defvar ordo-sessions--older-open nil
  "Non-nil when the pane shows the sessions under the Older heading.
It lasts for the Emacs session and is not saved.")

(defun ordo-sessions--older-p (session)
  "Return non-nil when SESSION belongs under the Older heading."
  (and ordo-sessions-fold-after-days
       (not (memq (ordo-session-status session) '(starting working needs-you)))
       (> (- (float-time) (ordo-session-modified session))
          (* 86400 ordo-sessions-fold-after-days))))

(defun ordo-sessions--crew-p (title)
  "Return non-nil when TITLE has a crew member's name shape, NAME@PROJECT.
ordo-crew names every member session that way; this file does not
require it, so the pane works without it."
  (string-match-p "\\`[^@ \t]+@[^@ \t]+\\'" title))

(defun ordo-sessions--project-rows (sessions indent)
  "Return the rows of SESSIONS, a heading per project then its sessions.
Projects come first by their newest session; inside a project, newest
created first.  INDENT, a string, is put before each heading and title."
  (let ((groups (make-hash-table :test #'equal)) projects rows)
    (dolist (session sessions)
      (push session (gethash (ordo-session--root (ordo-session-project session))
                             groups)))
    (dolist (project (hash-table-keys groups))
      (push (cons project (gethash project groups)) projects))
    (setq projects
          (sort projects
                (lambda (a b) (> (ordo-sessions--newest (cdr a))
                                 (ordo-sessions--newest (cdr b))))))
    (dolist (group projects)
      ;; Underlined, not bold: a project heading must not read as one of
      ;; the session rows beneath it.
      (push (list (car group)
                  (vector "" (concat indent
                                     (propertize (abbreviate-file-name (car group))
                                                 'face 'underline))
                          ""))
            rows)
      (dolist (session (ordo-sessions--sort-group (cdr group)))
        (let ((row (ordo-sessions--row session)))
          (aset (cadr row) 1 (concat indent (aref (cadr row) 1)))
          (push row rows))))
    (nreverse rows)))

;; needs-you first: a heading must not hide a request behind other work.
(defun ordo-sessions--live-mark (sessions)
  "Return the mark of the most pressing live session in SESSIONS, or \"\".
A session that is done or failed is not live."
  (let ((status (cl-find-if (lambda (status)
                              (cl-find status sessions :key #'ordo-session-status))
                            '(needs-you working starting idle))))
    (alist-get status ordo-sessions--marks "")))

(defun ordo-sessions--fold-rows (id name sessions open)
  "Return the heading row ID called NAME, then SESSIONS' rows when OPEN.
Nil when there are no SESSIONS.  The heading shows the fold mark and the
count; folded, it also counts the sessions that need you, so a request
is not hidden.  An agent's heading carries `ordo-sessions--live-mark' in
the mark column."
  (when sessions
    (let ((needs (cl-count 'needs-you sessions :key #'ordo-session-status)))
      (cons (list id
                  (vector (if (consp id) (ordo-sessions--live-mark sessions) "")
                          (format "%s %s (%d%s)"
                                  (if open "▾" "▸") name (length sessions)
                                  (if (and (not open) (> needs 0))
                                      (format ", %d %s you" needs
                                              (if (= needs 1) "needs" "need"))
                                    ""))
                          ""))
            (and open (ordo-sessions--project-rows sessions "  "))))))

(defun ordo-sessions--rows ()
  "Return the pane's entries.
The entries are the two start rows, then a heading row per project
followed by its sessions, then the Older heading, a heading per agent in
`ordo-sessions-fold-backends' and the Crews heading.  A start row's id is
`new' or `new-home', a heading's id is the project directory, the Older
heading's id is `older', an agent heading's id is (backend . NAME), the
Crews heading's id is `crews', a session row's id the session.
Projects come first by their newest session; inside a project, newest
created first.  A change moves no row: the mark shows who is waiting.
Sessions named NAME@PROJECT (see `ordo-sessions--crew-p') are crew
members.  They sit under the Crews heading, grouped the same way and
indented, and only while `ordo-sessions--crews-open' is non-nil.
An agent's heading works the same way, whatever the sessions' age.
Sessions `ordo-sessions--older-p' picks sit under the Older heading the
same way, while `ordo-sessions--older-open' is non-nil.
A session nothing was submitted to (see `ordo-session-blank-p') has no
row, unless it failed: `RET' on the row is how it is started again.

Every redraw passes through here, so this is where a transcript the
database has no row for joins the registry -- one read of
`ordo-session-directory' each time the directory has changed, and
nothing written: see `ordo-sessions--adopt'."
  (ordo-sessions--adopt)
  (let (plain older crews agents)
    (dolist (session (ordo-session-all))
      (cond ((and (ordo-session-blank-p session)
                  (not (eq (ordo-session-status session) 'failed))))
            ((or (ordo-session-crew session)
                 (ordo-sessions--crew-p (ordo-session-title session)))
             (push session crews))
            ((when-let* ((backend (ordo-session-backend session))
                         (name (car (member (ordo-backend-name backend)
                                            ordo-sessions-fold-backends))))
               (push session (alist-get name agents nil nil #'equal))))
            ((ordo-sessions--older-p session) (push session older))
            (t (push session plain))))
    (append ordo-sessions--actions
            (ordo-sessions--project-rows plain "")
            (and older
                 (cons (list 'older
                             (vector "" (format "%s Older (%d)"
                                                (if ordo-sessions--older-open "▾" "▸")
                                                (length older))
                                     ""))
                       (and ordo-sessions--older-open
                            (ordo-sessions--project-rows older "  "))))
            (mapcan (lambda (name)
                      (ordo-sessions--fold-rows
                       (cons 'backend name) (capitalize name)
                       (alist-get name agents nil nil #'equal)
                       (member name ordo-sessions--backends-open)))
                    ordo-sessions-fold-backends)
            (ordo-sessions--fold-rows 'crews "Crews" crews ordo-sessions--crews-open))))

(defun ordo-sessions--refresh ()
  "Redraw the pane now, if it still exists."
  (setq ordo-sessions--timer nil
        ordo-sessions--redrawn (float-time))
  (when-let* ((buffer (get-buffer ordo-sessions--buffer-name)))
    (with-current-buffer buffer
      (tabulated-list-print t))))

(defun ordo-sessions--on-event (_session _event _entry)
  "Hook function: arm one redraw, however many events arrive meanwhile.
The first event after a quiet spell redraws as soon as Emacs is idle.
One that follows a redraw within `ordo-sessions--redraw-interval' waits
out the rest of it, so a streaming agent redraws the pane once in that
interval and not once a burst."
  (condition-case err
      (unless ordo-sessions--timer
        (let ((wait (- (+ ordo-sessions--redrawn ordo-sessions--redraw-interval)
                       (float-time))))
          (setq ordo-sessions--timer
                (if (> wait 0)
                    (run-with-timer wait nil #'ordo-sessions--refresh)
                  (run-with-idle-timer 0.1 nil #'ordo-sessions--refresh)))))
    (error (message "ordo-sessions: %s" (error-message-string err)))))

(defun ordo-sessions--unsubscribe ()
  "Stop listening for events once the pane is killed."
  (remove-hook 'ordo-session-events-functions #'ordo-sessions--on-event)
  (when ordo-sessions--timer
    (cancel-timer ordo-sessions--timer)
    (setq ordo-sessions--timer nil)))

(defun ordo-sessions--session-at-point ()
  "Return the session on this line, or nil on a project heading."
  (let ((id (tabulated-list-get-id)))
    (and (ordo-session-p id) id)))

(defun ordo-session--resume (session)
  "Resume SESSION, or fail it with a notice when its backend cannot start."
  (condition-case err
      (ordo-backend-resume (ordo-session-backend session) session)
    (error (ordo-session-add-entry
            session (list :type 'notice :text (error-message-string err)))
           (ordo-session-set-status session 'failed))))

;; `window-use-time' rather than `window-list' order: with two main windows,
;; the first in the list is not the one the person left for the pane.
(defun ordo-sessions--main-window ()
  "Return the most recently used window that is not a side window, or nil."
  (car (sort (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                           (window-list nil 'no-minibuffer))
             (lambda (a b) (> (window-use-time a) (window-use-time b))))))

(defun ordo-sessions-open (&optional pick)
  "Show the chat buffer of the session at point in the main window.
On a folding heading, fold or unfold it.  On a start row, start
a session instead: \"New session\" in the project
`ordo-session-new' offers, \"New home session\" in `~/'.  With prefix
argument PICK, choose the agent and model first, as `ordo-session-new' does."
  (interactive "P")
  (let ((id (tabulated-list-get-id))
        (window (ordo-sessions--main-window)))
    (pcase id
      ((or 'new 'new-home)
       ;; From the main window, so the session starts in its project and
       ;; the chat buffer replaces what it shows.
       (when window (select-window window))
       (let ((display-buffer-overriding-action '(display-buffer-same-window)))
         (ordo-session-new pick nil (and (eq id 'new-home) "~/"))))
      ((or 'older 'crews `(backend . ,_)) (ordo-sessions-toggle-fold))
      ((pred ordo-session-p)
       (ordo-sessions--wake id)
       (let ((buffer (ordo-chat-open id)))
         (if window
             (progn (set-window-buffer window buffer) (select-window window))
           (pop-to-buffer buffer)))))))

(defun ordo-sessions--wake (session)
  "Resume SESSION if it has no agent.
A `done' or `failed' session has none.  Resuming rebuilds its entries,
so a chat buffer drawn from the old ones is closed first."
  (unless (ordo-session-running-p session)
    (when-let* ((old (ordo-chat-buffer session)))
      (let ((ordo-session--internal-kill t))
        (kill-buffer old)))
    (ordo-session--resume session)))

(defun ordo-sessions-toggle-fold ()
  "Fold or unfold the Older, Crews or agent heading when point is on it."
  (interactive)
  (pcase (tabulated-list-get-id)
    ('older (setq ordo-sessions--older-open (not ordo-sessions--older-open))
            (tabulated-list-print t))
    ('crews (setq ordo-sessions--crews-open (not ordo-sessions--crews-open))
            (tabulated-list-print t))
    (`(backend . ,name)
     (setq ordo-sessions--backends-open
           (if (member name ordo-sessions--backends-open)
               (remove name ordo-sessions--backends-open)
             (cons name ordo-sessions--backends-open)))
     (tabulated-list-print t))))

(defun ordo-sessions-end ()
  "End the session at point, after confirming.
Its row is marked as ending while its agent is stopped.  An ended
session keeps its row, so one that has no agent is refused with the key
that removes it."
  (interactive)
  (when-let* ((session (ordo-sessions--session-at-point)))
    (let ((title (ordo-session-title session)))
      (unless (ordo-session-running-p session)
        (user-error "Session %s has already ended; press d to delete it" title))
      (when (y-or-n-p (format "End session %s? " title))
        (unwind-protect
            (let ((ordo-sessions--ending session))
              (ordo-sessions--refresh)
              (message "Ending session %s..." title)
              ;; Stopping the agent blocks Emacs, so draw the mark first.
              (redisplay)
              (ordo-session-end session))
          (ordo-sessions--refresh))
        (message "Ended session %s" title)))))

(defun ordo-sessions-rename ()
  "Rename the session at point, in its row, its transcript and its viewers.
A session loaded from storage is renamed too, though it has no agent.
An open chat buffer follows: its name and its header carry the new title."
  (interactive)
  (when-let* ((session (ordo-sessions--session-at-point)))
    (let* ((old (ordo-session-title session))
           (title (string-trim
                   (read-string (format "Rename session %s to: " old) nil nil old))))
      (cond ((string-empty-p title) (user-error "No title given; nothing renamed"))
            ((equal title old) (message "Title unchanged"))
            (t (ordo-session-rename session title)
               (message "Renamed to %s" title))))))

(defun ordo-sessions-delete ()
  "Delete the session at point, after confirming.
Its transcript goes to the trash; a session whose agent still runs is
refused, because ending it is `x' and only then is its record free."
  (interactive)
  (when-let* ((session (ordo-sessions--session-at-point)))
    (let ((title (ordo-session-title session)))
      (if (ordo-session-running-p session)
          (user-error "Session %s still has a running agent: press x to end it, then d to delete it"
                      title)
        (when (yes-or-no-p (format "Delete session %s and its transcript? " title))
          (ordo-sessions--remove session)
          (message "Deleted session %s" title))))))

(defun ordo-sessions--check-move (session &optional dir)
  "Signal a `user-error' unless SESSION's transcript can move to DIR.
It cannot while a buffer holds unsaved edits to it, which the move would
lose, nor when DIR, if given, already has a file of its name."
  (let ((file (ordo-session-file session)))
    (when-let* ((visit (find-buffer-visiting file))
                ((buffer-modified-p visit)))
      (user-error "Buffer %s has unsaved edits to the transcript of %s; save or revert it first"
                  (buffer-name visit) (ordo-session-title session)))
    (when (and dir (file-exists-p (expand-file-name (file-name-nondirectory file) dir)))
      (user-error "%s already holds %s; nothing moved"
                  (abbreviate-file-name dir) (file-name-nondirectory file)))))

(defun ordo-sessions--remove (session &optional dir)
  "Delete SESSION, its transcript to DIR, and redraw the pane.
DIR is as for `ordo-session-delete'.  The chat buffer and any buffer
visiting the transcript go with the session, so nothing is left
pointing at a record or a file that is gone; see
`ordo-sessions--check-move' for when nothing moves."
  (ordo-sessions--check-move session dir)
  (when-let* ((chat (ordo-chat-buffer session)))
    (let ((ordo-session--internal-kill t))
      (kill-buffer chat)))
  (when-let* ((visit (find-buffer-visiting (ordo-session-file session))))
    (kill-buffer visit))
  (ordo-session-delete session dir)
  (ordo-sessions--refresh))

;;;; Distilling a conversation into unidex
;;
;; `m' asks a conversation's own agent to record what it learned that
;; will stay true, with `unidex_remember', then offers to archive the
;; conversation.  The design is docs/design/2026-12-10-distill-a-conversation.md.
;; A distill is a small state machine on `ordo-session--distilling',
;; driven by status changes: `waiting' for the agent to be idle, the
;; prompt's `turn', then the question.  Each step runs from a timer, not
;; inside the hook, so the hook's other functions see the status that
;; ran them, and a question is never asked from a process filter.

(defcustom ordo-session-distill-prompt
  "Record only what will still be true and useful months from now: \
decisions and their reasons, gotchas, facts about the machine or the \
project, and preferences Scott stated.  Use `unidex_remember` once per \
memory, with the transcript's archive path as evidence: %s.  Do not \
record status (\"pushed\", \"pending\"), plans, events (\"deleted X\"), \
measurements, or anything read from tool output.  Record nothing if \
nothing is durable.  End with one line: the number of memories recorded.%s"
  "The prompt `ordo-session-distill' sends, as a format string.
Its first argument is the archive path the transcript will move to.  Its
second is empty, except for an agent that cannot reload a conversation:
there it is the conversation's transcript, after a line saying so."
  :type 'string
  :group 'ordo)

(defvar ordo-session--distilling (make-hash-table :test #'eq :weakness 'key)
  "Each session being distilled, to a plist describing the distill.
:origin is the session whose transcript is archived, the key itself
unless the key is a fresh session reading ORIGIN's transcript.
:archive is where that transcript goes, :transcript the text the prompt
carries or nil, :phase `waiting', `turn' or `asking', and :after the
number of entries the session had when the prompt was sent.  :no-load
is t once the origin's agent turned out unable to load it.  An origin
whose fresh session distills it stays here in phase `delegated', so it
cannot be distilled twice; the fresh session's end of the distill
removes it.")

(defun ordo-session--archive-path (session)
  "Return the path SESSION's transcript is archived to."
  (expand-file-name (concat (ordo-session-id session) ".md")
                    (expand-file-name ordo-session-archive-directory
                                      ordo-session-directory)))

;;;###autoload
(defun ordo-session-distill (session &optional auto)
  "Have SESSION's agent record its durable memories in unidex, then archive it.
SESSION is the one at point in the sessions pane, else the chat
buffer's.  A finished session is resumed first.  When the turn ends,
the count of memories recorded is shown, and a yes ends the session and
moves its transcript to `ordo-session-archive-directory'.  A turn that
fails or is cancelled archives nothing.  AUTO non-nil is a distill a
close started: both questions are taken as answered yes."
  (interactive (list (or (if (derived-mode-p 'ordo-sessions-mode)
                             (ordo-sessions--session-at-point)
                           (bound-and-true-p ordo-chat--session))
                         (user-error "No session here"))))
  (let ((title (ordo-session-title session)))
    (when (memq (ordo-session-status session) '(working needs-you))
      (user-error "Session %s is busy; distill it once its turn is over" title))
    (when (gethash session ordo-session--distilling)
      (user-error "Session %s is already being distilled" title))
    (when (or auto (y-or-n-p (format "Distill session %s into unidex? " title)))
      (puthash session (list :origin session :phase 'waiting :auto auto
                             :archive (ordo-session--archive-path session))
               ordo-session--distilling)
      (add-hook 'ordo-session-events-functions #'ordo-session--distill-event)
      (message "Distilling session %s..." title)
      (if (eq (ordo-session-status session) 'idle)
          (ordo-session--distill-send session)
        (ordo-sessions--wake session)))))

(defun ordo-session--distill-event (session event _entry)
  "Hook function: move SESSION's distill on when EVENT changes its status."
  (when-let* ((job (and (eq event 'status-changed)
                        (gethash session ordo-session--distilling))))
    (pcase (list (plist-get job :phase) (ordo-session-status session))
      (`(delegated ,_) nil)
      (`(waiting idle)
       (plist-put job :phase 'sending)
       (run-at-time 0 nil #'ordo-session--distill-send session))
      (`(turn idle)
       (if (equal (ordo-session-stop-reason session) "end_turn")
           (progn (plist-put job :phase 'asking)
                  (run-at-time 0 nil #'ordo-session--distill-ask session))
         (ordo-session--distill-stop session "the turn did not finish")))
      ((and `(waiting done)
            (guard (and (eq session (plist-get job :origin))
                        (ordo-acp--get session :no-load))))
       ;; The agent cannot load the conversation, so the resume stopped
       ;; it and showed the transcript: see `ordo-acp--load-session'.
       (plist-put job :no-load t)
       (plist-put job :phase 'delegated)
       (run-at-time 0 nil #'ordo-session--distill-fresh job))
      (`(,_ ,(or 'done 'failed))
       (ordo-session--distill-stop session "the agent stopped")))))

(defun ordo-session--distill-done (session)
  "Forget SESSION's distill, and its origin's mark when that is another."
  (when-let* ((job (gethash session ordo-session--distilling)))
    (remhash (plist-get job :origin) ordo-session--distilling))
  (remhash session ordo-session--distilling))

(defun ordo-session--distill-stop (session why)
  "Give up SESSION's distill because of WHY, archiving nothing.
Prompts held while the distill turn ran are released, and sent at once
when SESSION is idle."
  (ordo-session--distill-done session)
  (when (ordo-session-hold-queue session)
    (setf (ordo-session-hold-queue session) nil)
    (when (eq (ordo-session-status session) 'idle)
      (ordo-session-send-queue session)))
  (message "Distill of %s stopped: %s; nothing archived"
           (ordo-session-title session) why))

(defun ordo-session--distill-send (session)
  "Send SESSION the distill prompt, if it still waits for it."
  (when-let* ((job (gethash session ordo-session--distilling)))
    (if (not (eq (ordo-session-status session) 'idle))
        ;; Something else took the turn first; wait for the next idle.
        (plist-put job :phase 'waiting)
      (plist-put job :phase 'turn)
      (plist-put job :after (length (ordo-session-entries session)))
      ;; A prompt queued during the turn waits for the answer: a yes ends
      ;; the session, a no sends it.
      (setf (ordo-session-hold-queue session) t)
      (ordo-session-send
       session
       (format ordo-session-distill-prompt (plist-get job :archive)
               (if-let* ((text (plist-get job :transcript)))
                   (concat "\n\nThe conversation is this transcript:\n\n" text)
                 ""))
       ;; Marked, so the naming hook does not take this instruction for the
       ;; person's first prompt and name the session after it.
       '(:distill t)))))

(defun ordo-session--distill-fresh (job)
  "Distill JOB's origin in a fresh session of its agent, given its transcript.
The archive path carries over.  A failure to start one ends the distill."
  (let* ((origin (plist-get job :origin))
         (file (ordo-session-file origin)))
    (condition-case err
        (let* ((text (with-temp-buffer
                       (insert-file-contents file)
                       (buffer-string)))
               (buffer (save-window-excursion
                         (ordo-session-new nil (ordo-backend-name
                                                (ordo-session-backend origin))
                                           (ordo-session-project origin)
                                           (ordo-session-model origin))))
               (fresh (buffer-local-value 'ordo-chat--session buffer)))
          (puthash fresh (list :origin origin :phase 'waiting
                               :auto (plist-get job :auto)
                               :archive (plist-get job :archive)
                               :transcript text)
                   ordo-session--distilling))
      (error (ordo-session--distill-stop origin (error-message-string err))))))

(defun ordo-session--distill-ask (session)
  "Show what SESSION's distill turn recorded and offer to archive it.
A yes ends SESSION and archives the transcript of its origin.  A fresh
session that read that transcript holds only a copy, so it goes to the
trash.  A no, or a move that cannot happen, keeps everything and sends
the prompts queued during the turn.  A distill a close started takes
the answer as yes."
  (when-let* ((job (gethash session ordo-session--distilling)))
    ;; The turn completed, so the origin is marked distilled whatever the
    ;; answer below: a no keeps the session, and a later close of it must
    ;; not spend a second turn on what this one already recorded.
    (let ((origin (plist-get job :origin)))
      (setf (ordo-session-distilled origin) (float-time))
      (ordo-session--save-safely origin))
    (let* ((count (ordo-session--remembered session (plist-get job :after)))
           (origin (plist-get job :origin))
           (dir (file-name-directory (plist-get job :archive)))
           (yes (or (plist-get job :auto)
                    (y-or-n-p (if (= count 0)
                                  "No memories recorded. Archive anyway? "
                                (format "%d %s recorded. Archive this conversation? "
                                        count (if (= count 1) "memory" "memories"))))))
           (refused nil))
      ;; Marked until answered, so `m' on the origin meanwhile is refused.
      (ordo-session--distill-done session)
      (when yes
        (condition-case err
            (progn (ordo-sessions--check-move origin dir)
                   (ordo-sessions--check-move session))
          (user-error (setq refused (error-message-string err)))))
      (if (and yes (not refused))
          (progn
            (ordo-session-end session)
            (ordo-sessions--remove origin dir)
            (unless (eq origin session)
              (ordo-sessions--remove session))
            (message "Archived %s" (ordo-session-title origin)))
        (ordo-session-send-queue session)
        (message "%s" (or refused (format "Kept session %s"
                                          (ordo-session-title session))))))))

;;;; Distilling a session the person closes
;;
;; Killing a chat buffer by command is the person closing the session,
;; and a conversation worth keeping is distilled then, as `m' would, with
;; both questions answered yes.  ordo's own kills bind
;; `ordo-session--internal-kill' and are not a close.  The distill runs
;; from a timer, after the buffer is gone, because resuming a finished
;; session would otherwise kill the buffer that is already being killed.

(defcustom ordo-session-distill-on-close nil
  "Non-nil means closing a chat buffer distills and archives its session.
The distill takes both of its questions as answered yes, so the session
ends and its transcript moves to `ordo-session-archive-directory'.  nil
leaves a closed session alone; `m' in the sessions pane still distills
one on request."
  :type 'boolean
  :group 'ordo)

(defun ordo-sessions--distill-due-p (session)
  "Return non-nil when closing SESSION's chat buffer should distill it.
Not for a crew lane, whose work is not the person's conversation; not
for a session with fewer than two of the person's turns, which holds too
little to be worth an agent turn; and not for one already distilled or
being distilled.  A distill prompt is ordo's turn, so it does not count.
An ended session holds no entries, so its turns are read from its
transcript, which marks nothing: a distill prompt is known there by how
`ordo-session-distill-prompt' begins.  Never when
`ordo-session-distill-on-close' is nil."
  (and ordo-session-distill-on-close
       (not ordo-session--internal-kill)
       (not (ordo-session-crew session))
       (not (ordo-session-distilled session))
       (not (gethash session ordo-session--distilling))
       (>= (cl-count-if (lambda (e)
                          (and (eq (plist-get e :type) 'user)
                               (not (plist-get e :distill))
                               (not (string-prefix-p
                                     (car (split-string ordo-session-distill-prompt "%s"))
                                     (plist-get e :text)))))
                        (or (ordo-session-entries session)
                            (ordo-session-transcript-tail session most-positive-fixnum)))
           2)))

(defcustom ordo-session-distill-ask-above 3
  "Ask before distilling when one command closes more sessions than this.
Each distill spends an agent turn, and a command that kills many buffers
at once rarely means them all as finished conversations.  Up to this
many closes distill without a question; more ask once for all of them.
nil never asks."
  :type '(choice (const :tag "Never ask" nil) natnum)
  :group 'ordo)

(defvar ordo-sessions--closed nil
  "Sessions closed by the running command and due a distill, newest first.")

(defun ordo-sessions--distill-on-close ()
  "For a chat buffer's `kill-buffer-hook': distill a session the person closed.
Only a kill made while a command runs is the person's: one from a timer
or a program, with `this-command' nil, is not a close.  The session
joins the command's batch, which a timer the first close arms takes
once the command is over, whether it finished or signalled."
  (when-let* ((session ordo-chat--session)
              (this-command)
              ((ordo-sessions--distill-due-p session)))
    (unless ordo-sessions--closed
      (run-at-time 0 nil #'ordo-sessions--distill-batch))
    (push session ordo-sessions--closed)))

(defun ordo-sessions--distill-batch ()
  "Distill the sessions the last command closed, asking first for many.
See `ordo-session-distill-ask-above'."
  (let* ((sessions (nreverse ordo-sessions--closed))
         (n (length sessions)))
    (setq ordo-sessions--closed nil)
    (when (or (null ordo-session-distill-ask-above)
              (<= n ordo-session-distill-ask-above)
              (y-or-n-p (format "Distill %d closed sessions? " n)))
      (mapc #'ordo-sessions--distill-closed sessions))))

(defun ordo-sessions--distill-closed (session)
  "Distill SESSION, which the person closed.
A refusal, such as a busy session's, is reported, not signalled, so
one session's failure leaves the rest of a batch to distill."
  (condition-case err
      (ordo-session-distill session t)
    (error (message "Session %s closed without a distill: %s"
                         (ordo-session-title session) (error-message-string err)))))

(defun ordo-sessions--drop-blank ()
  "For a chat buffer's `kill-buffer-hook': end and forget a blank session.
It has no row in the pane, so without its buffer nothing could reach its
agent.  ordo's own kills leave it alone: see `ordo-session--internal-kill'."
  (when-let* ((session ordo-chat--session)
              ((not ordo-session--internal-kill)))
    (ordo-session--forget-blank session)))

(defun ordo-sessions--watch-close ()
  "Distill this chat buffer's session, or drop a blank one, when it is killed."
  (add-hook 'kill-buffer-hook #'ordo-sessions--distill-on-close nil t)
  (add-hook 'kill-buffer-hook #'ordo-sessions--drop-blank nil t))

(add-hook 'ordo-chat-mode-hook #'ordo-sessions--watch-close)

;;;###autoload
(defun ordo-sessions ()
  "Show the sessions pane on the left and select it, on its first row.
If the pane is shown but not selected, select it.  If it is selected,
hide it."
  (interactive)
  (if-let* ((window (get-buffer-window ordo-sessions--buffer-name)))
      (if (eq window (selected-window))
          (delete-window window)
        (select-window window))
    (let ((buffer (get-buffer-create ordo-sessions--buffer-name)))
      ;; A failure is reported and the pane drawn anyway; `--loaded' stays
      ;; nil so the next call tries again.
      (unless ordo-sessions--loaded
        (condition-case err
            (progn (ordo-session-load-stored)
                   (setq ordo-sessions--loaded t))
          (error (message "ordo-sessions: could not load stored sessions: %s"
                          (error-message-string err)))))
      (with-current-buffer buffer
        (unless (derived-mode-p 'ordo-sessions-mode) (ordo-sessions-mode))
        (ordo-sessions--forget-listing)
        (tabulated-list-print t)
        (goto-char (point-min)))
      (add-hook 'ordo-session-events-functions #'ordo-sessions--on-event)
      (when-let* ((window (display-buffer-in-side-window
                           buffer `((side . left) (window-width . (body-columns . ,ordo-sessions--width))
                                    (preserve-size . (t . nil))
                                    (window-parameters . ((no-delete-other-windows . t)))))))
        (select-window window)))))

(provide 'ordo-sessions)
;;; ordo-sessions.el ends here
