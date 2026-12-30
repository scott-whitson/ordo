;;; ordo-crew-gate.el --- Land checked crew work after one approval -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; The crew gate turns checked crew items into landed work after one
;; human approval per bundle.  A profile opts in with `:check'; see
;; `ordo-crew-profiles'.  This file reads that configuration and marks an
;; item ready when its checker closes it with a commit on its branch.  See
;; docs/design/2026-12-09-crew-gate.md.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'xdg)
(require 'ordo-crew-list)
(require 'ordo-crew-rpc)

(defcustom ordo-crew-gate-bundle-size 4
  "Number of ready items at which the gate cuts a bundle without waiting."
  :type 'natnum
  :group 'ordo-crew)

(defcustom ordo-crew-gate-max-wait-minutes 30
  "Minutes the oldest ready item may wait before the gate cuts a bundle."
  :type 'natnum
  :group 'ordo-crew)

(defcustom ordo-crew-gate-max-seconds 3600
  "Seconds a check may run before systemd stops it, or nil for no limit.
The limit is the unit's RuntimeMaxSec, so it covers each run the gate
starts: a check, a bisect or an after-merge command.  A bisect runs the
check several times inside one unit, so raise the limit when a bisect
over a large bundle needs more than this.  A run started as an Emacs
process, the fallback without systemd, has no limit."
  :type '(choice (const :tag "No limit" nil) natnum)
  :group 'ordo-crew)

(defcustom ordo-crew-gate-directory (expand-file-name "ordo/gate/" (xdg-state-home))
  "Directory holding one gate directory per crew: its worktree and its runs.
It is on this machine only, outside any synced directory.  A gate
directory made by an earlier ordo under `ordo-crew-directory' stays in
use until `ordo-crew-gate-migrate' moves it."
  :type 'directory
  :group 'ordo-crew)

(defvar ordo-crew-gate--own-ssh (make-hash-table :test #'equal)
  "Per directory, whether its git config sets core.sshCommand.
Emptied at each tick and each queue change, so a changed config is seen.")

(defun ordo-crew-gate-config (root)
  "The gate configuration for ROOT as a plist, or nil when it has none.
The plist is (:check :check-ignore :after-check :after-merge :remote
:trunk), taken
from the profile for ROOT that has :check.  Two profiles for ROOT with
different :check values are refused."
  (let ((gated (seq-filter (lambda (p) (plist-get (cdr p) :check))
                           (ordo-crew--profiles-for-root root))))
    (when gated
      (let ((other (seq-find (lambda (p) (not (equal (plist-get (cdr p) :check)
                                                     (plist-get (cdr (car gated)) :check))))
                             (cdr gated))))
        (when other
          (user-error "Crew profiles %s and %s share a root but have different :check"
                      (car (car gated)) (car other))))
      (let ((plist (cdr (car gated))))
        (list :check (plist-get plist :check)
              :check-ignore (plist-get plist :check-ignore)
              :after-check (plist-get plist :after-check)
              :after-merge (plist-get plist :after-merge)
              :remote (or (plist-get plist :remote) "origin")
              :trunk (ordo-crew-work--trunk root))))))

(defun ordo-crew-gate--prop (item name)
  "The value of ITEM's `GATE_NAME' property as a string, or nil."
  (cdr (assoc (concat "GATE_" name) (plist-get item :gate))))

(defun ordo-crew-gate--owner-role (root owner)
  "The role of the profile member of ROOT named OWNER, or nil."
  (seq-some (lambda (profile)
              (seq-some (lambda (spec)
                          (when (equal (ordo-crew-member-name (ordo-crew--spec-name spec) root)
                                       owner)
                            (plist-get spec :role)))
                        (plist-get (cdr profile) :members)))
            (ordo-crew--profiles-for-root root)))

(defun ordo-crew-gate--done-reason (item)
  "The reason of ITEM's last `done by' log line, or nil."
  (seq-some (lambda (line)
              (when (string-match "\\`\\[[^]]*\\] done by [^:]*: \\(.*\\)\\'" line)
                (match-string 1 line)))
            (reverse (plist-get item :log))))

(defun ordo-crew-gate--ancestor-p (root sha ref)
  "Non-nil when SHA is an ancestor of REF in ROOT."
  (eql 0 (ordo-crew--git root "merge-base" "--is-ancestor" sha ref)))

(defun ordo-crew-gate--ready-sha (root item)
  "The full sha that makes ITEM ready for ROOT's gate, or nil.
It is ready when the crew has a gate, ITEM is DONE, its kind is `review'
or its owner is a checker, its last done names a commit that exists and
is on ITEM's branch, and that commit has not reached the trunk yet."
  (when-let* ((cfg (ordo-crew-gate-config root))
              ((equal (plist-get item :state) "DONE"))
              ((or (equal (plist-get item :kind) "review")
                   (equal (ordo-crew-gate--owner-role root (plist-get item :owner)) "check")))
              (short (ordo-crew--reason-sha (ordo-crew-gate--done-reason item)))
              (sha (ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                       (concat short "^{commit}")))
              (branch (plist-get item :branch))
              ((ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                   (concat branch "^{commit}")))
              ((ordo-crew-gate--ancestor-p root sha branch)))
    (let* ((trunk (plist-get cfg :trunk))
           (remote (format "%s/%s" (plist-get cfg :remote) trunk)))
      (unless (or (ordo-crew-gate--ancestor-p root sha trunk)
                  (and (ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                           (concat remote "^{commit}"))
                       (ordo-crew-gate--ancestor-p root sha remote)))
        sha))))

(defun ordo-crew-gate--on-change (root id verb)
  "Mark item ID ready for ROOT's gate when VERB is `done' and it qualifies.
On `decide' for a gate bundle, act on the human's answer; see
`ordo-crew-gate--decide'.  Other verbs, including `gate', are ignored.
Never signals."
  (clrhash ordo-crew-gate--own-ssh)
  (when (eq verb 'decide)
    (ordo-crew-gate--decide root id))
  (when (eq verb 'done)
    (condition-case err
        (let* ((item (ordo-crew-queue-get root id))
               (sha (and item (ordo-crew-gate--ready-sha root item))))
          (when sha
            (ordo-crew-queue-record-gate
             root id
             `(("GATE_READY" . ,sha)
               ("GATE_READY_AT" . ,(format "%d" (float-time))))
             (format "ready for the gate: %s" (substring sha 0 7)))))
      (error (message "ordo-crew-gate: %s" (error-message-string err))))))

;;; The gate worktree

(defun ordo-crew-gate--old-dir (root)
  "Where ROOT's gate directory was before `ordo-crew-gate-directory' existed."
  (expand-file-name (format "gate/%s/" (file-name-base (ordo-crew-queue-file root)))
                    ordo-crew-directory))

(defun ordo-crew-gate--new-dir (root)
  "ROOT's gate directory under `ordo-crew-gate-directory'."
  (expand-file-name (file-name-as-directory (file-name-base (ordo-crew-queue-file root)))
                    ordo-crew-gate-directory))

(defun ordo-crew-gate--dir (root)
  "The directory holding ROOT's gate worktree and runs.
The old place while it exists, so a run in flight keeps its files."
  (let ((old (ordo-crew-gate--old-dir root)))
    (if (file-directory-p old) old (ordo-crew-gate--new-dir root))))

(defun ordo-crew-gate--tree (root)
  "The gate's worktree for ROOT."
  (expand-file-name "tree/" (ordo-crew-gate--dir root)))

(defun ordo-crew-gate--own-ssh-p (dir)
  "Non-nil when git in DIR has a core.sshCommand of its own."
  (let ((own (gethash dir ordo-crew-gate--own-ssh 'unread)))
    (when (eq own 'unread)
      (setq own (eql 0 (ordo-crew--git dir "config" "--get" "core.sshCommand")))
      (puthash dir own ordo-crew-gate--own-ssh))
    own))

(defun ordo-crew-gate--git (dir &rest args)
  "Run git ARGS in DIR; return (CODE . OUTPUT), stdout and stderr together.
Git never prompts, nor does ssh or a credential manager under it.  The
ssh batch setting is left out when the user chose an ssh command: git
would put it ahead of GIT_SSH and core.sshCommand."
  (let ((default-directory dir)
        (process-environment
         (append '("GIT_TERMINAL_PROMPT=0" "SSH_ASKPASS_REQUIRE=never" "GCM_INTERACTIVE=never")
                 (unless (or (getenv "GIT_SSH_COMMAND") (getenv "GIT_SSH")
                             (ordo-crew-gate--own-ssh-p dir))
                   '("GIT_SSH_COMMAND=ssh -o BatchMode=yes -o ConnectTimeout=15"))
                 process-environment)))
    (with-temp-buffer
      (let ((code (condition-case err
                      (apply #'process-file "git" nil t nil args)
                    (error (insert (error-message-string err)) -1))))
        (cons code (string-trim (buffer-string)))))))

(defun ordo-crew-gate--rev (root ref)
  "The commit REF names in ROOT, or nil."
  (ordo-crew--git-out root "rev-parse" "--verify" "--quiet" (concat ref "^{commit}")))

(defun ordo-crew-gate--base (root config)
  "The commit a bundle for ROOT is cut from, under CONFIG.
With a :remote that ROOT has, fetch it and use <remote>/<trunk>; when the
fetch fails, use the last fetched value.  Otherwise the local trunk."
  (let* ((trunk (plist-get config :trunk))
         (remote (plist-get config :remote))
         (tracked (and remote (eql 0 (ordo-crew--git root "remote" "get-url" remote)))))
    (when tracked
      (let ((res (ordo-crew-gate--git root "fetch" "--quiet" remote)))
        (unless (eql 0 (car res))
          (message "ordo-crew-gate: fetch %s failed: %s" remote (cdr res)))))
    (or (and tracked (ordo-crew-gate--rev root (format "%s/%s" remote trunk)))
        (ordo-crew-gate--rev root trunk)
        (ordo-crew--fail "The gate cannot find %s in %s" trunk root))))

(defun ordo-crew-gate--tree-p (tree)
  "Non-nil when TREE is the top of a git worktree.
Without its own .git, git in TREE would act on an enclosing repository."
  (and (file-directory-p tree)
       (let ((default-directory tree))
         (with-temp-buffer
           ;; Stdout only: a warning on stderr is not the path.
           (and (eql 0 (ignore-errors
                         (process-file "git" nil '(t nil) nil "rev-parse" "--show-toplevel")))
                (equal (file-truename (file-name-as-directory (string-trim (buffer-string))))
                       (file-truename tree)))))))

(defun ordo-crew-gate--reset-tree (root sha)
  "Put ROOT's gate worktree on SHA, clean.
A worktree that is missing, or is no longer one, is made again."
  (let ((tree (ordo-crew-gate--tree root)))
    (if (not (ordo-crew-gate--tree-p tree))
        (progn
          (when (file-directory-p tree) (delete-directory tree t))
          (make-directory (file-name-directory (directory-file-name tree)) t)
          (ordo-crew-gate--git root "worktree" "prune")
          (let ((res (ordo-crew-gate--git root "worktree" "add" "--detach" tree sha)))
            (unless (eql 0 (car res))
              (ordo-crew--fail "The gate cannot create its worktree: %s" (cdr res)))))
      (ordo-crew-gate--git tree "bisect" "reset")
      (dolist (args (list (list "reset" "--hard" sha) '("clean" "-fd")))
        (let ((res (apply #'ordo-crew-gate--git tree args)))
          (unless (eql 0 (car res))
            (ordo-crew--fail "The gate cannot reset its worktree: %s" (cdr res))))))))

;;; Bundles

(defun ordo-crew-gate--open-bundle (root &optional items)
  "The open bundle item of ROOT's gate, or nil.
ITEMS is ROOT's queue when the caller has read it already."
  (seq-find (lambda (item)
              (and (equal (plist-get item :from) "gate")
                   (member (plist-get item :state) ordo-crew--open-states)
                   (ordo-crew-gate--prop item "STATE")))
            (or items (ordo-crew-queue-list root))))

(defun ordo-crew-gate--ready-at (item)
  "ITEM's `GATE_READY_AT' as a number."
  (string-to-number (or (ordo-crew-gate--prop item "READY_AT") "0")))

(defun ordo-crew-gate--waiting (root &optional items)
  "The ready items of ROOT that no bundle has taken, oldest first.
ITEMS is ROOT's queue when the caller has read it already."
  (let* ((items (or items (ordo-crew-queue-list root)))
         (taken (split-string (or (ordo-crew-gate--prop (ordo-crew-gate--open-bundle root items)
                                                        "ITEMS")
                                  ""))))
    (sort (seq-filter (lambda (item)
                        (and (equal (plist-get item :state) "DONE")
                             (ordo-crew-gate--prop item "READY")
                             (not (ordo-crew-gate--prop item "LANDED"))
                             (not (member (plist-get item :id) taken))))
                      items)
          (lambda (a b) (< (ordo-crew-gate--ready-at a) (ordo-crew-gate--ready-at b))))))

(defun ordo-crew-gate--cut (root &optional now force queue)
  "Cut a bundle from the items waiting in ROOT's crew; return its id, or nil.
Nil when a bundle is open or nothing is waiting.  Otherwise the gate
cuts when FORCE is set, when `ordo-crew-gate-bundle-size' items wait,
when the oldest has waited `ordo-crew-gate-max-wait-minutes' at NOW, or
when the crew is stalled: no item is PENDING or ACTIVE, so waiting
longer would add nothing to the bundle.
QUEUE is ROOT's queue when the caller has read it already."
  (when-let* ((cfg (ordo-crew-gate-config root))
              (queue (or queue (ordo-crew-queue-list root)))
              ((not (ordo-crew-gate--open-bundle root queue)))
              (items (ordo-crew-gate--waiting root queue))
              ((or force
                   (>= (length items) ordo-crew-gate-bundle-size)
                   (>= (- (float-time now) (apply #'min (mapcar #'ordo-crew-gate--ready-at items)))
                       (* 60 ordo-crew-gate-max-wait-minutes))
                   (not (seq-some (lambda (item)
                                    (member (plist-get item :state) '("PENDING" "ACTIVE")))
                                  queue)))))
    (let* ((trunk (plist-get cfg :trunk))
           (base (ordo-crew-gate--base root cfg))
           (_ (ordo-crew-gate--reset-tree root base))
           (id (ordo-crew-queue-create
                root "gate" :owner "human" :base base :base-branch trunk
                :title (format "Gate bundle: %d items onto %s" (length items) trunk))))
      (ordo-crew-queue-record-gate
       root id
       `(("GATE_STATE" . "merge")
         ("GATE_TRUNK" . ,base)
         ("GATE_ITEMS" . ,(mapconcat (lambda (i) (plist-get i :id)) items " "))
         ("GATE_RUN" . "1"))
       (format "cut from %s" (substring base 0 7)))
      id)))

(defun ordo-crew-gate--hand-back (root item-id why &optional tail)
  "Hand ITEM-ID in ROOT back to its builder; return the new item's id.
WHY is logged on ITEM-ID.  When WHY is \"conflict\" the brief says the
branch does not merge; TAIL is added to it, and is the whole brief for any
other WHY.  A branch that has gone back to its builder too often goes to
the human instead; see `ordo-crew-max-returns'.  So does a branch the
gate made itself: no member serves \"gate\".

A pool item has no builder to go back to: the new item waits for the
pool with kind `fix', and nobody is nudged.  Its conflict brief says to
hand the rebased branch to the pool with kind `review', where a named
member's says to hand it to the checker."
  (let* ((item (ordo-crew-queue-get root item-id))
         (pool (ordo-crew-pool-item-p item))
         (owner (if pool "pool" (plist-get item :from)))
         (who (if pool "the pool for a fix" owner))
         (branch (plist-get item :branch))
         (trunk (plist-get (ordo-crew-gate-config root) :trunk))
         (loop (condition-case nil
                   (progn (ordo-crew--rpc-check-returns root item-id owner branch
                                                        (and pool "fix"))
                          nil)
                 (ordo-crew-error t)))
         (orphan (equal owner "gate"))
         (brief (string-join
                 (delq nil
                       (list (when loop
                               (format "Branch %s has gone back to %s too many times; the gate sends it to you instead."
                                       branch who))
                             (when (equal why "conflict")
                               (format "The gate could not merge branch %s onto %s: it conflicts. Rebase it onto %s, then hand it to %s."
                                       branch trunk trunk
                                       (if pool "the pool with kind `review`"
                                         "the checker again")))
                             (unless (string-empty-p (or tail "")) tail)))
                 "\n\n"))
         (id (ordo-crew-queue-create
              root "gate" :title (concat "Gate: " (plist-get item :title))
              :brief brief :owner (if (or loop orphan) "human" owner)
              :ref (or (plist-get item :ref) item-id) :branch branch
              :base (plist-get item :base) :base-branch (plist-get item :base-branch)
              :kind (and pool (not loop) "fix"))))
    (ordo-crew-queue-record-gate
     root item-id '(("GATE_READY" . nil) ("GATE_READY_AT" . nil))
     (format "returned by the gate: %s" why))
    (cond
     (orphan
      (ordo-crew-queue-park
       root "human" id
       (format "Branch %s was made by the gate, so no member can take it back (%s). What should happen to it? %s"
               branch why (or tail ""))
       (format "gate hand-back (%s): %s" why (or tail ""))))
     (loop
      (ordo-crew-queue-park
       root "human" id
       (format "Branch %s has gone back to %s too many times (%s). What should happen to it? %s"
               branch who why (or tail ""))
       (format "gate hand-back (%s): %s" why (or tail ""))))
     (pool nil)
     (t (ordo-crew--notify owner root (ordo-crew--nudge-text root id))))
    id))

(defun ordo-crew-gate--merge (root bundle-id)
  "Merge BUNDLE-ID's items into ROOT's gate worktree; return the bundle's state.
An item that does not merge goes back to its builder.  The state is
\"check\" when at least one item merged, else \"CANCELED\"."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (tree (ordo-crew-gate--tree root))
         kept)
    (ordo-crew-gate--reset-tree root (ordo-crew-gate--prop bundle "TRUNK"))
    (dolist (id (split-string (or (ordo-crew-gate--prop bundle "ITEMS") "")))
      ;; An item with no GATE_READY went back before a crash; never twice.
      (when-let* ((item (ordo-crew-queue-get root id))
                  (sha (ordo-crew-gate--prop item "READY")))
        (let ((res (ordo-crew-gate--git
                    tree "merge" "--no-ff" "-m"
                    (format "Merge branch '%s'" (plist-get item :branch)) sha)))
          (if (eql 0 (car res))
              (push id kept)
            (ordo-crew-gate--git tree "merge" "--abort")
            (ordo-crew-gate--hand-back root id "conflict" (cdr res))
            (ordo-crew-gate--report root bundle-id "conflict" (list id))))))
    (setq kept (nreverse kept))
    (if (null kept)
        (progn
          (ordo-crew-queue-record-gate root bundle-id '(("GATE_ITEMS" . nil)))
          (ordo-crew-queue-done root "human" bundle-id "no branch merged" t)
          "CANCELED")
      (ordo-crew-queue-record-gate
       root bundle-id
       `(("GATE_ITEMS" . ,(string-join kept " "))
         ("GATE_HEAD" . ,(ordo-crew--git-out tree "rev-parse" "HEAD"))
         ("GATE_STATE" . "check"))
       (format "merged %d items" (length kept)))
      "check")))

;;; Running the check

(defvar ordo-crew-gate-runner nil
  "Function (UNIT DIR ARGV RUN-DIR) that starts ARGV in DIR.
It returns `systemd' or `process'.  Nil means
`ordo-crew-gate--default-runner'.  Tests bind a synchronous one.")

(defvar ordo-crew-gate--processes (make-hash-table :test #'equal)
  "Check processes started in this Emacs, keyed by run directory.")

(defun ordo-crew-gate--read (file)
  "FILE's text, trimmed, or nil when it cannot be read."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents file)
      (string-trim (buffer-string)))))

(defun ordo-crew-gate--boot-id ()
  "This boot's id, or nil."
  (ordo-crew-gate--read "/proc/sys/kernel/random/boot_id"))

(defun ordo-crew-gate--unit-state (unit)
  "What `systemctl --user is-active' says of UNIT, or nil when it cannot run."
  (ignore-errors
    (with-temp-buffer
      (call-process "systemctl" nil t nil "--user" "is-active" unit)
      (string-trim (buffer-string)))))

(defconst ordo-crew-gate--wrapper
  "echo 1000 >/proc/self/oom_score_adj 2>/dev/null; out=$1; shift; \"$@\" >\"$out/output\" 2>&1; code=$?; printf '%s\\n' \"$code\" >\"$out/exit.tmp\" && mv \"$out/exit.tmp\" \"$out/exit\""
  "Shell wrapper that runs a command and leaves `output' and `exit' in a directory.
It first raises its own OOM score to 1000, so a check's test workers are the
kernel's first choice when memory runs out, ahead of the Emacs that hosts every
session.  The ACP adapter wrapper does the same for agents.")

(defun ordo-crew-gate--wrap (argv run-dir)
  "ARGV wrapped so its output and exit code land in RUN-DIR."
  `("sh" "-c" ,ordo-crew-gate--wrapper "ordo-gate" ,run-dir ,@argv))

(defvar ordo-crew-gate--env nil
  "The \"NAME=VALUE\" strings `ordo-crew-gate--start' adds to the run it starts.")

(defun ordo-crew-gate--systemd-argv (unit dir wrapped &optional env)
  "The `systemd-run' command that runs WRAPPED in DIR as UNIT.
The unit gets Emacs's PATH, not the user manager's, and stops after
`ordo-crew-gate-max-seconds'.  ENV is a list of \"NAME=VALUE\" strings
the unit gets as well."
  `("systemd-run" "--user" "--quiet" "--collect" "--unit" ,unit
    "--working-directory" ,dir
    ,@(when ordo-crew-gate-max-seconds
        (list (format "--property=RuntimeMaxSec=%d" ordo-crew-gate-max-seconds)))
    ,@(when-let* ((path (getenv "PATH"))) (list (concat "--setenv=PATH=" path)))
    ,@(mapcar (lambda (entry) (concat "--setenv=" entry)) env)
    "--" ,@wrapped))

(defun ordo-crew-gate--process-run (_unit dir wrapped run-dir)
  "Start WRAPPED in DIR as an Emacs process kept under RUN-DIR.
Return `process'."
  (let ((default-directory dir))
    (puthash run-dir (make-process :name "ordo-gate" :command wrapped
                                   :connection-type 'pipe :noquery t)
             ordo-crew-gate--processes))
  'process)

(defun ordo-crew-gate--systemd-run (unit dir wrapped run-dir)
  "Start WRAPPED in DIR as the transient user unit UNIT; return the runner used.
When `systemd-run' fails, fall back to `ordo-crew-gate--process-run'."
  (let* ((argv (ordo-crew-gate--systemd-argv unit dir wrapped ordo-crew-gate--env))
         (default-directory dir)
         (code (with-temp-buffer
                 (let ((c (apply #'call-process (car argv) nil t nil (cdr argv))))
                   (unless (eql c 0)
                     (message "ordo-crew-gate: systemd-run failed (%s): %s; using a process"
                              c (string-trim (buffer-string))))
                   c))))
    (if (eql code 0)
        'systemd
      (ordo-crew-gate--process-run unit dir wrapped run-dir))))

(defun ordo-crew-gate--default-runner ()
  "`systemd-run' when it is installed, else an Emacs process."
  (if (executable-find "systemd-run")
      #'ordo-crew-gate--systemd-run
    #'ordo-crew-gate--process-run))

(defun ordo-crew-gate--unit-name (root bundle-id run)
  "The systemd unit name for RUN of BUNDLE-ID in ROOT."
  (replace-regexp-in-string
   "[^A-Za-z0-9_-]" "_"
   (format "ordo-gate-%s-%s-%s"
           (file-name-nondirectory (directory-file-name root)) bundle-id run)))

(defun ordo-crew-gate--run-dir (root bundle-id run)
  "The directory holding RUN of BUNDLE-ID for ROOT."
  (expand-file-name (format "runs/%s-%s/" bundle-id run) (ordo-crew-gate--dir root)))

(defun ordo-crew-gate--exit (run-dir)
  "The exit code the run in RUN-DIR left, or nil while it has not finished.
A file that does not hold a non-negative integer reads as 125, never as 0."
  (let ((file (expand-file-name "exit" run-dir)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (let ((text (string-trim (buffer-string))))
          (if (string-match-p "\\`[0-9]+\\'" text) (string-to-number text) 125))))))

(defun ordo-crew-gate--tail (run-dir &optional n)
  "The last N lines (default 40) of the output of the run in RUN-DIR."
  (let ((file (expand-file-name "output" run-dir)))
    (if (not (file-exists-p file))
        ""
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-max))
        (forward-line (- (or n 40)))
        (string-trim-right (buffer-substring (point) (point-max)))))))

(defun ordo-crew-gate--could-not-run-p (code)
  "Non-nil when exit CODE means the check did not run: 125, 126 or 127."
  (memq code '(125 126 127)))

(defun ordo-crew-gate--start (root bundle-id kind argv &optional env)
  "Start ARGV for BUNDLE-ID in ROOT's gate tree; the bundle then waits in KIND.
KIND is `check', `trunk', `bisect', `alone' or `after'.  ENV is a list of
\"NAME=VALUE\" strings added to the run's environment."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (run (1+ (string-to-number (or (ordo-crew-gate--prop bundle "RUN") "0"))))
         (run-dir (ordo-crew-gate--run-dir root bundle-id run))
         (runner (or ordo-crew-gate-runner (ordo-crew-gate--default-runner))))
    (make-directory run-dir t)
    (when-let* ((boot (ordo-crew-gate--boot-id)))
      (write-region boot nil (expand-file-name "boot_id" run-dir) nil 'silent))
    (ordo-crew-queue-record-gate
     root bundle-id `(("GATE_RUN" . ,(number-to-string run)) ("GATE_STATE" . ,kind)))
    (let ((used (let ((ordo-crew-gate--env env)
                      (process-environment (append env process-environment)))
                  (funcall runner (ordo-crew-gate--unit-name root bundle-id run)
                           (ordo-crew-gate--tree root)
                           (ordo-crew-gate--wrap argv run-dir) run-dir))))
      (ordo-crew-queue-record-gate
       root bundle-id `(("GATE_RUNNER" . ,(symbol-name used)))
       (format "started the %s run %d" kind run)))))

;;; Reporting a verdict

(defvar ordo-crew-gate--cached nil
  "Non-nil while a result read from the cache is acted on.")

(defun ordo-crew-gate--item-env (root bundle-id ids)
  "The environment entries that name BUNDLE-ID and the items IDS of ROOT.
`ORDO_GATE_BUNDLE' is BUNDLE-ID.  `ORDO_GATE_ITEMS' has one line per
item: its id, a tab and its ref, which is empty when the item has none."
  (list (concat "ORDO_GATE_BUNDLE=" bundle-id)
        (concat "ORDO_GATE_ITEMS="
                (mapconcat (lambda (id)
                             (format "%s\t%s" id
                                     (or (plist-get (ordo-crew-queue-get root id) :ref) "")))
                           ids "\n"))))

(defun ordo-crew-gate--report-failed (root bundle-id ids verdict what)
  "Log that the :after-check report of VERDICT for BUNDLE-ID in ROOT failed.
WHAT says how.  The line goes on the bundle while it is open, and on
each of the items IDS once it has closed.  Never signals."
  (let ((line (format "the after-check command for %s %s" verdict what)))
    (dolist (id (if (member (plist-get (ignore-errors (ordo-crew-queue-get root bundle-id))
                                       :state)
                            ordo-crew--open-states)
                    (list bundle-id)
                  ids))
      (condition-case err
          (ordo-crew-queue-record-gate root id nil line)
        (error (message "ordo-crew-gate: %s" (error-message-string err)))))))

(defun ordo-crew-gate--report (root bundle-id verdict ids &optional run-dir)
  "Start ROOT's :after-check command for VERDICT about the items IDS.
VERDICT is \"pass\", \"fail\", \"conflict\" or \"rejected\", and BUNDLE-ID
is the bundle the items were cut into.  The command runs in ROOT's gate
directory with VERDICT and a run directory appended to its arguments.
The run directory is RUN-DIR, the run that produced VERDICT.  It is an
empty string when RUN-DIR is nil, when the result came from the cache,
or when RUN-DIR does not exist.  The command's environment is that of
`ordo-crew-gate--item-env'.  The gate does not wait for it: a non-zero
exit is logged by `ordo-crew-gate--report-failed' and changes no
GATE_STATE, and a report that is running when Emacs exits is lost.
Never signals."
  (condition-case err
      (when-let* ((argv (plist-get (ordo-crew-gate-config root) :after-check)))
        (let ((default-directory (ordo-crew-gate--dir root))
              (process-environment
               (append (ordo-crew-gate--item-env root bundle-id ids) process-environment)))
          (make-process
           :name "ordo-gate-report"
           :command (append argv
                            (list verdict
                                  (if (and run-dir (not ordo-crew-gate--cached)
                                           (file-directory-p run-dir))
                                      run-dir
                                    "")))
           :connection-type 'pipe :noquery t
           :sentinel
           (lambda (process event)
             (pcase (process-status process)
               ('signal (ordo-crew-gate--report-failed
                         root bundle-id ids verdict (string-trim event)))
               ((and 'exit (guard (not (eql 0 (process-exit-status process)))))
                (ordo-crew-gate--report-failed
                 root bundle-id ids verdict
                 (format "exited %d" (process-exit-status process)))))))))
    (error (ordo-crew-gate--report-failed
            root bundle-id ids verdict
            (format "did not start: %s" (error-message-string err))))))

;;; The cache

(defun ordo-crew-gate--cache-file (root)
  "The derived result cache of ROOT's gate; it can be deleted at any time."
  (expand-file-name "cache.eld" (ordo-crew-gate--dir root)))

(defun ordo-crew-gate--cache-key (check trunk shas)
  "The cache key for a bundle of SHAS cut from TRUNK and checked by CHECK."
  (mapconcat #'identity
             (cons (prin1-to-string check) (cons trunk (sort (copy-sequence shas) #'string<)))
             " "))

(defun ordo-crew-gate--cache-alist (root)
  "ROOT's cache as an alist; nil when it is missing or unreadable."
  (let ((file (ordo-crew-gate--cache-file root)))
    (when (file-exists-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (let ((data (read (current-buffer))))
              (and (listp data) data)))
        (error nil)))))

(defun ordo-crew-gate--cache-get (root key)
  "The exit code cached for KEY in ROOT's gate, or nil."
  (cadr (assoc key (ordo-crew-gate--cache-alist root))))

(defun ordo-crew-gate--cache-dir (root key)
  "The run directory under ROOT that produced the result cached for KEY, or nil."
  (caddr (assoc key (ordo-crew-gate--cache-alist root))))

(defun ordo-crew-gate--cache-put (root key code &optional run-dir)
  "Cache CODE for KEY in ROOT's gate, unless CODE means the check did not run.
RUN-DIR is the run that produced CODE; a hit hands back its output."
  (unless (ordo-crew-gate--could-not-run-p code)
    (let ((file (ordo-crew-gate--cache-file root)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file
        (prin1 (cons (list key code run-dir)
                     (assoc-delete-all key (ordo-crew-gate--cache-alist root)))
               (current-buffer))))))

;;; Reading a result

(defun ordo-crew-gate--park (root bundle-id question &optional evidence)
  "Park BUNDLE-ID in ROOT on the human with QUESTION and EVIDENCE."
  (ordo-crew-queue-park root "human" bundle-id question evidence))

(defun ordo-crew-gate--item-shas (root bundle)
  "The ready shas of BUNDLE's items in ROOT."
  (mapcar (lambda (id) (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))
          (split-string (or (ordo-crew-gate--prop bundle "ITEMS") ""))))

(defun ordo-crew-gate--ignored-p (root bundle config)
  "Non-nil when every file BUNDLE changes in ROOT starts with a CONFIG prefix.
The prefix is a `:check-ignore' entry of CONFIG."
  (when-let* ((prefixes (plist-get config :check-ignore))
              (res (ordo-crew-gate--git (ordo-crew-gate--tree root) "diff" "--name-only" "--no-renames"
                                        (ordo-crew-gate--prop bundle "TRUNK")
                                        (ordo-crew-gate--prop bundle "HEAD")))
              ((eql 0 (car res))))
    (seq-every-p (lambda (f) (seq-some (lambda (p) (string-prefix-p p f)) prefixes))
                 (split-string (cdr res) "\n" t))))

(defun ordo-crew-gate--could-not-run (root bundle-id code run-dir)
  "Park BUNDLE-ID in ROOT: its run in RUN-DIR exited CODE without running."
  (ordo-crew-gate--park
   root bundle-id
   (format "The check could not run (exit %d). Last lines are in the evidence. (1) run it again; (2) reject the bundle"
           code)
   (expand-file-name "output" run-dir)))

(defun ordo-crew-gate--failure-tail (code run-dir)
  "The hand-back brief for a check that exited CODE in RUN-DIR."
  (format "The check failed (exit %d). Last 40 lines of its output:\n\n%s\n\nFull log: %s"
          code (ordo-crew-gate--tail run-dir) (expand-file-name "output" run-dir)))

(defun ordo-crew-gate--summary (root bundle-id &optional run-dir)
  "Write BUNDLE-ID's summary for the human in its ROOT run directory.
Return the file.
RUN-DIR is the run whose output passed the check; nil means
:check-ignore passed it without a run."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (file (expand-file-name
                "summary.txt"
                (ordo-crew-gate--run-dir root bundle-id (ordo-crew-gate--prop bundle "RUN"))))
         (code (and run-dir (ordo-crew-gate--exit run-dir))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (dolist (id (split-string (or (ordo-crew-gate--prop bundle "ITEMS") "")))
        (let ((item (ordo-crew-queue-get root id)))
          (insert (format "%s %s\n  %s\n" id (plist-get item :title)
                          (or (ordo-crew-gate--done-reason item) "")))))
      (insert "\n" (cdr (ordo-crew-gate--git (ordo-crew-gate--tree root) "diff" "--stat"
                                             (ordo-crew-gate--prop bundle "TRUNK")
                                             (ordo-crew-gate--prop bundle "HEAD")))
              "\n\nCheck: "
              (cond ((null run-dir) "passed by :check-ignore")
                    (ordo-crew-gate--cached "cached")
                    (t (format "exit %s" code)))
              "\n")
      (when run-dir
        (insert "\n" (ordo-crew-gate--tail run-dir) "\n\nLog: "
                (expand-file-name "output" run-dir) "\n")))
    file))

(defun ordo-crew-gate--await-question (root bundle-id)
  "The question that asks the human to land BUNDLE-ID in ROOT."
  (format "Bundle %s: %d items onto %s, check passed. Land it? (1) approve; (2) reject"
          bundle-id
          (length (split-string (or (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id)
                                                          "ITEMS")
                                    "")))
          (plist-get (ordo-crew-gate-config root) :trunk)))

(defun ordo-crew-gate--check-result (root bundle-id code run-dir)
  "Act on CODE, the exit code of BUNDLE-ID's check in ROOT, run in RUN-DIR."
  (let ((ids (split-string (or (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id) "ITEMS")
                               ""))))
    (cond
     ((eql code 0)
      ;; The summary first, so a park cut short can be made again with it.
      (let ((summary (ordo-crew-gate--summary root bundle-id run-dir)))
        (ordo-crew-queue-record-gate root bundle-id '(("GATE_STATE" . "await")) "the check passed")
        (ordo-crew-gate--report root bundle-id "pass" ids run-dir)
        (ordo-crew-gate--park root bundle-id (ordo-crew-gate--await-question root bundle-id)
                              summary)))
     ((ordo-crew-gate--could-not-run-p code)
      (ordo-crew-gate--could-not-run root bundle-id code run-dir))
     ((= (length ids) 1)
      (ordo-crew-gate--hand-back root (car ids) "check failed"
                                 (ordo-crew-gate--failure-tail code run-dir))
      (ordo-crew-gate--report root bundle-id "fail" ids run-dir)
      (ordo-crew-queue-done root "human" bundle-id "check failed" t))
     (t (ordo-crew-queue-record-gate
         root bundle-id '(("GATE_STATE" . "trunk")) (format "the check failed (exit %d)" code))))))

;;; Bisect

(defconst ordo-crew-gate--bisect-script
  "git bisect start --first-parent \"$1\" \"$2\" && shift 2 && git bisect run \"$@\"; code=$?; git bisect reset; exit $code"
  "Shell script that bisects the merges from $2, good, to $1, bad.")

(defconst ordo-crew-gate--bisect-step
  "\"$@\"; code=$?; case $code in 126|127) exit 125;; esac; exit $code"
  "Shell script that runs the check for one bisect step.
Exit 126 or 127 means the check could not run, so bisect skips the
commit instead of calling it bad.")

(defun ordo-crew-gate--bisect-argv (head trunk check)
  "The command that bisects CHECK between HEAD, bad, and TRUNK, good."
  `("sh" "-c" ,ordo-crew-gate--bisect-script "ordo-gate-bisect" ,head ,trunk
    "sh" "-c" ,ordo-crew-gate--bisect-step "ordo-gate-step" ,@check))

(defun ordo-crew-gate--first-bad (run-dir)
  "The first bad commit the bisect run in RUN-DIR found, or nil.
git quotes the word in some versions and not in others: one writes \"is the
first bad commit\" and another \"is the first \\='bad\\=' commit\".  Reading only
one of them left the bisect's answer unread, and a gate that cannot read it
blames no branch at all, which is the worst answer it can give."
  (let ((file (expand-file-name "output" run-dir)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (when (re-search-forward "^\\([0-9a-f]\\{40,64\\}\\) is the first .?bad.? commit" nil t)
          (match-string 1))))))

(defun ordo-crew-gate--retry (root bundle-id question &optional evidence)
  "Park BUNDLE-ID in ROOT with QUESTION and the retry or reject options."
  (ordo-crew-gate--park root bundle-id
                        (concat question " (1) run it again; (2) reject the bundle")
                        evidence))

(defun ordo-crew-gate--trunk-result (root bundle-id code run-dir)
  "Act on CODE, the exit code of the trunk-alone check of BUNDLE-ID in ROOT."
  (let ((bundle (ordo-crew-queue-get root bundle-id)))
    (cond
     ((eql code 0)
      (ordo-crew-gate--reset-tree root (ordo-crew-gate--prop bundle "HEAD"))
      (ordo-crew-queue-record-gate root bundle-id '(("GATE_STATE" . "bisect")) "trunk passes alone"))
     ((ordo-crew-gate--could-not-run-p code)
      (ordo-crew-gate--could-not-run root bundle-id code run-dir))
     (t (ordo-crew-gate--retry
         root bundle-id
         (format "Trunk %s fails the check on its own, so no branch is to blame."
                 (substring (ordo-crew-gate--prop bundle "TRUNK") 0 7))
         (expand-file-name "output" run-dir))))))

(defun ordo-crew-gate--drop (root bundle-id item-id tail run-dir)
  "Hand ITEM-ID back with TAIL and re-cut BUNDLE-ID in ROOT without it.
RUN-DIR is the run that named ITEM-ID the culprit."
  (ordo-crew-gate--hand-back root item-id "check failed" tail)
  (ordo-crew-gate--report root bundle-id "fail" (list item-id) run-dir)
  (ordo-crew-queue-record-gate
   root bundle-id
   `(("GATE_ITEMS" . ,(string-join
                       (remove item-id
                               (split-string (or (ordo-crew-gate--prop
                                                  (ordo-crew-queue-get root bundle-id) "ITEMS")
                                                 "")))
                       " "))
     ("GATE_CULPRIT" . nil)
     ("GATE_STATE" . "merge"))
   (format "re-cut without %s" item-id)))

(defun ordo-crew-gate--bisect-result (root bundle-id run-dir)
  "Act on the bisect run of BUNDLE-ID in ROOT, kept in RUN-DIR."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (tree (ordo-crew-gate--tree root))
         (bad (ordo-crew-gate--first-bad run-dir))
         (sha (and bad (ordo-crew--git-out tree "rev-parse" "--verify" "--quiet" (concat bad "^2"))))
         (culprit (and sha (seq-find (lambda (id)
                                       (equal (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")
                                              sha))
                                     (split-string (or (ordo-crew-gate--prop bundle "ITEMS") ""))))))
    (cond
     ((null culprit)
      (ordo-crew-gate--retry
       root bundle-id
       (format "Bisect found no branch to blame. Last 40 lines of its output:\n\n%s\n\n"
               (ordo-crew-gate--tail run-dir))
       (expand-file-name "output" run-dir)))
     ((equal (ordo-crew--git-out tree "rev-parse" (concat bad "^1"))
             (ordo-crew-gate--prop bundle "TRUNK"))
      (ordo-crew-gate--drop
       root bundle-id culprit
       (format "The check fails with only this branch merged onto trunk %s. Last 40 lines of the bisect output:\n\n%s\n\nFull log: %s"
               (substring (ordo-crew-gate--prop bundle "TRUNK") 0 7)
               (ordo-crew-gate--tail run-dir) (expand-file-name "output" run-dir))
       run-dir))
     (t (ordo-crew-queue-record-gate
         root bundle-id `(("GATE_CULPRIT" . ,culprit) ("GATE_STATE" . "alone"))
         (format "bisect blames %s" culprit))))))

(defun ordo-crew-gate--combined (root bundle-id culprit)
  "Park BUNDLE-ID in ROOT: CULPRIT fails only after the items merged before it."
  (let* ((ids (split-string (or (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id) "ITEMS") "")))
         (branch (lambda (id) (plist-get (ordo-crew-queue-get root id) :branch))))
    (ordo-crew-gate--retry
     root bundle-id
     (format "The check fails only with %s merged after %s: they fail together."
             (funcall branch culprit)
             (mapconcat branch (seq-take-while (lambda (id) (not (equal id culprit))) ids) ", ")))))

(defun ordo-crew-gate--alone-result (root bundle-id code run-dir)
  "Act on CODE, the exit code of the check of BUNDLE-ID's culprit alone in ROOT."
  (let ((culprit (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id) "CULPRIT")))
    (cond
     ((eql code 0) (ordo-crew-gate--combined root bundle-id culprit))
     ((ordo-crew-gate--could-not-run-p code)
      (ordo-crew-gate--could-not-run root bundle-id code run-dir))
     (t (ordo-crew-gate--drop root bundle-id culprit
                              (ordo-crew-gate--failure-tail code run-dir) run-dir)))))

;;; Stepping a bundle

(defun ordo-crew-gate--result (root bundle-id state code run-dir)
  "Act on CODE, the exit code of BUNDLE-ID's STATE run in ROOT, kept in RUN-DIR."
  (ordo-crew-queue-record-gate root bundle-id '(("GATE_RUNNER" . nil) ("GATE_KEY" . nil)))
  (pcase state
    ("check" (ordo-crew-gate--check-result root bundle-id code run-dir))
    ("trunk" (ordo-crew-gate--trunk-result root bundle-id code run-dir))
    ("bisect" (ordo-crew-gate--bisect-result root bundle-id run-dir))
    ("alone" (ordo-crew-gate--alone-result root bundle-id code run-dir))
    ("after" (ordo-crew-gate--after-result root bundle-id code run-dir))))

(defvar ordo-crew-gate--fresh nil
  "Non-nil when the next cached lookup is skipped.
The human asked for the run again.  `ordo-crew-gate--run-cached' clears it.")

(defun ordo-crew-gate--run-cached (root bundle-id state key argv)
  "Act on ROOT's result cached for KEY, else start ARGV for BUNDLE-ID's STATE."
  (if-let* (((not (prog1 ordo-crew-gate--fresh (setq ordo-crew-gate--fresh nil))))
            (cached (ordo-crew-gate--cache-get root key)))
      (let ((ordo-crew-gate--cached t))
        (ordo-crew-gate--result
         root bundle-id state cached
         (or (ordo-crew-gate--cache-dir root key)
             (ordo-crew-gate--run-dir root bundle-id
                                      (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id) "RUN")))))
    (ordo-crew-queue-record-gate root bundle-id `(("GATE_KEY" . ,key)))
    (ordo-crew-gate--start root bundle-id state argv)))

(defun ordo-crew-gate--begin (root bundle-id state)
  "Start, or answer from the cache, the run BUNDLE-ID needs in STATE in ROOT."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (config (ordo-crew-gate-config root))
         (check (plist-get config :check))
         (trunk (ordo-crew-gate--prop bundle "TRUNK")))
    (pcase state
      ("check"
       (if (ordo-crew-gate--ignored-p root bundle config)
           (progn
             (ordo-crew-queue-record-gate root bundle-id nil "passed by :check-ignore")
             (ordo-crew-gate--check-result root bundle-id 0 nil))
         (ordo-crew-gate--run-cached
          root bundle-id state
          (ordo-crew-gate--cache-key check trunk (ordo-crew-gate--item-shas root bundle)) check)))
      ("trunk"
       (ordo-crew-gate--reset-tree root trunk)
       (ordo-crew-gate--run-cached root bundle-id state (ordo-crew-gate--cache-key check trunk nil) check))
      ("bisect"
       (ordo-crew-gate--reset-tree root (ordo-crew-gate--prop bundle "HEAD"))
       (ordo-crew-gate--start root bundle-id state
                              (ordo-crew-gate--bisect-argv (ordo-crew-gate--prop bundle "HEAD")
                                                           trunk check)))
      ("alone"
       (let* ((culprit (ordo-crew-queue-get root (ordo-crew-gate--prop bundle "CULPRIT")))
              (sha (ordo-crew-gate--prop culprit "READY"))
              (tree (ordo-crew-gate--tree root)))
         (ordo-crew-gate--reset-tree root trunk)
         (if (eql 0 (car (ordo-crew-gate--git
                          tree "merge" "--no-ff" "-m"
                          (format "Merge branch '%s'" (plist-get culprit :branch)) sha)))
             (ordo-crew-gate--run-cached root bundle-id state
                                         (ordo-crew-gate--cache-key check trunk (list sha)) check)
           ;; It merged after the earlier items but not without them.
           (ordo-crew-gate--git tree "merge" "--abort")
           (ordo-crew-gate--combined root bundle-id (plist-get culprit :id)))))
      ("after"
       ;; A run again keeps the commits an earlier run made, so they stay
       ;; on gate/after-<id>; anything it left uncommitted goes.
       (let* ((head (ordo-crew-gate--prop bundle "HEAD"))
              (now (ordo-crew--git-out (ordo-crew-gate--tree root) "rev-parse" "HEAD")))
         (ordo-crew-gate--reset-tree
          root (if (and now (ordo-crew-gate--ancestor-p (ordo-crew-gate--tree root) head now)) now head))
         (let ((ids (split-string (or (ordo-crew-gate--prop bundle "ITEMS") ""))))
           (ordo-crew-gate--start root bundle-id state
                                  (append (plist-get config :after-merge) ids)
                                  (ordo-crew-gate--item-env root bundle-id ids))))))))

(defun ordo-crew-gate--unit-lost (root bundle-id run run-dir)
  "What is known when the unit of RUN of BUNDLE-ID in ROOT left no result, or nil.
Nil while the unit runs.  Otherwise the run is from an earlier boot, or
systemd, asked on every tick, no longer runs its unit.  A stopped unit
is collected at once, so systemd cannot say why it stopped, and the
text claims no cause: it gives the time since the start, and names
`ordo-crew-gate-max-seconds' as a possible cause only when that time
has reached it.  The text continues \"The check\" or \"The after-merge
command\".  RUN-DIR holds the run."
  (let ((was (ordo-crew-gate--read (expand-file-name "boot_id" run-dir)))
        (now (ordo-crew-gate--boot-id)))
    (cond
     ((and was now (not (equal was now)))
      "was started before the last reboot and left no result.")
     ((and (member (ordo-crew-gate--unit-state
                    (ordo-crew-gate--unit-name root bundle-id run))
                   '("inactive" "failed"))
           ;; It may have finished between the two looks.
           (not (ordo-crew-gate--exit run-dir)))
      (let* ((started (file-attribute-modification-time
                       (file-attributes (expand-file-name "boot_id" run-dir))))
             (ago (and started (float-time (time-since started)))))
        (concat
         "left no result: its systemd unit no longer runs."
         (when ago (format " It was started %d minutes ago." (/ ago 60)))
         (if (and ago ordo-crew-gate-max-seconds (>= ago ordo-crew-gate-max-seconds))
             (format " The time limit is %d minutes (`ordo-crew-gate-max-seconds'), so the limit is one possible cause, alongside out of memory, a kill or a stop."
                     (/ ordo-crew-gate-max-seconds 60))
           " Possible causes: out of memory, a kill or a stop.")))))))

(defun ordo-crew-gate--lost (root bundle-id state what run-dir)
  "Park BUNDLE-ID in ROOT: its STATE run, kept in RUN-DIR, left no result.
WHAT continues a sentence about the run.  A bundle in `after' has
landed, so it can be closed but not rejected."
  (ordo-crew-gate--forget run-dir)
  (ordo-crew-gate--park
   root bundle-id
   (if (equal state "after")
       (format "The after-merge command %s (1) run it again; (2) close the bundle" what)
     (format "The check %s (1) run it again; (2) reject the bundle" what))
   (expand-file-name "output" run-dir)))

(defun ordo-crew-gate--forget (run-dir)
  "Drop what this Emacs holds for the run in RUN-DIR, which is over.
The next run of the bundle gets a directory of its own."
  (remhash run-dir ordo-crew-gate--processes))

(defun ordo-crew-gate--step (root bundle-id state)
  "Advance ROOT's BUNDLE-ID in STATE, one that runs.
Return non-nil when it moved on."
  (let ((bundle (ordo-crew-queue-get root bundle-id)))
    (if-let* ((runner (ordo-crew-gate--prop bundle "RUNNER")))
        (let* ((run-dir (ordo-crew-gate--run-dir root bundle-id (ordo-crew-gate--prop bundle "RUN")))
               (code (ordo-crew-gate--exit run-dir)))
          (cond
           (code
            (ordo-crew-gate--forget run-dir)
            (when-let* ((key (ordo-crew-gate--prop bundle "KEY")))
              (ordo-crew-gate--cache-put root key code run-dir))
            (ordo-crew-gate--result root bundle-id state code run-dir)
            t)
           ;; A systemd unit outlives Emacs, but not a reboot or a stop.  A
           ;; process does not: with no live one and no exit file, the run
           ;; was lost, never passed.
           ((and (equal runner "process")
                 (not (process-live-p (gethash run-dir ordo-crew-gate--processes))))
            (ordo-crew-gate--lost root bundle-id state
                                  "ran inside Emacs and did not survive a restart." run-dir)
            nil)
           ((equal runner "systemd")
            (when-let* ((why (ordo-crew-gate--unit-lost
                              root bundle-id (ordo-crew-gate--prop bundle "RUN") run-dir)))
              (ordo-crew-gate--lost root bundle-id state why run-dir))
            nil)))
      (ordo-crew-gate--begin root bundle-id state)
      t)))

(defun ordo-crew-gate--unheeded-p (bundle)
  "Non-nil when BUNDLE's last log line is a decision nothing acted on yet.
So it is when the gate was not loaded, or stopped, as the human decided."
  (and (plist-get bundle :decision)
       (string-match-p "\\`\\[[^]]*\\] decided by human: "
                       (or (car (last (plist-get bundle :log))) ""))))

(defun ordo-crew-gate--advance (root bundle-id)
  "Run ROOT's BUNDLE-ID transitions until it waits or closes.
The wait is on a run or on the human; a closed bundle ends the walk."
  (let (bundle state)
    (while (and (setq bundle (ordo-crew-queue-get root bundle-id))
                (member (plist-get bundle :state) ordo-crew--open-states)
                (not (equal (plist-get bundle :state) "PARKED"))
                (setq state (ordo-crew-gate--prop bundle "STATE"))
                (cond
                 ((and (member state '("await" "stranded")) (ordo-crew-gate--unheeded-p bundle))
                  (ordo-crew-gate--decide root bundle-id)
                  nil)
                 ((member state '("await" "stranded"))
                  (ordo-crew-gate--repark root bundle-id state)
                  nil)
                 ((equal state "merge") (ordo-crew-gate--merge root bundle-id) t)
                 ((equal state "land") (ordo-crew-gate--land root bundle-id) t)
                 ((member state '("check" "trunk" "bisect" "alone" "after"))
                  (ordo-crew-gate--step root bundle-id state)))))))

(defun ordo-crew-gate-tick (root &optional now)
  "Advance the open gate bundle of ROOT, or cut one at NOW when the cut rule holds.
Reads the queue once."
  (clrhash ordo-crew-gate--own-ssh)
  (when-let* (((ordo-crew-gate-config root))
              (queue (ordo-crew-queue-list root))
              (id (or (plist-get (ordo-crew-gate--open-bundle root queue) :id)
                      (ordo-crew-gate--cut root now nil queue))))
    (ordo-crew-gate--advance root id)))

;;; Landing

(defun ordo-crew-gate--remote-p (root remote)
  "Non-nil when ROOT has the remote REMOTE."
  (eql 0 (ordo-crew--git root "remote" "get-url" remote)))

(defun ordo-crew-gate--fetch (root remote)
  "Fetch REMOTE in ROOT; signal with git's output when it fails."
  (let ((res (ordo-crew-gate--git root "fetch" "--quiet" remote)))
    (unless (eql 0 (car res))
      (ordo-crew--fail "The gate cannot fetch %s: %s" remote (cdr res)))))

(defun ordo-crew-gate--branch (root name sha)
  "Create branch NAME at SHA in ROOT.  An existing NAME elsewhere is an error."
  (let ((res (ordo-crew-gate--git root "branch" name sha)))
    (unless (or (eql 0 (car res)) (equal (ordo-crew-gate--rev root name) sha))
      (ordo-crew--fail "The gate cannot create branch %s: %s" name (cdr res)))))

(defun ordo-crew-gate--land (root bundle-id)
  "Put BUNDLE-ID's merged head on ROOT's remote trunk, from the gate worktree.
Never moves a branch in ROOT's checkout.  A moved remote trunk re-cuts
the bundle; a refused push, or no remote, strands it on the human."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (config (ordo-crew-gate-config root))
         (remote (plist-get config :remote))
         (trunk (plist-get config :trunk))
         (head (ordo-crew-gate--prop bundle "HEAD")))
    (if (not (ordo-crew-gate--remote-p root remote))
        (ordo-crew-gate--strand root bundle-id
                                (format "this repository has no remote %s" remote))
      (ordo-crew-gate--fetch root remote)
      (let ((theirs (ordo-crew-gate--rev root (format "%s/%s" remote trunk))))
        (cond
         ;; Pushed already, perhaps with more on top since.
         ((and theirs (ordo-crew-gate--ancestor-p root head theirs))
          (ordo-crew-gate--landed root bundle-id))
         ((and theirs (not (equal theirs (ordo-crew-gate--prop bundle "TRUNK"))))
          (ordo-crew-queue-record-gate
           root bundle-id `(("GATE_TRUNK" . ,theirs) ("GATE_STATE" . "merge"))
           (format "%s/%s moved to %s; re-cut" remote trunk (substring theirs 0 7))))
         (t
          (ordo-crew-gate--reset-tree root head)
          (let ((res (ordo-crew-gate--git (ordo-crew-gate--tree root) "push" remote
                                          (format "HEAD:refs/heads/%s" trunk))))
            (if (eql 0 (car res))
                (ordo-crew-gate--landed root bundle-id)
              (ordo-crew-gate--strand root bundle-id (cdr res))))))))))

(defun ordo-crew-gate--strand-question (root bundle-id why)
  "The question for approved BUNDLE-ID of ROOT, not on the trunk because of WHY.
It names the command that lands branch gate/<BUNDLE-ID>: a push, or a
merge when ROOT has no such remote."
  (let* ((config (ordo-crew-gate-config root))
         (remote (plist-get config :remote))
         (trunk (plist-get config :trunk)))
    (format "Bundle %s is approved but not on %s: %s. Land it with: %s. (1) I landed it; (2) reject the bundle"
            bundle-id trunk why
            (if (ordo-crew-gate--remote-p root remote)
                (format "git push %s gate/%s:%s" remote bundle-id trunk)
              (format "git merge --ff-only gate/%s" bundle-id)))))

(defun ordo-crew-gate--strand (root bundle-id why)
  "Park approved BUNDLE-ID on the human: it is not on the trunk because of WHY.
Branch gate/<BUNDLE-ID> in ROOT holds it."
  (ordo-crew-gate--branch root (format "gate/%s" bundle-id)
                          (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id) "HEAD"))
  (ordo-crew-queue-record-gate root bundle-id '(("GATE_STATE" . "stranded")) "stranded")
  (ordo-crew-gate--park root bundle-id (ordo-crew-gate--strand-question root bundle-id why)))

(defun ordo-crew-gate--repark (root bundle-id state)
  "Ask again about BUNDLE-ID in ROOT, in STATE `await' or `stranded'.
Emacs stopped after the state was written and before the park."
  (if (equal state "await")
      (let ((summary (expand-file-name
                      "summary.txt"
                      (ordo-crew-gate--run-dir root bundle-id
                                               (ordo-crew-gate--prop
                                                (ordo-crew-queue-get root bundle-id) "RUN")))))
        (ordo-crew-gate--park root bundle-id (ordo-crew-gate--await-question root bundle-id)
                              (and (file-exists-p summary) summary)))
    (ordo-crew-gate--park root bundle-id
                          (ordo-crew-gate--strand-question
                           root bundle-id "the gate stopped before it could ask"))))

(defun ordo-crew-gate--landed-p (root bundle)
  "Non-nil when BUNDLE's head is on ROOT's trunk, locally or on the remote."
  (let* ((config (ordo-crew-gate-config root))
         (remote (plist-get config :remote))
         (trunk (plist-get config :trunk))
         (head (ordo-crew-gate--prop bundle "HEAD"))
         (theirs (format "%s/%s" remote trunk)))
    (when (ordo-crew-gate--remote-p root remote)
      (ordo-crew-gate--git root "fetch" "--quiet" remote))
    (or (ordo-crew-gate--ancestor-p root head trunk)
        (and (ordo-crew-gate--rev root theirs) (ordo-crew-gate--ancestor-p root head theirs)))))

(defun ordo-crew-gate--landed-reason (root bundle)
  "The done reason of BUNDLE, landed in ROOT.  It has no `sha' word."
  (let* ((config (ordo-crew-gate-config root))
         (remote (plist-get config :remote)))
    (format "landed %s on %s%s" (substring (ordo-crew-gate--prop bundle "HEAD") 0 7)
            (if (ordo-crew-gate--remote-p root remote) (concat remote "/") "")
            (plist-get config :trunk))))

(defun ordo-crew-gate--landed-text (trunk head branches)
  "What a builder is told when BRANCHES, a string, landed on TRUNK at HEAD."
  (format "Landed on %s at %s: %s. Work that waited on it can go on: fetch first."
          trunk (substring head 0 7) branches))

(defun ordo-crew-gate--landed (root bundle-id)
  "Record BUNDLE-ID as landed in ROOT, then run :after-merge or close it.
Each item's builder is told, since its next item may wait on this one.
A pool item has no session to tell, so the same text is written on it."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (head (ordo-crew-gate--prop bundle "HEAD"))
         (trunk (plist-get (ordo-crew-gate-config root) :trunk))
         landed)
    (dolist (id (split-string (or (ordo-crew-gate--prop bundle "ITEMS") "")))
      (ordo-crew-queue-record-gate root id `(("GATE_LANDED" . ,head))
                                   (format "landed in %s" bundle-id))
      (let ((item (ordo-crew-queue-get root id)))
        (if (ordo-crew-pool-item-p item)
            (ordo-crew-queue-record-pool
             root id nil (ordo-crew-gate--landed-text trunk head (plist-get item :branch)))
          (push (plist-get item :branch)
                (alist-get (plist-get item :from) landed nil nil #'equal)))))
    (ordo-crew--lead-news
     root (format "bundle %s on %s at %s: %s" bundle-id trunk (substring head 0 7)
                  (mapconcat (lambda (id)
                               (let ((item (ordo-crew-queue-get root id)))
                                 (or (plist-get item :ref) id)))
                             (split-string (or (ordo-crew-gate--prop bundle "ITEMS") ""))
                             ", ")))
    (pcase-dolist (`(,builder . ,branches) landed)
      ;; No member serves "gate" or "human".
      (unless (member builder '("gate" "human" nil))
        (ordo-crew--notify
         builder root
         (ordo-crew-gate--landed-text trunk head (string-join (nreverse branches) ", ")))))
    (if (plist-get (ordo-crew-gate-config root) :after-merge)
        (progn
          (ordo-crew-gate--reset-tree root head)
          (ordo-crew-queue-record-gate root bundle-id '(("GATE_STATE" . "after")) "landed"))
      (ordo-crew-queue-done root "human" bundle-id (ordo-crew-gate--landed-reason root bundle)))))

(defun ordo-crew-gate--after-result (root bundle-id code run-dir)
  "Act on CODE, the exit code of BUNDLE-ID's :after-merge run in ROOT, in RUN-DIR.
Commits the run made become branch gate/after-<BUNDLE-ID> and a ready
item, whatever CODE is."
  (let* ((bundle (ordo-crew-queue-get root bundle-id))
         (head (ordo-crew-gate--prop bundle "HEAD"))
         (now (ordo-crew--git-out (ordo-crew-gate--tree root) "rev-parse" "HEAD")))
    (when (and now (not (equal now head))
               (ordo-crew-gate--ancestor-p root head now))
      (ordo-crew-gate--after-item root bundle-id head now))
    (if (eql code 0)
        (ordo-crew-queue-done root "human" bundle-id (ordo-crew-gate--landed-reason root bundle))
      (ordo-crew-gate--park
       root bundle-id
       (format "The after-merge command failed (exit %d). Last 40 lines of its output:\n\n%s\n\n(1) run it again; (2) close the bundle"
               code (ordo-crew-gate--tail run-dir))
       (expand-file-name "output" run-dir)))))

(defun ordo-crew-gate--after-item (root bundle-id base sha)
  "Offer BUNDLE-ID's after-merge commits BASE..SHA in ROOT to the next bundle.
A run again moves gate/after-<BUNDLE-ID> forward and updates the item it
made the first time."
  (let* ((branch (format "gate/after-%s" bundle-id))
         (title (format "After-merge commits of %s" bundle-id))
         (old (ordo-crew-gate--rev root branch))
         (item (seq-find (lambda (i) (and (equal (plist-get i :from) "gate")
                                          (equal (plist-get i :title) title)))
                         (ordo-crew-queue-list root))))
    (if (and old (ordo-crew-gate--ancestor-p root old sha))
        (ordo-crew-gate--git root "branch" "-f" branch sha)
      (ordo-crew-gate--branch root branch sha))
    (let ((id (or (plist-get item :id)
                  (let ((new (ordo-crew-queue-create
                              root "gate" :title title :owner "gate" :branch branch
                              :base base :base-branch (plist-get (ordo-crew-gate-config root) :trunk))))
                    (ordo-crew-queue-done root "gate" new (format "sha %s" sha))
                    new))))
      (ordo-crew-queue-record-gate
       root id `(("GATE_READY" . ,sha) ("GATE_READY_AT" . ,(format "%d" (float-time))))
       (format "ready for the gate: %s" (substring sha 0 7))))))

;;; Deciding

(defun ordo-crew-gate--choice (decision)
  "1 or 2 for the human's DECISION text, or nil when it is neither."
  (let ((case-fold-search t))
    (cond
     ((string-match "\\`[ \t]*\\([12]\\)\\b" decision)
      (string-to-number (match-string 1 decision)))
     ((string-match "\\`[ \t]*\\(approve\\|retry\\|landed\\)\\b" decision) 1)
     ((string-match "\\`[ \t]*\\(reject\\|close\\)\\b" decision) 2))))

(defun ordo-crew-gate--reject (root bundle-id decision)
  "Hand BUNDLE-ID's items in ROOT back to their builders with DECISION; cancel it.
An item with no GATE_READY went back already, before an error.  The
items handed back are reported to :after-check as rejected, also when
an error stops the reject partway, so the retry reports only the rest."
  (let (back)
    (unwind-protect
        (progn
          (dolist (id (split-string (or (ordo-crew-gate--prop (ordo-crew-queue-get root bundle-id)
                                                              "ITEMS")
                                        "")))
            (when (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")
              (ordo-crew-gate--hand-back root id "rejected" decision)
              (push id back)))
          (ordo-crew-queue-done root "human" bundle-id "rejected by the human" t))
      (when back (ordo-crew-gate--report root bundle-id "rejected" (nreverse back))))))

(defun ordo-crew-gate--decide (root id)
  "Act on the human's decision on item ID in ROOT when it is a gate bundle.
An error is parked on the human with its text, and (1) then repeats the
decision that failed, recorded in GATE_RETRY."
  (when-let* ((bundle (ignore-errors (ordo-crew-queue-get root id)))
              ((equal (plist-get bundle :from) "gate"))
              (state (ordo-crew-gate--prop bundle "STATE")))
    (let* ((retry (ordo-crew-gate--prop bundle "RETRY"))
           (decision (or (plist-get bundle :decision) ""))
           (decision (if (and retry (eql (ordo-crew-gate--choice decision) 1)) retry decision))
           (choice (ordo-crew-gate--choice decision)))
      (condition-case err
          (progn
            (when (and retry choice) (ordo-crew-queue-record-gate root id '(("GATE_RETRY" . nil))))
            (cond
             ((null choice)
              (ordo-crew-gate--park root id (format "Not understood: %s. %s"
                                                    decision (plist-get bundle :question))))
             ((and (eql choice 2) (equal state "after"))
              (ordo-crew-queue-done root "human" id (ordo-crew-gate--landed-reason root bundle)))
             ((eql choice 2) (ordo-crew-gate--reject root id decision))
             ((equal state "await")
              (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "land")) "approved")
              (ordo-crew-gate--advance root id))
             ((equal state "stranded")
              (if (ordo-crew-gate--landed-p root bundle)
                  (ordo-crew-gate--landed root id)
                (ordo-crew-gate--park root id (concat "Not landed yet. " (plist-get bundle :question))))
              (ordo-crew-gate--advance root id))
             (t
              (ordo-crew-queue-record-gate root id '(("GATE_RUNNER" . nil)) "run again")
              (let ((ordo-crew-gate--fresh t))
                (ordo-crew-gate--advance root id)))))
        (error
         (condition-case err2
             (progn
               (ordo-crew-queue-record-gate root id `(("GATE_RETRY" . ,decision)))
               (ordo-crew-gate--park
                root id
                (format "The gate stopped acting on \"%s\": %s. (1) try that again; (2) %s"
                        decision (error-message-string err)
                        (if (equal state "after") "close the bundle" "reject the bundle"))))
           (error (message "ordo-crew-gate: %s; then %s"
                           (error-message-string err) (error-message-string err2)))))))))

;;;###autoload
(defun ordo-crew-gate (root)
  "Advance the open gate bundle of the crew at ROOT, or cut one now."
  (interactive (list (ordo-crew--read-root "Gate for crew: ")))
  (unless (ordo-crew-gate-config root) (user-error "No gate configured for %s" root))
  (clrhash ordo-crew-gate--own-ssh)
  (if-let* ((id (or (plist-get (ordo-crew-gate--open-bundle root) :id)
                    (ordo-crew-gate--cut root nil t))))
      (ordo-crew-gate--advance root id)
    (message "Nothing is waiting for the gate")))

;;;###autoload
(defun ordo-crew-gate-migrate (root)
  "Move the gate directory of the crew at ROOT to `ordo-crew-gate-directory'.
An earlier ordo kept it under `ordo-crew-directory', which may be a
synced directory.  The worktree moves with `git worktree move', so
untracked files in it come along; the runs move too, and the cache,
which names run directories by their old path, is deleted.  Refused
while a bundle is open: its run and its evidence live in the old place.
An item handed back earlier may carry \"Full log: <old path>\" in its
brief; that path no longer exists after the move, and the log is under
the new `runs/'.  A move that stopped part way is finished by running
the command again: it moves what is still in the old place."
  (interactive (list (ordo-crew--read-root "Move the gate directory of crew: ")))
  (let* ((old (ordo-crew-gate--old-dir root))
         (new (ordo-crew-gate--new-dir root))
         (tree (expand-file-name "tree/" old))
         (runs (expand-file-name "runs/" old)))
    (cond
     ((not (file-directory-p old)) (user-error "No gate directory at %s" old))
     ((ordo-crew-gate--open-bundle root)
      (user-error "A gate bundle is open; move the gate directory once it has closed"))
     ((and (file-directory-p tree) (not (ordo-crew-gate--tree-p tree)))
      (user-error "%s is not a git worktree; delete %s and the gate makes a new one" tree old)))
    (dolist (name '("tree" "runs"))
      (when (and (file-exists-p (expand-file-name name old))
                 (file-exists-p (expand-file-name name new)))
        (user-error "%s exists in both %s and %s" name old new)))
    (make-directory new t)
    (when (file-directory-p tree)
      (let ((res (ordo-crew-gate--git root "worktree" "move" (directory-file-name tree)
                                      (expand-file-name "tree" new))))
        (unless (eql 0 (car res))
          (ignore-errors (delete-directory new))
          (user-error "The gate worktree did not move: %s" (cdr res)))))
    (when (file-directory-p runs)
      (condition-case err
          (rename-file (directory-file-name runs) (expand-file-name "runs" new))
        (file-error
         (user-error "The worktree is at %s, but the runs did not move (%s); run this command again"
                     new (error-message-string err)))))
    (delete-file (expand-file-name "cache.eld" old))
    ;; Not recursive: a file nobody expected stays, and so does OLD.
    (condition-case nil
        (progn (delete-directory old)
               (message "The gate directory is now %s" new))
      (file-error (message "Moved the gate to %s, but %s is not empty; delete it, or the gate keeps using it"
                           new old)))))

(provide 'ordo-crew-gate)
;;; ordo-crew-gate.el ends here
