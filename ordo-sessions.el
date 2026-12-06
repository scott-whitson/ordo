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
;; session's private state.  Sessions are ordered by their last change,
;; newest first, within a project and for the projects themselves, so the
;; one being worked on sits at the top.  Events arrive in bursts (one
;; per streamed chunk), so the subscriber only arms a short idle timer and
;; the redraw happens once.  An event does not say that a status changed,
;; only that something might have, so the redraw reads every status afresh.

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

(defun ordo-session--choose-backend (project ask)
  "Return a backend name for PROJECT, asking when ASK is non-nil.
`ordo-self-new' uses it; `ordo-session-new' picks an agent and model."
  (if ask
      (completing-read "Backend: " ordo-session-backends nil t nil nil
                       (ordo-session-backend-for project))
    (ordo-session-backend-for project)))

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
  "Return non-nil when agent NAME is configured and its program is on PATH."
  (let ((program (cadr (assoc name ordo-session-backends))))
    (and program (executable-find program))))

(defun ordo-session--pick-agent ()
  "Read an agent and model, and return (NAME . MODEL), MODEL nil for default.
The choices are every installed agent's default and its cached models."
  (let* ((cache (plist-get (ordo-session--agents) :models))
         (choices
          (cl-loop for (name) in ordo-session-backends
                   when (ordo-session--installed-p name)
                   collect (cons (format "%s · default" name) (cons name nil))
                   and append (mapcar (lambda (model)
                                        (cons (format "%s · %s" name model)
                                              (cons name model)))
                                      (cdr (assoc name cache)))))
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
The title is the project's directory name until the agent names the
session.  Return the chat buffer."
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
    (let ((buffer (ordo-chat-open session)))
      (pop-to-buffer buffer)
      buffer)))

(setq ordo-session-backend-resolver #'ordo-session-make-backend)

;;;; The sessions pane

(defconst ordo-sessions--buffer-name "*ordo sessions*")

(defconst ordo-sessions--marks
  '((working . "●") (needs-you . "◐") (idle . "○")
    (done . "✓") (failed . "✗") (starting . "…"))
  "The mark column for each session status.")

(defvar ordo-sessions--loaded nil
  "Non-nil once the stored sessions have been registered in this Emacs.")

(defvar ordo-sessions--timer nil
  "The pending idle timer that will redraw the pane, or nil.")

(autoload 'ordo-self-new "ordo-self" nil t)

(defvar ordo-sessions-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map "c" #'ordo-session-new)
    (define-key map (kbd "RET") #'ordo-sessions-open)
    (define-key map "k" #'ordo-sessions-end)
    (define-key map "I" #'ordo-self-new)
    map)
  "Keymap for `ordo-sessions-mode'; `g' comes from `tabulated-list-mode'.")

(define-derived-mode ordo-sessions-mode tabulated-list-mode "ordo sessions"
  "Major mode listing every agent session, grouped by project."
  (setq tabulated-list-format [("" 1 nil) ("Session" 16 nil) ("Backend" 8 nil)]
        tabulated-list-padding 1
        tabulated-list-entries #'ordo-sessions--rows)
  (tabulated-list-init-header)
  (add-hook 'kill-buffer-hook #'ordo-sessions--unsubscribe nil t))

(defun ordo-sessions--newer-p (a b)
  "Return non-nil when session A changed after session B."
  (> (ordo-session-modified a) (ordo-session-modified b)))

(defun ordo-sessions--newest (sessions)
  "Return the last-change time of the newest of SESSIONS."
  (apply #'max (mapcar #'ordo-session-modified sessions)))

(defun ordo-sessions--sort-group (sessions)
  "Return SESSIONS, a project's group, newest change first."
  (sort (copy-sequence sessions) #'ordo-sessions--newer-p))

(defun ordo-sessions--row (session)
  "Return the `tabulated-list-entries' entry for SESSION."
  (list session
        (vector (alist-get (ordo-session-status session) ordo-sessions--marks "?")
                (ordo-session-title session)
                (ordo-backend-name (ordo-session-backend session)))))

;; The pane is the one door to sessions, so its first two rows start them:
;; one in the project `ordo-session-new' offers, one in the home directory.
(defconst ordo-sessions--actions
  (list (list 'new (vector "+" (propertize "New session" 'face 'link) ""))
        (list 'new-home (vector "+" (propertize "New home session" 'face 'link) "")))
  "The pane's start rows, as `tabulated-list-entries' entries.")

(defun ordo-sessions--rows ()
  "Return the pane's entries: the two start rows, then a heading row per
project followed by its sessions.  A start row's id is `new' or
`new-home', a heading's id is the project directory, a session row's id
the session.
Projects come first by their newest change; inside a project, newest
change first.  Asking a question is itself a change, so a session
waiting on the person is normally newest and sits at the top."
  (let ((groups (make-hash-table :test #'equal)) projects
        (rows (reverse ordo-sessions--actions)))
    (dolist (session (ordo-session-all))
      (push session (gethash (ordo-session--root (ordo-session-project session))
                             groups)))
    (dolist (project (hash-table-keys groups))
      (push (cons project (gethash project groups)) projects))
    (setq projects
          (sort projects
                (lambda (a b) (> (ordo-sessions--newest (cdr a))
                                 (ordo-sessions--newest (cdr b))))))
    (setq projects (mapcar (lambda (g) (cons (car g) (ordo-sessions--sort-group (cdr g))))
                           projects))
    (dolist (group projects)
      (push (list (car group)
                  (vector "" (propertize (abbreviate-file-name (car group))
                                         'face 'bold)
                          ""))
            rows)
      (dolist (session (cdr group))
        (push (ordo-sessions--row session) rows)))
    (nreverse rows)))

(defun ordo-sessions--refresh ()
  "Redraw the pane now, if it still exists."
  (setq ordo-sessions--timer nil)
  (when-let* ((buffer (get-buffer ordo-sessions--buffer-name)))
    (with-current-buffer buffer
      (tabulated-list-print t))))

(defun ordo-sessions--on-event (_session _event _entry)
  "Hook function: arm one redraw, however many events arrive meanwhile."
  (condition-case err
      (unless ordo-sessions--timer
        (setq ordo-sessions--timer
              (run-with-idle-timer 0.1 nil #'ordo-sessions--refresh)))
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
  ;; A resumed session on ordo itself must be gated, and the gate's hook is
  ;; installed when ordo-self.el loads.  Required here, not at top level,
  ;; because ordo-self.el requires this file.
  (require 'ordo-self)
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
On a start row, start a session instead: \"New session\" in the project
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
      ((pred ordo-session-p)
       ;; A `done' session has no agent.  Resuming rebuilds its entries, so
       ;; a chat buffer drawn from the old ones is closed first.
       (when (eq (ordo-session-status id) 'done)
         (when-let* ((old (ordo-chat-buffer id)))
           (kill-buffer old))
         (ordo-session--resume id))
       (let ((buffer (ordo-chat-open id)))
         (if window
             (progn (set-window-buffer window buffer) (select-window window))
           (pop-to-buffer buffer)))))))

(defun ordo-sessions-end ()
  "End the session at point, after confirming."
  (interactive)
  (when-let* ((session (ordo-sessions--session-at-point)))
    (when (y-or-n-p (format "End session %s? " (ordo-session-title session)))
      (ordo-session-end session))))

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
      (require 'ordo-self)              ; see `ordo-session--resume'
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
        (tabulated-list-print t)
        (goto-char (point-min)))
      (add-hook 'ordo-session-events-functions #'ordo-sessions--on-event)
      (when-let* ((window (display-buffer-in-side-window
                           buffer '((side . left) (window-width . 30)
                                    (preserve-size . (t . nil))
                                    (window-parameters . ((no-delete-other-windows . t)))))))
        (select-window window)))))

(provide 'ordo-sessions)
;;; ordo-sessions.el ends here
