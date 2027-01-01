;;; ordo-crew-list.el --- One view of a crew: members, status and work -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>
;; URL: http://github.com/scott-whitson/ordo
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of ordo-crew.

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

;; `ordo-crew-list' shows a project's crew in one buffer: every
;; member with its live session status (from `ordo-crew-member-status')
;; next to the items it owns and their
;; state, plus items waiting on the human.  RET opens a member's
;; chat, d answers a parked item, n creates one, o opens the queue
;; file, g refreshes, and w regroups the rows by piece of work.  It refreshes itself when the queue changes or a
;; member's status may have changed -- no timer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'ordo-chat)
(require 'ordo-crew)

(defconst ordo-crew-list--status-labels
  '((working "◐" "working")
    (blocked "◉" "blocked")
    (limited "◔" "limited")
    (stuck "◌" "stuck")
    (ready "●" "ready")
    (asleep "z" "asleep")
    (not-running "○" "not running"))
  "Icon and label for each member status.
The `limited' label is completed with the reset time by
`ordo-crew-list--entry', so the Status cell reads limited until 12:00.")

(defface ordo-crew-list-limited '((t :foreground "#2196f3"))
  "Face of the Status cell of a member waiting inside a usage limit.
Blue, not the stalled red: nothing is wrong, the member waits on a clock."
  :group 'ordo-crew)

(defvar-local ordo-crew-list--root nil
  "The project root this list shows.")

(defvar-local ordo-crew-list--by-work nil
  "Non-nil when this list shows one row per piece of work, not per member.")

(defconst ordo-crew-list--format
  [("" 1 nil) ("Member" 26 t) ("Status" 20 t) ("State" 8 t) ("Item" 44 nil) ("Id" 20 nil)]
  "The `tabulated-list-format' of the member grouping.")

(defun ordo-crew-list--member-status (member root)
  "Return MEMBER's status in ROOT's crew, named as in the status labels."
  (pcase (ordo-crew-member-status member root)
    ('needs-you 'blocked)
    ('idle 'ready)
    (status status)))

(defun ordo-crew-list--open-p (item)
  "Non-nil when ITEM still needs someone."
  (member (plist-get item :state) ordo-crew--open-states))

(defun ordo-crew-list--rows (root &optional all-items)
  "Return the rows for ROOT's crew as plists (:member :status :item).
One row per open item, and one for each member who owns none; the
human's items last.  Items owned by a name that is no longer a role are
kept, so nothing open is hidden.  A `limited' row also carries :until,
the member's reset time as HH:MM.  ALL-ITEMS, when given, is ROOT's
queue as already read, so a caller on a timer need not reread it."
  (let* ((items (seq-filter #'ordo-crew-list--open-p
                            (or all-items (ordo-crew-queue-list root))))
         (members (append (remove "human" (ordo-crew-members root)) (list "human")))
         rows)
    (dolist (member members)
      (let* ((human (equal member "human"))
             (session (unless human (ordo-crew-member-session member root)))
             (status (unless human (ordo-crew-list--member-status member root)))
             (until (and (eq status 'limited)
                         (when-let* ((reset (ordo-crew--limit-waiting session)))
                           (format-time-string "%H:%M" reset))))
             (owned (seq-filter (lambda (item) (equal (plist-get item :owner) member)) items)))
        (if owned
            (dolist (item owned)
              (push (list :member member :status status :item item :until until) rows))
          (unless human
            (push (list :member member :status status :item nil :until until) rows)))))
    (dolist (item items)
      (unless (member (plist-get item :owner) members)
        (push (list :member (plist-get item :owner) :status nil :item item) rows)))
    (nreverse rows)))

(defun ordo-crew-list--closed-count (root)
  "Return how many of ROOT's items are closed."
  (seq-count (lambda (item) (not (ordo-crew-list--open-p item)))
             (ordo-crew-queue-list root)))

(defun ordo-crew-list--entry (row)
  "Return the `tabulated-list-entries' element for ROW."
  (let* ((item (plist-get row :item))
         (state (plist-get item :state))
         (status (plist-get row :status))
         (label (assq status ordo-crew-list--status-labels))
         (urgent (or (equal state "PARKED") (eq status 'blocked))))
    (list row
          (vector (or (nth 1 label) " ")
                  (plist-get row :member)
                  (let ((text (if (eq status 'limited)
                                  (if-let* ((until (plist-get row :until)))
                                      (format "limited until %s" until)
                                    "limited")
                                (or (nth 2 label) ""))))
                    (cond ((eq status 'blocked) (propertize text 'face 'warning))
                          ((eq status 'limited) (propertize text 'face 'ordo-crew-list-limited))
                          (t text)))
                  (if state (propertize state 'face (if urgent 'warning 'default)) "—")
                  (concat (or (plist-get item :title) "")
                          (if (equal state "PARKED") (propertize "  ← decide" 'face 'warning) ""))
                  (or (plist-get item :id) "")))))

(defun ordo-crew-list--refresh ()
  "Recompute the current list's rows, in its grouping."
  (when ordo-crew-list--root
    (if ordo-crew-list--by-work
        (ordo-crew-work--refresh)
      ;; The work grouping sets its own columns, so they are set back here.
      (setq tabulated-list-format ordo-crew-list--format)
      (tabulated-list-init-header)
      (setq tabulated-list-entries
            (mapcar #'ordo-crew-list--entry (ordo-crew-list--rows ordo-crew-list--root)))
      (setq mode-line-process
            (format " %d closed" (ordo-crew-list--closed-count ordo-crew-list--root))))))

(defun ordo-crew-list-toggle-work ()
  "Group the list by piece of work, or back by member."
  (interactive)
  (setq ordo-crew-list--by-work (not ordo-crew-list--by-work))
  (revert-buffer))

(defvar-keymap ordo-crew-list-mode-map
  :parent tabulated-list-mode-map
  "RET" #'ordo-crew-list-goto
  "d" #'ordo-crew-list-decide
  "n" #'ordo-crew-list-new
  "o" #'ordo-crew-list-open
  "w" #'ordo-crew-list-toggle-work
  "e" #'ordo-crew-work-edit-status
  "s" #'ordo-crew-work-record-stage
  "b" #'ordo-crew-work-set-branch
  "a" #'ordo-crew-work-toggle-all)

(define-derived-mode ordo-crew-list-mode tabulated-list-mode "Crew"
  "Major mode listing a crew's members, their status and their work.
\\{ordo-crew-list-mode-map}"
  (setq tabulated-list-format ordo-crew-list--format)
  (setq tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'ordo-crew-list--refresh nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun ordo-crew-list (root)
  "Show the crew of the project at ROOT: members, status and work.
Returns the list buffer."
  (interactive (list (ordo-crew--read-root "Crew: ")))
  (let* ((root (ordo-crew--normal-root root))
         (buffer (get-buffer-create (format "*crew: %s*" (ordo-crew-project-name root)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'ordo-crew-list-mode) (ordo-crew-list-mode))
      (setq ordo-crew-list--root root)
      (ordo-crew-list--refresh)
      (tabulated-list-print t))
    (when (called-interactively-p 'interactive) (pop-to-buffer buffer))
    buffer))

(defun ordo-crew-list--row-at-point ()
  "Return the row at point, or fail."
  (or (tabulated-list-get-id) (user-error "No crew row here")))

(defun ordo-crew-list-goto ()
  "Go to the session of the member on this row.
A sleeping member is woken first, at once: the human asked for it.  That
also retries one that failed to start; see `ordo-crew-wake'.  Grouped
by work, open the queue at the row's latest item instead."
  (interactive)
  (if ordo-crew-list--by-work
      (ordo-crew-work-show)
    (ordo-crew-list--goto-member)))

(defun ordo-crew-list--goto-member ()
  "Go to the session of the member on this row; see `ordo-crew-list-goto'."
  (let* ((row (ordo-crew-list--row-at-point))
         (member (plist-get row :member))
         (session (and (not (equal member "human"))
                       (or (ordo-crew-member-session member ordo-crew-list--root)
                           (ordo-crew-wake member ordo-crew-list--root nil 'human)))))
    (if session
        (pop-to-buffer (ordo-chat-open session))
      (user-error "%s has no running session; M-x ordo-crew-start-profile" member))))

(defun ordo-crew-list-decide ()
  "Answer the parked item on this row."
  (interactive)
  ;; A work row carries its latest item's state and id itself.
  (let* ((row (ordo-crew-list--row-at-point))
         (item (or (plist-get row :item) row)))
    (unless (equal (plist-get item :state) "PARKED")
      (user-error "Nothing on this row is waiting for a decision"))
    (ordo-crew-decide-item ordo-crew-list--root (plist-get item :id))))

(defun ordo-crew-list-new ()
  "Create an item for this list's crew."
  (interactive)
  (let ((default-directory ordo-crew-list--root))
    (call-interactively #'ordo-crew-new)))

(defun ordo-crew-list-open ()
  "Open this list's queue file."
  (interactive)
  (ordo-crew-open ordo-crew-list--root))

(defun ordo-crew-list--refresh-root (root &rest _)
  "Refresh every crew list showing ROOT.
A list grouped by work only marks itself due: its redraw asks git about
every branch, and these hooks run inside a member's tool call."
  (ordo-crew--refresh-views 'ordo-crew-list-mode 'ordo-crew-list--root root
                            (lambda ()
                              (if ordo-crew-list--by-work
                                  (ordo-crew-work--refresh-soon root)
                                (ordo-crew-list--refresh)))))

(add-hook 'ordo-crew-changed-hook #'ordo-crew-list--refresh-root)
(add-hook 'ordo-crew-session-changed-hook #'ordo-crew-list--refresh-root)

;;; Grouping by work item
;;
;; `w' regroups the list: one row per piece of work -- every item
;; sharing a ref is one piece, an item without one is its own -- with its
;; current state, whether its branch has reached the crew's trunk, the
;; stages it has passed, and the one sentence its owner last wrote on
;; where it stands.  The member grouping shows who is doing what now; this
;; one shows what got done.  See docs/crew-design.md, "Grouped by work".

(defcustom ordo-crew-trunk "main"
  "The branch a crew's work is merged into, unless its profile sets `:trunk'."
  :type 'string
  :group 'ordo-crew)

(defcustom ordo-crew-stages nil
  "Stages a crew's work passes after it merges, unless its profile sets `:stages'.
Each is a plist:
  :name   the stage, e.g. \"deployed\" or \"live-checked\";
  :owner  who moves work through it: a member name or \"human\" (default);
  :check  optional: a shell command, run in the crew root, that prints the
          commit the stage has reached -- or a function of ROOT returning
          one.  A piece of work has reached the stage when its commit is an
          ancestor of that one.  Checks run in the background and are cached
          for `ordo-crew-check-minutes'; nothing waits on them.
Without :check, a stage is reached when someone records it (`crew_stage',
or `s' in the work grouping).  Stages show; they never act."
  :type '(repeat plist)
  :group 'ordo-crew)

(defcustom ordo-crew-check-minutes 5
  "How long a stage check's answer is trusted before it runs again."
  :type 'number
  :group 'ordo-crew)

(defun ordo-crew-work--stages (root)
  "Return the stages of ROOT's crew."
  (or (seq-some (lambda (profile) (plist-get (cdr profile) :stages))
                (ordo-crew--profiles-for-root root))
      ordo-crew-stages))

(defun ordo-crew-work--trunk (root)
  "Return the trunk branch for ROOT's crew."
  (or (seq-some (lambda (profile) (plist-get (cdr profile) :trunk))
                (ordo-crew--profiles-for-root root))
      ordo-crew-trunk))

(defun ordo-crew-work--first-sentence (text)
  "The first sentence of TEXT: up to the first full stop followed by a space.
A member's reason runs to a paragraph; a work row has room for one."
  (if (string-match "\\`\\(.+?[.!?]\\)\\(?: \\|\\'\\)" text)
      (match-string 1 text)
    text))

(defun ordo-crew-work--event-text (item)
  "The first sentence of ITEM's latest log line, without its time and author.
Bookkeeping lines -- a branch or status being set -- say nothing about
the work, so the latest line that is not one of those."
  (when-let* ((line (seq-find (lambda (l) (not (string-match-p "\\] \\(?:branch\\|status\\) by " l)))
                              (reverse (plist-get item :log)))))
    (ordo-crew-work--first-sentence
     (string-trim
      (replace-regexp-in-string "\\`\\[[^]]*\\] \\(?:[^:]*: \\)?" "" line)))))


(defun ordo-crew-work--git-lines (root input &rest args)
  "Run git ARGS in ROOT with INPUT, a string, as its stdin; return its lines."
  (let ((default-directory root))
    (with-temp-buffer
      (ignore-errors (apply #'call-process-region input nil "git" nil '(t nil) nil args))
      (split-string (buffer-string) "\n" t))))

(defun ordo-crew-work--repo (root branches trunk)
  "What ROOT's repository says about BRANCHES and TRUNK, as a plist.
:tips maps a branch to its commit, :merges maps a branch to the newest
merge into TRUNK that names it, and :reach is filled by
`ordo-crew-work--reaches-p'.  Two git calls answer for every branch: one
call per branch kept Emacs from reading the keyboard for 13 seconds."
  (let ((tips (make-hash-table :test 'equal))
        (merges (make-hash-table :test 'equal))
        (case-fold-search nil)
        sha)
    (cl-loop for branch in branches
             for line in (ordo-crew-work--git-lines
                          root (mapconcat (lambda (b) (concat b "^{commit}\n")) branches "")
                          "cat-file" "--batch-check")
             when (string-match "\\`\\([0-9a-f]+\\) commit [0-9]+\\'" line)
             do (puthash branch (match-string 1 line) tips))
    (dolist (line (ordo-crew-work--git-lines
                   root "" "log" trunk "--merges" "--format=%x00%H%n%B" "--"))
      (if (string-match "\\`\0\\([0-9a-f]+\\)\\'" line)
          (setq sha (match-string 1 line))
        (let ((start 0))
          (while (string-match "Merge branch '\\([^']+\\)'" line start)
            (setq start (match-end 0))
            (let ((branch (match-string 1 line)))
              (unless (gethash branch merges) (puthash branch sha merges)))))))
    (list :tips tips :merges merges :reach (make-hash-table :test 'equal))))

(defun ordo-crew-work--reaches-p (root repo sha commit)
  "Non-nil when SHA is COMMIT or an ancestor of it in ROOT.
REPO, from `ordo-crew-work--repo', keeps COMMIT's history, so one git
call answers for every SHA."
  (let* ((reach (plist-get repo :reach))
         (history (or (gethash commit reach)
                      (puthash commit
                               (let ((set (make-hash-table :test 'equal)))
                                 (dolist (c (ordo-crew-work--git-lines root "" "rev-list" commit "--") set)
                                   (puthash c t set)))
                               reach))))
    (gethash sha history)))

(defun ordo-crew-work--merged-commit (root branch trunk &optional repo)
  "Where BRANCH stands against TRUNK in ROOT's repository, as (STATE . SHA).
STATE is `yes', `no' or `unknown'; SHA is the commit that carries the
work onto TRUNK when it is known.  A branch deleted after it merged is
found by the merge commit naming it, which is the common case: a merged
branch is the first thing anyone cleans up.  REPO is what
`ordo-crew-work--repo' returned for a set of branches with BRANCH in it."
  (let ((repo (or repo (ordo-crew-work--repo root (list branch) trunk))))
    (if-let* ((tip (gethash branch (plist-get repo :tips))))
        (cons (if (ordo-crew-work--reaches-p root repo tip trunk) 'yes 'no) tip)
      (if-let* ((merge (gethash branch (plist-get repo :merges))))
          (cons 'yes merge)
        (cons 'unknown nil)))))

;;; Stage checks, in the background

(defvar ordo-crew-work--checks nil
  "Alist of ((ROOT . STAGE) TIME . COMMIT): each check's last answer.")

(defvar ordo-crew-work--running nil
  "The (ROOT . STAGE) checks running now.")

(defun ordo-crew-work--store (key commit)
  "Remember COMMIT as the answer for check KEY, and refresh its display."
  (setf (alist-get key ordo-crew-work--checks nil nil #'equal) (cons (current-time) commit))
  (setq ordo-crew-work--running (delete key ordo-crew-work--running))
  (ordo-crew-work--recompute (car key))
  (ordo-crew-work--refresh-root (car key)))

(defun ordo-crew-work--check (root stage)
  "The commit STAGE of ROOT's crew has reached, as last known, or nil.
Starts the check in the background when its answer is missing or stale;
never waits for it."
  (let* ((key (cons root (plist-get stage :name)))
         (hit (alist-get key ordo-crew-work--checks nil nil #'equal))
         (check (plist-get stage :check)))
    (when (and check
               (not (member key ordo-crew-work--running))
               (or (not hit)
                   (> (float-time (time-subtract nil (car hit)))
                      (* 60 ordo-crew-check-minutes))))
      (push key ordo-crew-work--running)
      (if (functionp check)
          (run-with-idle-timer
           0 nil (lambda ()
                   (ordo-crew-work--store
                    key (condition-case nil (funcall check root) (error nil)))))
        (let ((default-directory root)
              (out (generate-new-buffer " *crew stage check*")))
          (condition-case nil
              (make-process
               :name "crew-stage-check" :buffer out :noquery t
               :command (list shell-file-name shell-command-switch check)
               :sentinel (lambda (proc _event)
                           (unless (process-live-p proc)
                             (let ((commit (and (eql 0 (process-exit-status proc))
                                                (with-current-buffer out
                                                  (car (split-string (buffer-string)))))))
                               (kill-buffer out)
                               (ordo-crew-work--store key commit)))))
            (error (kill-buffer out) (ordo-crew-work--store key nil))))))
    (cdr hit)))

(defun ordo-crew-work--all-items (root)
  "ROOT's archived items, then its queue, each id once.
An item in both -- an archive interrupted between its two writes -- is
taken from the queue."
  (let* ((queue (ordo-crew-queue-list root))
         (ids (mapcar (lambda (i) (plist-get i :id)) queue)))
    (append (seq-remove (lambda (i) (member (plist-get i :id) ids))
                        (ordo-crew-archive-list root))
            queue)))

(defun ordo-crew-work--rows (root &optional items)
  "Return ROOT's work rows as plists, most recently created piece first.
ITEMS, when given, is ROOT's queue as already read."
  (let ((groups nil) (order nil))
    (dolist (item (or items (ordo-crew-work--all-items root)))
      (let ((key (or (plist-get item :ref) (plist-get item :id))))
        (unless (assoc key groups) (push key order))
        (setf (alist-get key groups nil nil #'equal)
              (append (alist-get key groups nil nil #'equal) (list item)))))
    (mapcar
     (lambda (key)
       (let* ((members (alist-get key groups nil nil #'equal))
              (latest (car (last members)))
              (status (seq-some (lambda (i) (plist-get i :status)) (reverse members)))
              (recorded (delete-dups
                         (mapcan (lambda (i)
                                   (delq nil (mapcar (lambda (line)
                                                       (and (string-match "\\] stage \\([^ ]+\\) by " line)
                                                            (match-string 1 line)))
                                                     (plist-get i :log))))
                                 members))))
         (list :ref key
               ;; The first item names the work; later ones are hand-offs and
               ;; reviews of it ("Review bundle 2200").
               :title (plist-get (car members) :title)
               :state (plist-get latest :state)
               :owner (plist-get latest :owner)
               :id (plist-get latest :id)
               :branch (seq-some (lambda (i) (plist-get i :branch)) (reverse members))
               :status status
               :cost (let ((costs (delq nil (mapcar (lambda (i) (plist-get i :cost)) members))))
                       (and costs (apply #'+ costs)))
               :recorded recorded
               :fallback (and (not status) (ordo-crew-work--event-text latest)))))
     order)))

(defun ordo-crew-work--progress (root row trunk stages &optional repo)
  "ROW's progress in ROOT: (MERGED . STAGE-STATES), one symbol per stage.
MERGED is `yes', `no', `unknown' or `none' (no branch).  Each stage is
`yes', `no', `pending' (its check has not answered), `unknown', or
`none' when the piece records no branch and nothing was recorded.
REPO is as for `ordo-crew-work--merged-commit'."
  (let* ((branch (plist-get row :branch))
         (repo (or repo (and branch (ordo-crew-work--repo root (list branch) trunk))))
         (merged (if branch (ordo-crew-work--merged-commit root branch trunk repo) '(none)))
         (sha (cdr merged)))
    (cons (car merged)
          (mapcar
           (lambda (stage)
             (cond
              ((member (plist-get stage :name) (plist-get row :recorded)) 'yes)
              ((eq (car merged) 'none) 'none)
              ((not (plist-get stage :check)) 'no)
              ((not sha) 'unknown)
              (t (let ((commit (ordo-crew-work--check root stage)))
                   (cond ((not commit)
                          (if (member (cons root (plist-get stage :name))
                                      ordo-crew-work--running)
                              'pending 'unknown))
                         ((ordo-crew-work--reaches-p root repo sha commit) 'yes)
                         (t 'no))))))
           stages))))

(defface ordo-crew-work-parked '((t :inherit warning :weight bold))
  "A work row waiting on the human."
  :group 'ordo-crew)
(defface ordo-crew-work-active '((t :inherit font-lock-function-name-face :weight bold))
  "A work row a member is working on."
  :group 'ordo-crew)
(defface ordo-crew-work-pending '((t :inherit font-lock-constant-face))
  "A work row queued for a member who has not started it."
  :group 'ordo-crew)
(defface ordo-crew-work-handed '((t :inherit font-lock-type-face))
  "A work row handed to another member."
  :group 'ordo-crew)
(defface ordo-crew-work-done '((t :inherit success))
  "A finished work row whose work has not reached the trunk."
  :group 'ordo-crew)
(defface ordo-crew-work-merged '((t :inherit success :weight bold))
  "A finished work row whose branch has reached the trunk."
  :group 'ordo-crew)
(defface ordo-crew-work-canceled '((t :inherit shadow))
  "A canceled work row."
  :group 'ordo-crew)

(defun ordo-crew-work--state-label (row progress)
  "Return ROW's state for the work grouping, given its PROGRESS.
Finished work whose branch has reached the trunk reads MERGED: the one
fact a Merged column used to spend seven characters on."
  (let ((state (or (plist-get row :state) "")))
    (if (and (eq (car progress) 'yes) (member state '("DONE" "HANDED")))
        "MERGED"
      state)))

(defun ordo-crew-work--state-face (label)
  "The face for state LABEL."
  (pcase label
    ("PARKED" 'ordo-crew-work-parked)
    ("ACTIVE" 'ordo-crew-work-active)
    ("PENDING" 'ordo-crew-work-pending)
    ("HANDED" 'ordo-crew-work-handed)
    ("DONE" 'ordo-crew-work-done)
    ("MERGED" 'ordo-crew-work-merged)
    ("CANCELED" 'ordo-crew-work-canceled)
    (_ 'default)))

(defun ordo-crew-work--mark (state)
  "The work grouping's mark for progress STATE."
  (pcase state
    ('yes (propertize "✓" 'face 'success))
    ('no "—")
    ('pending "…")
    ('unknown "?")
    (_ "")))

(defun ordo-crew-work--entry (row progress)
  "Return the `tabulated-list-entries' element for ROW with its PROGRESS."
  (let ((label (ordo-crew-work--state-label row progress)))
    (list row
          (vconcat
           (vector (or (plist-get row :ref) "")
                   (propertize label 'face (ordo-crew-work--state-face label))
                   (if-let* ((cost (plist-get row :cost))) (format "%.2f" cost) ""))
           (mapcar #'ordo-crew-work--mark (cdr progress))
           (vector (or (plist-get row :title) "")
                   (if (plist-get row :status)
                       (plist-get row :status)
                     (propertize (or (plist-get row :fallback) "") 'face 'shadow)))))))

(defun ordo-crew-work--housekeeping-p (row)
  "Non-nil when ROW is closed and has no ref: a slate, a note, a one-off."
  (and (equal (plist-get row :ref) (plist-get row :id))
       (member (plist-get row :state) '("DONE" "CANCELED" "HANDED"))))

;;; What waits on the human

(defvar ordo-crew-work--waiting nil
  "Alist of (ROOT TIME . WAITING), WAITING a list of (REF . STAGE).")

(defun ordo-crew-work--waiting-in (rows-progress stages)
  "The (REF . STAGE) pairs in ROWS-PROGRESS waiting on the human.
A piece waits at the first of STAGES it has not reached, once it has
merged, when the human owns that stage."
  (delq nil
        (mapcar (lambda (rp)
                  (let ((row (car rp)) (progress (cdr rp)))
                    (when (eq (car progress) 'yes)
                      (let ((i (seq-position (cdr progress) 'yes (lambda (a b) (not (eq a b))))))
                        (when-let* ((stage (and i (nth i stages))))
                          (when (and (equal (or (plist-get stage :owner) "human") "human")
                                     (eq (nth i (cdr progress)) 'no))
                            (cons (plist-get row :ref) (plist-get stage :name))))))))
                rows-progress)))

(defun ordo-crew-work--rows-progress (root rows)
  "Return ROWS of ROOT's work as (ROW . PROGRESS) pairs.
Also remembers which of them wait on the human at a stage; housekeeping
rows never do."
  (let* ((stages (ordo-crew-work--stages root))
         (trunk (ordo-crew-work--trunk root))
         (branches (delete-dups (delq nil (mapcar (lambda (row) (plist-get row :branch)) rows))))
         (repo (ordo-crew-work--repo root branches trunk))
         (rp (mapcar (lambda (row)
                       (cons row (ordo-crew-work--progress root row trunk stages repo)))
                     rows)))
    (setf (alist-get root ordo-crew-work--waiting nil nil #'equal)
          (cons (current-time)
                (ordo-crew-work--waiting-in
                 (seq-remove (lambda (x) (ordo-crew-work--housekeeping-p (car x))) rp)
                 stages)))
    rp))

(defun ordo-crew-work--recompute (root)
  "Recompute what in ROOT's crew waits on the human, and remember it."
  (condition-case nil
      (ordo-crew-work--rows-progress
       root (seq-remove #'ordo-crew-work--housekeeping-p (ordo-crew-work--rows root)))
    (error nil)))

(defun ordo-crew-work-waiting (root)
  "What in ROOT's crew waits on the human at a stage, as last computed.
Cheap enough for a status bar: recomputes on an idle timer once its
answer is older than `ordo-crew-check-minutes'."
  (let ((hit (alist-get root ordo-crew-work--waiting nil nil #'equal)))
    (when (or (not hit)
              (> (float-time (time-subtract nil (car hit))) (* 60 ordo-crew-check-minutes)))
      (setf (alist-get root ordo-crew-work--waiting nil nil #'equal)
            (cons (current-time) (cdr hit)))
      (run-with-idle-timer 2 nil #'ordo-crew-work--recompute root))
    (cdr hit)))

(defvar-local ordo-crew-work--all nil
  "Non-nil when this work grouping also shows housekeeping rows.")

(defun ordo-crew-work--format (stages &optional rows width)
  "The `tabulated-list-format' for a work grouping with STAGES, ROWS and WIDTH.
Columns fit what they hold, so the title and status start as far left as
they can: Ref is as wide as the longest ref (at most 8, so a long one
is cut), and Title as the longest title, but never more than 45% of
what the window has left, so the status keeps room for its sentence.
WIDTH defaults to 100."
  (let* ((width (or width 100))
         (longest (lambda (key floor cap)
                    (min cap (max floor (apply #'max 0 (mapcar (lambda (r) (length (or (plist-get r key) "")))
                                                                 rows))))))
         (ref (funcall longest :ref 3 8))
         (marks (mapcar (lambda (st) (let ((n (plist-get st :name))) (list n (1+ (length n)) t)))
                        stages))
         (used (+ ref 1 9 7 (apply #'+ (mapcar #'cadr marks))))
         (title (min (funcall longest :title 10 200) (max 20 (floor (* 0.45 (- width used)))))))
    (vconcat (vector (list "Ref" ref t) (list "State" 8 t) (list "Cost" 6 t))
             marks
             (vector (list "Title" title t) (list "Status" 0 nil)))))

(defun ordo-crew-work--refresh ()
  "Recompute the current list's rows, one per piece of work."
  (when ordo-crew-list--root
    (let* ((root ordo-crew-list--root)
           (stages (ordo-crew-work--stages root))
           (trunk (ordo-crew-work--trunk root))
           (rows (ordo-crew-work--rows root))
           (shown (if ordo-crew-work--all rows
                    (seq-remove #'ordo-crew-work--housekeeping-p rows)))
           (rp (ordo-crew-work--rows-progress root shown)))
      (setq tabulated-list-format
            (ordo-crew-work--format
             stages shown (let ((w (get-buffer-window (current-buffer) t)))
                            (if w (window-body-width w) 100))))
      (tabulated-list-init-header)
      (setq tabulated-list-entries
            (mapcar (lambda (x) (ordo-crew-work--entry (car x) (cdr x))) rp))
      (setq mode-line-process
            (format " trunk:%s%s" trunk
                    (if ordo-crew-work--all ""
                      (format "  (%d housekeeping hidden; a shows)"
                              (- (length rows) (length shown)))))))))

(defun ordo-crew-work--row-at-point ()
  "Return the work row at point, or signal."
  (unless ordo-crew-list--by-work
    (user-error "Press w to group the list by work first"))
  (or (tabulated-list-get-id) (user-error "No piece of work here")))

(defun ordo-crew-work-show ()
  "Open the queue file at this row's latest item."
  (interactive)
  (let ((row (ordo-crew-work--row-at-point)))
    (find-file (ordo-crew-queue-file ordo-crew-list--root))
    (goto-char (or (org-find-property "CREW_ID" (plist-get row :id)) (point-min)))
    (org-fold-show-subtree)))

(defun ordo-crew-work-edit-status ()
  "Rewrite this row's one-sentence status."
  (interactive)
  (let* ((row (ordo-crew-work--row-at-point))
         (text (read-string "Status (one sentence): "
                            (or (plist-get row :status) (plist-get row :fallback)))))
    (ordo-crew-queue-set-status ordo-crew-list--root "human" (plist-get row :id) text)
    (revert-buffer)))

(defun ordo-crew-work-record-stage ()
  "Record, as the human, that this row's work reached a stage."
  (interactive)
  (let* ((row (ordo-crew-work--row-at-point))
         (names (mapcar (lambda (st) (plist-get st :name))
                        (ordo-crew-work--stages ordo-crew-list--root)))
         (stage (if names (completing-read "Stage reached: " names nil t)
                  (user-error "This crew declares no stages")))
         (evidence (read-string (format "How do you know %s reached %s? " (plist-get row :ref) stage))))
    (ordo-crew-queue-stage ordo-crew-list--root "human" (plist-get row :id) stage evidence)
    (revert-buffer)))

(defun ordo-crew-work-set-branch ()
  "Record this row's git branch."
  (interactive)
  (let ((row (ordo-crew-work--row-at-point)))
    (ordo-crew-queue-set-branch ordo-crew-list--root "human" (plist-get row :id)
                                       (read-string "Branch: " (plist-get row :branch)))
    (revert-buffer)))

(defun ordo-crew-work-toggle-all ()
  "Show or hide closed rows with no ref."
  (interactive)
  (setq ordo-crew-work--all (not ordo-crew-work--all))
  (revert-buffer))

(defun ordo-crew-work--refresh-root (root &rest _)
  "Refresh every crew list showing ROOT's work grouping."
  (ordo-crew--refresh-views 'ordo-crew-list-mode 'ordo-crew-list--root root
                            (lambda () (when ordo-crew-list--by-work
                                         (ordo-crew-work--refresh)))))

(defvar ordo-crew-work--due nil
  "The roots whose work groupings a queue change has left due a redraw.")

(defun ordo-crew-work--refresh-due ()
  "Redraw the work groupings of every root in `ordo-crew-work--due'."
  (let ((roots ordo-crew-work--due))
    (setq ordo-crew-work--due nil)
    (mapc #'ordo-crew-work--refresh-root roots)))

(defun ordo-crew-work--refresh-soon (root &rest _)
  "Redraw ROOT's work groupings once Emacs is idle.
A redraw rereads the queue and its archive and asks git about every
branch, and the queue changes inside a member's tool call, which has a
time limit: so the change only marks the grouping due, once however
many changes arrive together."
  (unless ordo-crew-work--due
    (run-with-idle-timer 0.5 nil #'ordo-crew-work--refresh-due))
  (cl-pushnew (ordo-crew--normal-root root) ordo-crew-work--due :test #'equal))

(add-hook 'ordo-crew-changed-hook #'ordo-crew-work--refresh-soon)

;;; Health: one dot for the whole crew

(defface ordo-crew-health-working '((t :foreground "#4caf50"))
  "Face of the health dot when the crew is working and nothing is stuck."
  :group 'ordo-crew)

(defface ordo-crew-health-attention '((t :inherit warning))
  "Face of the health dot when something waits on you."
  :group 'ordo-crew)

(defface ordo-crew-health-limited '((t :foreground "#2196f3"))
  "Face of the health dot when a member waits inside a usage limit.
Worse than working, better than waiting on you: a limit needs the clock."
  :group 'ordo-crew)

(defface ordo-crew-health-stalled '((t :inherit error))
  "Face of the health dot when open work is not moving."
  :group 'ordo-crew)

(defface ordo-crew-health-idle '((t :inherit shadow))
  "Face of the health dot when the crew is running and has nothing open."
  :group 'ordo-crew)

(defconst ordo-crew--health-rank '(stalled attention limited working idle)
  "Health states, worst first.")

(defcustom ordo-crew-run-regexp nil
  "Regexp matching the command line of a long run a member waits on, or nil.
A member that starts a gate run and goes idle until it finishes is not
stuck: while a process matching this regexp runs in the member's working
directory, the member counts as working.  \"scripts/check\\\\.sh\" is
one project's.  nil looks for no runs."
  :type '(choice (const :tag "None" nil) regexp)
  :group 'ordo-crew)

(defcustom ordo-crew-run-claim-regexp nil
  "Regexp an item's checkpoint matches when its owner waits on a run, or nil.
When the owner is idle, no run is alive in its directory, and the
checkpoint still matches, the run died without a result: the crew is
stalled, and the health says which item.  \"\\\\bgate running\\\\b\" is
one project's.  nil checks no checkpoint."
  :type '(choice (const :tag "None" nil) regexp)
  :group 'ordo-crew)

(defvar ordo-crew-runs-function #'ordo-crew--live-runs
  "Function of ROOT returning live runs as an alist (MEMBER . DESCRIPTION).")

(defun ordo-crew--process-cwd (pid)
  "The working directory of process PID, or nil where it cannot be read."
  (ignore-errors (file-name-as-directory (file-truename (format "/proc/%d/cwd" pid)))))

(defvar ordo-crew--runs-cache nil
  "Alist of (ROOT TIME . RUNS): each crew's live runs as last scanned.")

(defvar ordo-crew--runs-max-age 30
  "Seconds a scan for live runs is trusted before the next one.")

(defun ordo-crew--live-runs (root)
  "Live runs in ROOT's members' directories, as (MEMBER . DESCRIPTION).
None without `ordo-crew-run-regexp'.  The scan reads every process on
the machine and the health dot asks on each redraw, so an answer is kept
for `ordo-crew--runs-max-age' seconds."
  (when ordo-crew-run-regexp
    (let ((hit (alist-get root ordo-crew--runs-cache nil nil #'equal)))
      (if (and hit (< (float-time (time-subtract nil (car hit))) ordo-crew--runs-max-age))
          (cdr hit)
        (let ((runs (ordo-crew--scan-runs root)))
          (setf (alist-get root ordo-crew--runs-cache nil nil #'equal)
                (cons (current-time) runs))
          runs)))))

(defun ordo-crew--scan-runs (root)
  "Scan for the live runs in ROOT's members' directories.
A run is a process whose command line matches `ordo-crew-run-regexp'
and whose working directory is the member's own, or below it."
  (let ((dirs (delq nil (mapcar (lambda (session)
                                  (let ((dir (ordo-session-project session)))
                                    (and dir (cons (ordo-crew--get session :member)
                                                   (file-name-as-directory (file-truename dir))))))
                                (ordo-crew--member-sessions root))))
        runs)
    (when dirs
      (dolist (pid (list-system-processes))
        (let* ((attrs (process-attributes pid))
               (args (alist-get 'args attrs)))
          (when (and args (string-match-p ordo-crew-run-regexp args))
            (let* ((cwd (ordo-crew--process-cwd pid))
                   (owner (and cwd (seq-find (lambda (d) (string-prefix-p (cdr d) cwd)) dirs))))
              (when (and owner (not (assoc (car owner) runs)))
                (let ((etime (alist-get 'etime attrs)))
                  (push (cons (car owner)
                              (format "run in progress, %d min"
                                      (if etime (/ (truncate (float-time etime)) 60) 0)))
                        runs))))))))
    runs))

(defvar ordo-crew-waiting-function #'ordo-crew-work-waiting
  "Function of ROOT returning the (REF . STAGE) pairs waiting on the human.
nil means no stages.")

(defun ordo-crew-health (root &optional all-items)
  "Return the health of ROOT's crew as (STATE . REASON).
STATE is, worst first:
  `stalled'   a member is stuck (see `ordo-crew--member-stuck'), a
              member failed to start twice in a row (see
              `ordo-crew--failed-starts'),
              an open item's owner is not running (a sleeping one
              is not orphaned), an item's checkpoint
              says a run is in progress and none is alive, or there is
              open work, no member is working and no run is alive;
  `attention' something waits on the human: a parked item, an item the
              human owns (a gate bundle only once its gate stops), a
              member blocked on a prompt, a wake queued
              under :max-awake past `ordo-crew-stall-minutes', or -- when no
              member is working -- merged work at a stage the human owns;
  `limited'   a member waits inside a usage limit whose reset has not
              come (see `ordo-crew--limit-waiting'): nothing is wrong
              and nothing needs a person, only the clock, so open work
              it owns does not read stalled;
  `working'   at least one member is working, a member's run (see
              `ordo-crew-run-regexp') is alive, the gate is running a
              bundle or a lead session is in a turn, and nothing above
              holds;
  `idle'      members are running and nothing is open.
REASON is one line saying why.  ALL-ITEMS is as for
`ordo-crew-list--rows'."
  (let* ((rows (ordo-crew-list--rows root all-items))
         (stuck (seq-filter (lambda (r) (eq (plist-get r :status) 'stuck)) rows))
         (open (seq-filter (lambda (r) (plist-get r :item)) rows))
         (member-rows (seq-remove (lambda (r) (equal (plist-get r :member) "human")) rows))
         (status-of (lambda (name)
                      (plist-get (seq-find (lambda (r) (equal (plist-get r :member) name)) member-rows)
                                 :status)))
         (working (delete-dups (mapcar (lambda (r) (plist-get r :member))
                                       (seq-filter (lambda (r) (eq (plist-get r :status) 'working))
                                                   member-rows))))
         (blocked (delete-dups (mapcar (lambda (r) (plist-get r :member))
                                       (seq-filter (lambda (r) (eq (plist-get r :status) 'blocked))
                                                   member-rows))))
         (limited (seq-filter (lambda (r) (eq (plist-get r :status) 'limited)) member-rows))
         ;; A sleeping owner is not orphaned: a nudge or the watch tick
         ;; wakes it, and its PARKED item waits on the human.
         (orphaned (seq-filter (lambda (r)
                                 (let ((owner (plist-get r :member)))
                                   (and (not (equal owner "human"))
                                        (memq (funcall status-of owner) '(not-running nil)))))
                               open))
         ;; A gate bundle the human owns asks nothing while its gate is
         ;; still merging, checking or bisecting: it waits on the human
         ;; only once it parks or its check passes (`await').
         (gate-busy (lambda (r)
                      (member (cdr (assoc "GATE_STATE" (plist-get (plist-get r :item) :gate)))
                              '("merge" "check" "trunk" "bisect" "alone"))))
         (yours (seq-filter (lambda (r)
                              (or (equal (plist-get (plist-get r :item) :state) "PARKED")
                                  (and (equal (plist-get r :member) "human")
                                       (not (funcall gate-busy r)))))
                            open))
         (crew-work (seq-remove (lambda (r) (equal (plist-get r :member) "human")) open))
         ;; Work no member's status shows: the gate checking a bundle while
         ;; every worker is free, and a lead session in a turn.  Without
         ;; them the dot read idle through a whole check.
         (gating (seq-filter gate-busy open))
         (leading (let (titles)
                    (maphash (lambda (id lead-root)
                               (when-let* (((equal (ordo-crew--normal-root lead-root)
                                                   (ordo-crew--normal-root root)))
                                           (session (ordo-session-get id))
                                           ((eq (ordo-session-status session) 'working)))
                                 (push (ordo-session-title session) titles)))
                             ordo-crew--leads)
                    titles))
         (title (lambda (r) (plist-get (plist-get r :item) :title)))
         (runs (ignore-errors (funcall ordo-crew-runs-function root)))
         (claimed-dead
          (lambda ()
            (seq-find (lambda (r)
                        (let ((owner (plist-get r :member))
                              (checkpoint (plist-get (plist-get r :item) :checkpoint)))
                          (and checkpoint ordo-crew-run-claim-regexp
                               (string-match-p ordo-crew-run-claim-regexp checkpoint)
                               (not (member owner working))
                               (not (assoc owner runs)))))
                      crew-work)))
         ;; A run started since the last scan is not dead: when the scan
         ;; predates the checkpoint that claims the run, look again before
         ;; saying so.  Log times are to the minute, so "predates" allows
         ;; a minute; a run dead for longer costs no extra scans.
         (dead-run (when-let* ((dead (funcall claimed-dead)))
                     (let* ((scanned (car (alist-get root ordo-crew--runs-cache nil nil #'equal)))
                            (line (seq-find (lambda (l) (string-match-p "\\] checkpoint by " l))
                                            (reverse (plist-get (plist-get dead :item) :log))))
                            (claimed (and line (ordo-crew--line-time line))))
                       (if (and scanned claimed (time-less-p (time-add claimed 60) scanned))
                           dead
                         (let ((ordo-crew--runs-max-age 0))
                           (setq runs (ignore-errors (funcall ordo-crew-runs-function root)))
                           (funcall claimed-dead))))))
         (running (seq-remove (lambda (run) (member (car run) working)) runs))
         (waits (ordo-crew--wake-waits root))
         (failing (seq-filter (lambda (e) (and (equal (caar e) (ordo-crew--normal-root root))
                                                (>= (cdr e) 2)))
                              ordo-crew--failed-starts))
         (at-stage (and ordo-crew-waiting-function
                        (ignore-errors (funcall ordo-crew-waiting-function root)))))
    (cond
     (stuck
      (let* ((name (plist-get (car stuck) :member))
             (session (ordo-crew-member-session name root)))
        (cons 'stalled (format "%s %s" name (or (and session (ordo-crew--member-stuck session))
                                                 "is stuck")))))
     (failing
      (cons 'stalled (mapconcat (lambda (e)
                                  (format "%s failed to start %d times; RET on it in the crew list retries"
                                          (cdar e) (cdr e)))
                                failing "; ")))
     (orphaned
      (cons 'stalled (format "%s is owned by %s, which is not running"
                             (funcall title (car orphaned)) (plist-get (car orphaned) :member))))
     (dead-run
      (cons 'stalled (format "%s: %s says a run is in progress, but none is alive"
                             (funcall title dead-run) (plist-get dead-run :member))))
     (waits
      (cons 'attention
            (mapconcat (lambda (w)
                         (format "%s has waited %d min to wake; RET on it in the crew list starts it"
                                 (car w) (cdr w)))
                       waits "; ")))
     ((and crew-work (not working) (not running) (not blocked) (not yours)
           (not limited))
      (cons 'stalled (format "%d open item%s and no member is working"
                             (length crew-work) (if (cdr crew-work) "s" ""))))
     ((or yours blocked)
      (cons 'attention
            (string-join
             (delq nil (list (and yours (format "%d waiting on you" (length yours)))
                             (and blocked (format "%s blocked" (string-join blocked ", ")))))
             "; ")))
     ((and at-stage (not working) (not running))
      (cons 'attention
            (format "%d waiting on you at a stage: %s"
                    (length at-stage)
                    (mapconcat (lambda (w) (format "%s %s" (car w) (cdr w))) at-stage ", "))))
     (limited
      (cons 'limited
            (string-join
             (mapcar (lambda (r)
                       (if-let* ((until (plist-get r :until)))
                           (format "%s limited until %s" (plist-get r :member) until)
                         (format "%s limited" (plist-get r :member))))
                     limited)
             "; ")))
     ((or working running gating leading)
      (cons 'working
            (string-join
             (append (and working (list (format "%s working" (string-join working ", "))))
                     (and gating (list "the gate is running a bundle"))
                     (and leading (list (format "%d lead session%s working"
                                                (length leading) (if (cdr leading) "s" ""))))
                     (mapcar (lambda (run) (format "%s %s" (car run) (cdr run))) running))
             "; ")))
     (t (cons 'idle "running, nothing open")))))

(defvar ordo-crew--health-cache nil
  "Alist of (ROOT MTIME . ITEMS): each queue as last read, by file time.")

(defun ordo-crew--cached-items (root)
  "ROOT's queue items, reread only when its file has changed."
  (let* ((file (ordo-crew-queue-file root))
         (mtime (file-attribute-modification-time (file-attributes file)))
         (hit (assoc root ordo-crew--health-cache)))
    (if (and hit (equal (cadr hit) mtime))
        (cddr hit)
      (let ((items (and mtime (ordo-crew-queue-list root))))
        (setf (alist-get root ordo-crew--health-cache nil nil #'equal)
              (cons mtime items))
        items))))

(defun ordo-crew--open-work (root)
  "Open ROOT's crew list grouped by work: the overview the dot stands for."
  (with-current-buffer (ordo-crew-list root)
    (unless ordo-crew-list--by-work (ordo-crew-list-toggle-work))
    (pop-to-buffer (current-buffer))))

;;;###autoload
(defun ordo-crew-status-segment ()
  "Return a dot for every running crew's worst health, or nil if none is running.
For a status bar: the queue is reread only when its file changes, so
calling this every few seconds costs a stat per crew.  Hovering names
the reason; clicking opens the crew list grouped by work.  Never signals."
  (condition-case nil
      (when-let* ((roots (ordo-crew--running-roots)))
        (let* ((healths (mapcar (lambda (root)
                                  (cons root
                                        ;; A queue that cannot be read -- unsaved
                                        ;; edits in its buffer -- stops every member,
                                        ;; so the dot says so instead of vanishing.
                                        (condition-case err
                                            (ordo-crew-health
                                             root (ordo-crew--cached-items root))
                                          (ordo-crew-error (cons 'stalled (cadr err))))))
                                roots))
               (worst (car (seq-sort-by (lambda (h) (seq-position ordo-crew--health-rank
                                                                   (cadr h)))
                                        #'< healths)))
               (state (cadr worst))
               (map (make-sparse-keymap)))
          (define-key map [tab-bar mouse-1]
                      (lambda () (interactive) (ordo-crew--open-work (car worst))))
          (define-key map [mode-line mouse-1]
                      (lambda () (interactive) (ordo-crew--open-work (car worst))))
          (propertize "●"
                      'face (intern (format "ordo-crew-health-%s" state))
                      'help-echo (mapconcat (lambda (h)
                                              (format "crew %s: %s"
                                                      (ordo-crew-project-name (car h))
                                                      (cddr h)))
                                            healths "\n")
                      'local-map map
                      'mouse-face 'highlight)))
    (error nil)))

(provide 'ordo-crew-list)
;;; ordo-crew-list.el ends here
