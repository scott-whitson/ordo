;;; ordo-self.el --- ordo changes itself, one gated proposal at a time -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; `ordo-self-new' starts an agent session on ordo's own source.  The session
;; does not work in the checkout Emacs loaded ordo from: it works in a git
;; worktree of it under `ordo-self-worktree-directory', made with
;; `git worktree add --detach', so no branch is left behind.  The worktree
;; keeps the live checkout from being the agent's working copy.  It does
;; not confine the agent, which can still write anywhere its backend lets
;; it; what keeps a change out of the running Emacs is the gate and the
;; person who presses `A'.
;;
;; A session is a self-improvement session when its project lies under
;; `ordo-self-worktree-directory'.  Nothing else is stored, so a session
;; resumed after a restart is still one.
;;
;; Each time such a session goes idle, its worktree's changes are the
;; candidate, taken one at a time per session: `git add -A' (so new files count), then
;; `git diff --cached --no-renames HEAD'.  A non-empty diff that differs
;; from the last one gated goes to `ordo-loop-gate-proposal', and a
;; `proposal' entry in the session shows its verdict as the gate runs.  One
;; gate runs per session at a time; a turn that ends meanwhile leaves its
;; diff pending, and only the newest pending diff is gated next.  A
;; proposal never changes the session's status, so the person can keep
;; talking to the agent while it is gated.
;;
;; Nothing here waits on a process: git, the gates and emacsclient run
;; through `ordo-loop--start'.  An applied proposal takes effect by `load'
;; of each changed file this Emacs has already loaded, and a file it deletes
;; goes again by `unload-feature'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'server)
(require 'ordo-sessions)
(require 'ordo-loop)

(defcustom ordo-self-repository nil
  "The git checkout ordo changes itself in, or nil for the one it was loaded from."
  :type '(choice (const :tag "Where ordo was loaded from" nil) directory)
  :group 'ordo)

(defcustom ordo-self-worktree-directory
  (expand-file-name "ordo/self/" (xdg-cache-home))
  "The directory under which each self-improvement session gets its worktree."
  :type 'directory
  :group 'ordo)

(defcustom ordo-self-daemon-command '("emacsclient" "-s" "ordo" "--timeout=120" "--eval")
  "The command that evaluates a form in the `ordo' daemon; the form is appended.
The timeout makes a hung daemon a failed reload, which reverts the commit."
  :type '(repeat string)
  :group 'ordo)

(defun ordo-self-repository ()
  "Return the root of the checkout ordo changes itself in, with a trailing slash."
  (file-name-as-directory (expand-file-name (or ordo-self-repository
                                                (ordo-loop--repo-root)))))

(defun ordo-self-session-p (session)
  "Non-nil when SESSION works in a worktree under `ordo-self-worktree-directory'."
  (string-prefix-p (file-name-as-directory (expand-file-name ordo-self-worktree-directory))
                   (file-name-as-directory (ordo-session-project session))))

(defun ordo-self--worktree-path ()
  "Return an unused path for a new worktree under `ordo-self-worktree-directory'."
  (let* ((base (expand-file-name (format-time-string "self-%Y%m%d-%H%M%S")
                                 ordo-self-worktree-directory))
         (path base)
         (n 1))
    (while (file-exists-p path)
      (setq path (format "%s-%d" base (cl-incf n))))
    path))

;;;###autoload
(defun ordo-self-new (&optional ask-backend)
  "Start an agent session that changes ordo, in a worktree of its checkout.
With prefix argument ASK-BACKEND, choose the backend."
  (interactive "P")
  (let ((repo (ordo-self-repository)))
    (unless (file-exists-p (expand-file-name ".git" repo))
      (user-error "ordo is not loaded from a git checkout (%s); see the self-improvement section of the README"
                  repo))
    (let ((title (read-string "Change to ordo: "))
          (backend (ordo-session-make-backend (ordo-session--choose-backend repo ask-backend)))
          (wt (ordo-self--worktree-path)))
      (make-directory ordo-self-worktree-directory t)
      (ordo-loop--start
       "self-worktree" (list "git" "-C" repo "worktree" "add" "--detach" wt "HEAD")
       (lambda (exit output)
         (if (not (zerop exit))
             (message "ordo-self: git worktree add failed: %s" (string-trim output))
           (let ((session (ordo-session-create backend wt (concat "self: " title))))
             (ordo-backend-start backend session)
             (pop-to-buffer (ordo-chat-open session)))))))))

;;;; Candidates and their gate

(defvar ordo-self--gates (make-hash-table :test #'equal)
  "Session id to (:running BOOL :pending DIFF :last DIFF :taking BOOL :again BOOL).
:last is the diff most recently gated, and :pending the newest diff
waiting for the running gate to finish.  :taking is set while git takes
the candidate, and :again when a turn ended meanwhile, so the takes of
one worktree never overlap and the newest state is always taken last.")

(defvar ordo-self--applying nil
  "Non-nil while `ordo-self-apply' runs, for any session.
One at a time for the whole checkout: two applies interleaved would each
read the other's commit as its own.")

(defun ordo-self--state (session)
  "Return SESSION's gate state, which callers change with `plist-put'."
  (let ((id (ordo-session-id session)))
    ;; `plist-put' appends a missing key in place, so one key is enough.
    (or (gethash id ordo-self--gates)
        (puthash id (list :running nil) ordo-self--gates))))

(defun ordo-self--on-event (session event _entry)
  "Take SESSION's candidate when EVENT leaves a self-improvement session idle."
  (when (and (eq event 'status-changed)
             (eq (ordo-session-status session) 'idle)
             (ordo-self-session-p session))
    (ordo-self--take-candidate session)))

(add-hook 'ordo-session-events-functions #'ordo-self--on-event)

(defun ordo-self--take-candidate (session)
  "Stage SESSION's worktree, diff it against HEAD, and offer the diff.
While a take runs, only note that another is wanted."
  (let ((state (ordo-self--state session)))
    (if (plist-get state :taking)
        (plist-put state :again t)
      (plist-put state :taking t)
      (ordo-self--worktree-diff (ordo-session-project session)
                               (lambda (diff) (ordo-self--taken session diff))
                               (lambda (text) (ordo-self--failed session text))))))

(defun ordo-self--worktree-diff (wt ok fail)
  "Stage worktree WT and call OK with its diff against HEAD, or FAIL with an error."
  (ordo-self--git
   wt '("add" "-A")
   (lambda (_)
     ;; The flags pin the output against a user's diff config, because
     ;; the guardrails read its headers.
     (ordo-self--git
      wt '("diff" "--cached" "--no-renames" "--no-color" "--no-ext-diff"
           "--src-prefix=a/" "--dst-prefix=b/" "HEAD")
      (lambda (diff)
        ;; stderr shares the output, so anything but a diff is a failure.
        (if (or (string-empty-p diff) (string-prefix-p "diff --git " diff))
            (funcall ok diff)
          (funcall fail (format "git diff printed no diff: %s" (string-trim diff)))))
      fail))
   fail))

(defun ordo-self--git (dir args ok fail)
  "Run git ARGS in DIR; call OK with its output, or FAIL with an error message."
  (ordo-loop--start
   "self-git" (append (list "git" "-C" dir) args)
   (lambda (exit output)
     (if (zerop exit)
         ;; A signal in a sentinel is only a message, so it goes to FAIL.
         (condition-case err (funcall ok output)
           (error (funcall fail (error-message-string err))))
       (funcall fail (format "git %s failed: %s" (car args) (string-trim output)))))))

(defun ordo-self--notice (session text)
  "Add a notice with TEXT to SESSION."
  (ordo-session-add-entry session (list :type 'notice :text text)))

(defun ordo-self--failed (session text)
  "Tell SESSION that this turn was not gated, because of TEXT.
The take ends even if the notice signals, so the session is gated again."
  (unwind-protect
      (ordo-self--notice session (concat "This turn's changes were not gated: " text))
    (ordo-self--taken session nil)))

(defun ordo-self--taken (session diff)
  "End SESSION's take with DIFF, nil on failure, and take again if wanted."
  (let ((state (ordo-self--state session)))
    (plist-put state :taking nil)
    (when diff (ordo-self--offer session diff))
    (when (plist-get state :again)
      (plist-put state :again nil)
      (ordo-self--take-candidate session))))

(defun ordo-self--offer (session diff)
  "Gate DIFF for SESSION now, or keep it pending while a gate runs.
The newest turn wins: an empty diff, or one equal to the last gated,
clears what was pending."
  (let ((state (ordo-self--state session)))
    (cond ((or (string-empty-p diff) (equal diff (plist-get state :last)))
           (plist-put state :pending nil))
          ((plist-get state :running) (plist-put state :pending diff))
          (t (ordo-self--gate session diff)))))

(defun ordo-self--gate (session diff)
  "Add a proposal entry for DIFF to SESSION and gate it."
  (let ((state (ordo-self--state session))
        (previous (ordo-session-last-entry session 'proposal))
        entry-id)
    (plist-put state :running t)
    (plist-put state :pending nil)
    (plist-put state :last diff)
    (when previous
      (ordo-session-update-entry session (plist-get previous :id) '(:superseded t)))
    (setq entry-id
          (plist-get (ordo-session-add-entry
                      session
                      (list :type 'proposal :diff diff
                            :files (ordo-loop-proposal-files diff)
                            :verdict (list :status "gating")
                            :approved nil :applied nil :superseded nil
                            :act (lambda (action) (ordo-self--act session entry-id action))))
                     :id))
    (ordo-loop-gate-proposal
     (ordo-self-repository) diff
     (lambda (verdict)
       (ordo-session-update-entry session entry-id (list :verdict verdict))
       (unless (equal (plist-get verdict :status) "gating")
         (let ((pending (plist-get state :pending)))
           (plist-put state :running nil)
           (plist-put state :pending nil)
           (when pending (ordo-self--gate session pending))))))))

;;;; Applying a proposal

(defun ordo-self-apply (session entry-id)
  "Apply SESSION's proposal ENTRY-ID to the live checkout, commit it and reload it.
Each git step runs as a process and starts the next from its callback.
A failed commit unapplies the patch, and a failed reload reverts the commit."
  (let* ((entry (ordo-session--entry session entry-id))
         (state (ordo-self--state session))
         (repo (ordo-self-repository))
         (files (plist-get entry :files))
         (journal (plist-get (plist-get entry :verdict) :journal))
         (patch nil)
         (finished nil)
         (finish
          ;; Once only: a signal after it, caught by `ordo-self--git', is
          ;; only a message, so an applied proposal is never marked failed.
          (lambda (status note text)
            (if finished
                (message "ordo-self: after the apply: %s" note)
              (setq finished t)
              (setq ordo-self--applying nil)
              (ignore-errors (delete-file patch))
              (when (and status journal) (ordo-loop-journal-set-status journal status note))
              (ordo-self--notice session text))))
         (fail (lambda (text) (funcall finish "apply-failed" text (concat "Not applied: " text))))
         (msg nil)
         (undo
          ;; By path, so files Scott staged stay staged and out of the
          ;; revert, and never over a commit or an edit made since.
          (lambda (sha text daemon)
            (let ((by-hand (lambda (why) (funcall fail (format "%s.  %s; revert %s by hand"
                                                               text why sha))))
                  (done (lambda (err)
                          ;; Loading the previous files does not take back a
                          ;; definition, advice or hook the failed load added.
                          (funcall fail (concat text ".  The commit was reverted; restart \
Emacs, because a reload that failed part way cannot be undone"
                                                (and err (format ".  The ordo daemon did not \
reload the previous files either (%s); restart it too" err)))))))
              (ordo-self--git
               repo '("rev-parse" "HEAD")
               (lambda (head)
                 (if (not (equal (string-trim head) sha))
                     (funcall by-hand "HEAD moved since the commit")
                   (ordo-self--git
                    repo (append '("status" "--porcelain" "--") files)
                    (lambda (dirty)
                      (if (not (string-empty-p dirty))
                          (funcall by-hand "The files have uncommitted edits")
                        (ordo-self--git
                         repo (append (list "restore" (concat "--source=" sha "^")
                                            "--staged" "--worktree" "--")
                                      files)
                         (lambda (_)
                           (ordo-self--git
                            repo (append (list "commit" "-q" "-m"
                                               (format "Revert \"%s\"" (car (split-string msg "\n")))
                                               "-m" (format "This reverts commit %s: %s." sha text)
                                               "--")
                                         files)
                            (lambda (_)
                              (ordo-self--reload files)
                              (if daemon
                                  (ordo-self--reload-daemon files (lambda (err _) (funcall done err)))
                                (funcall done nil)))
                            by-hand))
                         by-hand)))
                    by-hand)))
               by-hand)))))
    (when (or (memq (ordo-session-status session) '(working needs-you))
              (plist-get state :taking))
      (user-error "Wait until the session is idle before applying"))
    (when ordo-self--applying
      (user-error "Another proposal is being applied"))
    ;; Checked here as well as where the key is drawn, because this file is
    ;; one a proposal cannot change.
    (unless (ordo-self--applicable-p entry)
      (user-error "This proposal cannot be applied"))
    ;; Built first, so nothing that can signal runs between staging and committing.
    (setq msg (ordo-self--commit-message session entry))
    ;; The lock last: a signal after it would refuse every later apply.
    (setq patch (make-temp-file "ordo-self-" nil ".patch" (plist-get entry :diff)))
    (setq ordo-self--applying t)
    (ordo-self--git
     repo '("rev-parse" "HEAD")
     (lambda (head)
       (if (not (equal (string-trim head) (plist-get (plist-get entry :verdict) :head)))
           ;; The verdict holds only for the checkout it was gated on, so
           ;; forgetting the gated diff makes the next idle turn gate it again.
           (progn (plist-put state :last nil)
                  (funcall finish nil nil "The checkout moved since this proposal was gated; \
end another turn to gate it again"))
         (ordo-self--git
          repo (append '("status" "--porcelain" "--") files)
          (lambda (dirty)
            (if (not (string-empty-p dirty))
                (funcall finish nil nil (format "Not applied: %s has uncommitted changes to %s"
                                                repo (string-join files ", ")))
              (ordo-self--git
               repo (list "apply" "--index" patch)
               (lambda (_)
                 (ordo-self--git
                  repo (append (list "commit" "-q" "-m" msg "--")
                               files)
                  (lambda (_)
                    (ordo-self--git
                     repo '("rev-parse" "HEAD")
                     (lambda (out)
                       (let* ((sha (string-trim out))
                              (err (ordo-self--reload files)))
                         (if err
                             (funcall undo sha err nil)
                           (ordo-self--reload-daemon
                            files
                            (lambda (err notice)
                              (if err
                                  (funcall undo sha err t)
                                (ordo-session-update-entry session entry-id (list :applied sha))
                                (funcall finish "applied" (concat "sha " sha)
                                         (format "Applied as %s and reloaded: %s"
                                                 sha (string-join files ", ")))
                                (when notice (ordo-self--notice session notice))
                                (ordo-self--reset-worktree session sha)))))))
                     fail))
                  (lambda (err)
                    (ordo-self--git repo (list "apply" "-R" "--index" patch)
                                   (lambda (_) (funcall fail err))
                                   (lambda (e) (funcall fail (format "%s; undoing the patch: %s" err e)))))))
               fail)))
          fail)))
     fail)))

(defun ordo-self--applicable-p (entry)
  "Non-nil when proposal ENTRY may be applied: accepted, or needs-you and approved."
  (let ((status (plist-get (plist-get entry :verdict) :status)))
    (and (or (equal status "accepted")
             (and (equal status "needs-you") (plist-get entry :approved)))
         (not (plist-get entry :superseded))
         (not (plist-get entry :applied)))))

(defun ordo-self--commit-message (session entry)
  "The commit message for SESSION's proposal ENTRY, which carries its verdict."
  (let* ((v (plist-get entry :verdict))
         (before (plist-get v :before))
         (after (plist-get v :after)))
    (concat "self: " (string-remove-prefix "self: " (ordo-session-title session)) "\n\n"
            (format "Proposal from ordo session %s, journal row %s.\n"
                    (ordo-session-id session) (plist-get v :journal))
            (format "Gate: static %s, test %s, score %s.\n"
                    (plist-get v :static) (plist-get v :test)
                    (if (and before after)
                        (format "%s -> %s" (ordo-loop--primary before) (ordo-loop--primary after))
                      "n/a"))
            (and (equal (plist-get v :status) "needs-you")
                 (format "Approved by hand: it %s.\n" (plist-get v :note))))))

(defun ordo-self--reload-form (file)
  "The form that reloads FILE from the checkout, or unloads it when deleted.
Only where the feature is already loaded: a file this Emacs never loaded,
`ordo-serve.el' for one, is not for it, and a new file arrives through the
`require' of whatever uses it."
  (let ((path (expand-file-name file (ordo-self-repository)))
        (feature (intern (file-name-sans-extension file))))
    `(when (featurep ',feature)
       ,(if (file-exists-p path)
            `(load ,path nil t t)
          `(unload-feature ',feature t)))))

(defun ordo-self--reload (files)
  "Reload the root-level `.el' FILES in this Emacs.
Return nil, or the first error message; an error does not stop the rest.
Several files are loaded twice and only the second pass's errors count,
because the diff lists them by name and not by who requires whom: the
first pass can expand a macro, or call a function, whose new definition
is in a file after it."
  (let ((files (cl-remove-if-not (lambda (f) (string-match-p "\\`[^/]+\\.el\\'" f)) files))
        first)
    (dotimes (_ (if (cdr files) 2 1) first)
      (setq first nil)
      (dolist (file files)
        (condition-case err
            (eval (ordo-self--reload-form file) t)
          (error (setq first (or first (format "%s: %s" file (error-message-string err))))))))))

(defun ordo-self--reload-daemon (files callback)
  "Reload the retrieval files among FILES in the `ordo' daemon.
Call CALLBACK with an error message or nil, and a notice or nil."
  (let ((retrieval (cl-remove-if-not (lambda (f) (ordo-loop-retrieval-p (list f))) files)))
    (cond
     ((null retrieval) (funcall callback nil nil))
     ((not (server-running-p "ordo"))
      (funcall callback nil "The ordo daemon is not running; it loads the checkout when it starts"))
     (t
      (ordo-loop--start
       "self-daemon"
       (append ordo-self-daemon-command
               (list (prin1-to-string
                      `(progn ,@(mapcar #'ordo-self--reload-form retrieval) t))))
       (lambda (exit output)
         (funcall callback
                  (unless (zerop exit)
                    (format "the ordo daemon's reload exited %d: %s" exit (string-trim output)))
                  nil)))))))

(defun ordo-self--reset-worktree (session sha)
  "Move SESSION's worktree to SHA, the commit its proposal became.
`git checkout' and not `git reset --hard': the staged proposal is SHA's
content, so the checkout changes no file, and it refuses where the
worktree has moved on instead of discarding what the agent wrote since."
  (let ((state (ordo-self--state session))
        (left (lambda (why)
                (ordo-self--taken session nil)
                (ordo-self--notice session (concat why "; the worktree was left as is")))))
    (if (plist-get state :taking)
        (ordo-self--notice session "The worktree is being read; it was left as is")
      ;; Held as a take, so a turn that ends meanwhile waits for it.
      (plist-put state :taking t)
      (ordo-self--git (ordo-session-project session) (list "checkout" "-q" "--detach" sha)
                     (lambda (_) (ordo-self--taken session nil))
                     (lambda (_) (funcall left "The worktree has newer changes"))))))

;;;; Acting on a proposal

(defun ordo-self--act (session entry-id action)
  "Do ACTION, one of `diff', `approve' or `apply', on SESSION's ENTRY-ID."
  (let ((entry (ordo-session--entry session entry-id)))
    (pcase action
      ('diff (ordo-self--show-diff session entry))
      ('approve
       (unless (equal "needs-you" (plist-get (plist-get entry :verdict) :status))
         (user-error "Only a needs-you proposal can be approved"))
       (when (yes-or-no-p (format "This proposal %s.  Approve it? "
                                  (plist-get (plist-get entry :verdict) :note)))
         (ordo-session-update-entry session entry-id '(:approved t))))
      ('apply (ordo-self-apply session entry-id))
      (_ (error "Unknown proposal action: %S" action)))))

(defun ordo-self--show-diff (session entry)
  "Show ENTRY's diff read-only, with SESSION's worktree as the directory."
  (with-current-buffer (get-buffer-create
                        (format "*ordo proposal %s/%s*"
                                (ordo-session-id session) (plist-get entry :id)))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (plist-get entry :diff)))
    (diff-mode)
    (setq default-directory (file-name-as-directory (ordo-session-project session))
          buffer-read-only t)
    (goto-char (point-min))
    (pop-to-buffer (current-buffer))))

(provide 'ordo-self)
;;; ordo-self.el ends here
