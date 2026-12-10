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
;; file, g refreshes.  It refreshes itself when the queue changes or a
;; member's status may have changed -- no timer.

;;; Code:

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
  "Recompute the current list's rows."
  (when ordo-crew-list--root
    (setq tabulated-list-entries
          (mapcar #'ordo-crew-list--entry (ordo-crew-list--rows ordo-crew-list--root)))
    (setq mode-line-process
          (format " %d closed" (ordo-crew-list--closed-count ordo-crew-list--root)))))

(defvar-keymap ordo-crew-list-mode-map
  :parent tabulated-list-mode-map
  "RET" #'ordo-crew-list-goto
  "d" #'ordo-crew-list-decide
  "n" #'ordo-crew-list-new
  "o" #'ordo-crew-list-open)

(define-derived-mode ordo-crew-list-mode tabulated-list-mode "Crew"
  "Major mode listing a crew's members, their status and their work.
\\{ordo-crew-list-mode-map}"
  (setq tabulated-list-format
        [("" 1 nil) ("Member" 26 t) ("Status" 20 t) ("State" 8 t) ("Item" 44 nil) ("Id" 20 nil)])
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
also retries one that failed to start; see `ordo-crew-wake'."
  (interactive)
  (let* ((row (ordo-crew-list--row-at-point))
         (member (plist-get row :member))
         (session (and (not (equal member "human"))
                       (or (ordo-crew-member-session member ordo-crew-list--root)
                           (ordo-crew-wake member ordo-crew-list--root nil 'human)))))
    (if session
        (pop-to-buffer (ordo-chat-open session))
      (user-error "%s has no running session; M-x ordo-crew-start" member))))

(defun ordo-crew-list-decide ()
  "Answer the parked item on this row."
  (interactive)
  (let ((item (plist-get (ordo-crew-list--row-at-point) :item)))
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
  "Refresh every crew list showing ROOT."
  (ordo-crew--refresh-views 'ordo-crew-list-mode 'ordo-crew-list--root root
                            #'ordo-crew-list--refresh))

(add-hook 'ordo-crew-changed-hook #'ordo-crew-list--refresh-root)
(add-hook 'ordo-crew-session-changed-hook #'ordo-crew-list--refresh-root)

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

(defvar ordo-crew-waiting-function nil
  "Function of ROOT returning the (REF . STAGE) pairs waiting on the human.
Set by `ordo-crew-board' when it loads; nil means no stages.")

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
              human owns, a member blocked on a prompt, a wake queued
              under :max-awake past `ordo-crew-stall-minutes', or -- when no
              member is working -- merged work at a stage the human owns;
  `limited'   a member waits inside a usage limit whose reset has not
              come (see `ordo-crew--limit-waiting'): nothing is wrong
              and nothing needs a person, only the clock, so open work
              it owns does not read stalled;
  `working'   at least one member is working, or a member's run (see
              `ordo-crew-run-regexp') is alive, and nothing above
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
         (yours (seq-filter (lambda (r)
                              (or (equal (plist-get (plist-get r :item) :state) "PARKED")
                                  (equal (plist-get r :member) "human")))
                            open))
         (crew-work (seq-remove (lambda (r) (equal (plist-get r :member) "human")) open))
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
     ((or working running)
      (cons 'working
            (string-join
             (append (and working (list (format "%s working" (string-join working ", "))))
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

(declare-function ordo-crew-board "ordo-crew-board")

(defun ordo-crew--open-board (root)
  "Open the board for ROOT's crew: the overview the dot stands for."
  (require 'ordo-crew-board)
  (ordo-crew-board root))

;;;###autoload
(defun ordo-crew-status-segment ()
  "Return a dot for every running crew's worst health, or nil if none is running.
For a status bar: the queue is reread only when its file changes, so
calling this every few seconds costs a stat per crew.  Hovering names
the reason; clicking opens the board.  Never signals."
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
                      (lambda () (interactive) (ordo-crew--open-board (car worst))))
          (define-key map [mode-line mouse-1]
                      (lambda () (interactive) (ordo-crew--open-board (car worst))))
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
