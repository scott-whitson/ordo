;;; ordo-native-delegate.el --- native loop: the delegate tool -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The `delegate' tool: a native session hands a task to a second
;; session, which works in its own git worktree, and waits for its
;; answer.  The child is a plain native session on the parent's backend,
;; started in a detached worktree of the parent's HEAD under
;; `ordo-native-delegate-directory', so it does not work in the tree the
;; parent works in.  It inherits the parent's mode and cannot delegate
;; again (see `ordo-native-tools-delegated-p').
;;
;; The tool blocks the parent's tool call, not Emacs: it sends the task
;; and returns, and `ordo-native-delegate--on-event' reads the child's
;; turn end and calls the tool's DONE.  A child still working at
;; `ordo-native-delegate-timeout' is not stopped: the tool answers that
;; it is still running, and `delegate :wait NAME' waits again.  When the
;; answer is read the child's session is ended and its worktree is left
;; in place for the person to take the work from.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo-session)
(require 'ordo-native-tools)

(declare-function ordo-chat-open "ordo-chat" (session))

(defcustom ordo-native-delegate-directory
  (expand-file-name "ordo-delegate" temporary-file-directory)
  "Directory under which each delegated child gets its own git worktree.
The worktrees are left in place for the person to take the work from,
and the system clears this directory on reboot."
  :type 'directory :group 'ordo)

(defcustom ordo-native-delegate-timeout 600
  "Seconds one `delegate' call waits for a child before saying it is still running.
A child still working when the ceiling is reached is not stopped: the
answer names it, and `delegate :wait NAME' waits again."
  :type 'natnum :group 'ordo)

(defvar ordo-native-delegate--live nil
  "The delegations a session is waiting on, oldest first.
Each is a plist (:parent PARENT :child CHILD :name NAME :task TASK
:limit LIMIT :sent SENT :ended ENDED :done DONE :timer TIMER :failed
FAILED :notice NOTICE :answer ANSWER).  ENDED is non-nil once the child's
turn is over; FAILED, NOTICE and ANSWER are what it left then, kept here
because the child's entries go when its session ends.  A
delegation is here from the moment its child starts until its answer is
read or its parent's turn is cancelled.")

(defvar ordo-native-delegate--counter 0
  "Count of children started, so each gets a name of its own.")

(defun ordo-native-delegate--scratch-directory ()
  "Return the directory a child's worktree is made under."
  (file-name-as-directory (expand-file-name ordo-native-delegate-directory)))

(defun ordo-native-delegate--name ()
  "Return the name of the next child, `delegate-N'."
  (format "delegate-%d" (cl-incf ordo-native-delegate--counter)))

(defun ordo-native-delegate--worktree-path ()
  "Return an unused path under the scratch directory for a child's worktree."
  (let* ((base (expand-file-name (format-time-string "delegate-%Y%m%d-%H%M%S")
                                 (ordo-native-delegate--scratch-directory)))
         (path base)
         (n 1))
    (while (file-exists-p path)
      (setq path (format "%s-%d" base (cl-incf n))))
    path))

(defun ordo-native-delegate--worktree (session)
  "Make a detached worktree of SESSION's project at its HEAD, and return its path.
Signal an error when git refuses."
  (let* ((dir (ordo-native-delegate--scratch-directory))
         (path (ordo-native-delegate--worktree-path)))
    (make-directory dir t)
    (with-temp-buffer
      (unless (zerop (process-file "git" nil t nil "-C" (ordo-session-project session)
                                   "worktree" "add" "--detach" path "HEAD"))
        (error "Git worktree add failed: %s" (string-trim (buffer-string)))))
    path))

(defun ordo-native-delegate--ended (record)
  "Mark RECORD's child turn over, and keep what it answered with.
The answer may be read later, by a `delegate :wait', and the person may
have ended the child by then, which drops its entries."
  (let ((child (plist-get record :child)))
    (plist-put record :ended t)
    (plist-put record :failed (eq (ordo-session-status child) 'failed))
    (plist-put record :notice (plist-get (ordo-session-last-entry child 'notice) :text))
    (plist-put record :answer (plist-get (ordo-session-last-entry child 'agent) :text))))

(defun ordo-native-delegate--result (record limit)
  "Return the tool result for RECORD's finished child turn, cut to LIMIT.
A child that could not start, and a turn that ended in error or was
cancelled, answer with that failure rather than with its text."
  (let ((child (plist-get record :child))
        (name (plist-get record :name)))
    (cond
     ((plist-get record :failed)
      (ordo-native-tools--result
       (or (plist-get record :notice)
           (format "Delegation %s could not start." name))
       t limit))
     ((equal (ordo-session-stop-reason child) "error")
      (ordo-native-tools--result
       (or (plist-get record :notice)
           (format "Delegation %s failed." name))
       t limit))
     ((equal (ordo-session-stop-reason child) "cancelled")
      (ordo-native-tools--result
       (format "Delegation %s was cancelled." name)
       t limit))
     (t
      (ordo-native-tools--result (or (plist-get record :answer) "") nil limit)))))

(defun ordo-native-delegate--finish (record done)
  "Read RECORD's child answer, call DONE with it, and end the child.
The child's worktree is left in place."
  (let ((child (plist-get record :child))
        (limit (plist-get record :limit)))
    (when-let* ((timer (plist-get record :timer)))
      (cancel-timer timer))
    (setq ordo-native-delegate--live (delq record ordo-native-delegate--live))
    (unless ordo-native-delegate--live
      (remove-hook 'ordo-session-events-functions #'ordo-native-delegate--on-event))
    (let ((result (ordo-native-delegate--result record limit)))
      (ordo-session-end child)
      (funcall done result))))

(defun ordo-native-delegate--timeout (record)
  "Answer that RECORD's child is still running, and stop waiting.
The child is left running, and `delegate :wait NAME' waits again."
  (when-let* ((done (plist-get record :done)))
    (plist-put record :done nil)
    (plist-put record :timer nil)
    (funcall done
             (ordo-native-tools--result
              (format "Delegation %s is still running; call delegate :wait %s to keep waiting."
                      (plist-get record :name) (plist-get record :name))
              nil (plist-get record :limit)))))

(defun ordo-native-delegate--on-event (session event _entry)
  "Hook function: follow a delegation's child SESSION through EVENT.
A child that reaches `idle' has finished its turn, or, before the task
was sent, is ready for it.  A child that `failed' could not start."
  (when-let* ((record (cl-find session ordo-native-delegate--live
                               :key (lambda (r) (plist-get r :child)))))
    (when (eq event 'status-changed)
      (pcase (ordo-session-status session)
        ('idle
         (if (plist-get record :sent)
             (progn
               (ordo-native-delegate--ended record)
               (when-let* ((done (plist-get record :done)))
                 (ordo-native-delegate--finish record done)))
           (plist-put record :sent t)
           (ordo-session-send session (plist-get record :task))))
        ('failed
         (ordo-native-delegate--ended record)
         (when-let* ((done (plist-get record :done)))
           (ordo-native-delegate--finish record done)))))))

(defun ordo-native-delegate--find (parent name)
  "Return PARENT's live delegation named NAME, or nil."
  (cl-find name (cl-remove-if-not (lambda (r) (eq (plist-get r :parent) parent))
                                  ordo-native-delegate--live)
           :key (lambda (r) (plist-get r :name)) :test #'equal))

(defun ordo-native-delegate--start (parent task limit done)
  "Start a child of PARENT for TASK, and call DONE with its answer.
See `ordo-native-tools-run' for LIMIT and DONE.  The child is left
running while the answer is waited for; `ordo-native-delegate--on-event'
reads its turn end."
  (let* ((worktree (ordo-native-delegate--worktree parent))
         (name (ordo-native-delegate--name))
         (backend (ordo-session-backend parent))
         (child (ordo-session-create backend worktree name))
         (record (list :parent parent :child child :name name :task task
                       :limit limit :sent nil :ended nil :done done :timer nil
                       :failed nil :notice nil :answer nil)))
    (setf (ordo-session-model child) (ordo-session-model parent))
    ;; Before the start: `ordo-backend-start' builds and stores the
    ;; child's system message, and the mark decides whether that message
    ;; names `delegate'.
    (ordo-native-tools-mark-delegated child)
    (ordo-backend-start backend child)
    (ordo-session-set-mode child (ordo-native-tools--mode parent))
    (push record ordo-native-delegate--live)
    (add-hook 'ordo-session-events-functions #'ordo-native-delegate--on-event)
    (require 'ordo-chat)
    (pop-to-buffer (ordo-chat-open child))
    (when-let* ((entry (ordo-session-last-entry parent 'tool)))
      (ordo-session-update-entry parent (plist-get entry :id)
                                 (list :title (format "Delegate to %s" name))))
    (plist-put record :timer
               (run-at-time ordo-native-delegate-timeout nil
                            (lambda () (ordo-native-delegate--timeout record))))
    (pcase (ordo-session-status child)
      ('idle
       (plist-put record :sent t)
       (ordo-session-send child task))
      ('failed
       (ordo-native-delegate--ended record)
       (ordo-native-delegate--finish record done)))
    nil))

(defun ordo-native-delegate--resume (parent name limit done)
  "Wait again for PARENT's delegation NAME, and call DONE with its answer.
A delegation that is no longer running is an error result; LIMIT cuts
the answer, as for `ordo-native-tools-run'."
  (if-let* ((record (ordo-native-delegate--find parent name)))
      (if (plist-get record :ended)
          (ordo-native-delegate--finish record done)
        (plist-put record :done done)
        (plist-put record :limit limit)
        (plist-put record :timer
                   (run-at-time ordo-native-delegate-timeout nil
                                (lambda () (ordo-native-delegate--timeout record)))))
    (funcall done (ordo-native-tools--result
                   (format "No delegation named %s is running." name) t limit))))

(defun ordo-native-delegate (session args limit done)
  "Run the `delegate' tool for SESSION with ARGS, and call DONE with its result.
TASK starts a child for that work; WAIT names a child already running
and waits for its answer again.  A call that gives neither, or whose
TASK or WAIT is not a string, is an error result.  See
`ordo-native-tools-run' for LIMIT and DONE."
  (let ((task (plist-get args :task))
        (wait (plist-get args :wait)))
    (cond
     ((and (null task) (null wait))
      (funcall done (ordo-native-tools--result
                     "delegate needs :task to start a child or :wait to wait for one"
                     t limit)))
     ((and task (not (stringp task)))
      (funcall done (ordo-native-tools--result "task must be a string" t limit)))
     ((and wait (not (stringp wait)))
      (funcall done (ordo-native-tools--result "wait must be a string" t limit)))
     (wait (ordo-native-delegate--resume session wait limit done))
     (t (ordo-native-delegate--start session task limit done)))))

(defun ordo-native-delegate-cancel (session)
  "End the children SESSION is waiting on.
Called when SESSION's turn is aborted, so no child runs on with nobody
waiting for it."
  (dolist (record (cl-remove-if-not (lambda (r) (eq (plist-get r :parent) session))
                                    ordo-native-delegate--live))
    (when-let* ((timer (plist-get record :timer)))
      (cancel-timer timer))
    (setq ordo-native-delegate--live (delq record ordo-native-delegate--live))
    (let ((child (plist-get record :child)))
      (when (ordo-session-running-p child)
        (ordo-session-end child))))
  (unless ordo-native-delegate--live
    (remove-hook 'ordo-session-events-functions #'ordo-native-delegate--on-event)))

(provide 'ordo-native-delegate)
;;; ordo-native-delegate.el ends here
