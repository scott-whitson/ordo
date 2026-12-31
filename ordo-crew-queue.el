;;; ordo-crew-queue.el --- The crew work queue, stored in Org -*- lexical-binding: t; -*-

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

;; One Org file per project holds the crew's work queue.  Each item is a
;; top-level heading whose TODO keyword is its state, whose properties say
;; who owns it, and whose "Log" child grows by one line per transition.
;; Only Emacs writes these files; agents reach them through
;; `ordo-crew-mcp-dispatch'.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'seq)
(require 'subr-x)

(defgroup ordo-crew nil
  "A crew of ordo sessions sharing a work queue."
  :group 'tools
  :prefix "ordo-crew-")

(defcustom ordo-crew-directory (locate-user-emacs-file "ordo-crew/")
  "Directory holding one crew queue file per project."
  :type 'directory)

(defvar ordo-crew-changed-hook nil
  "Hook run after every queue change.
Each function is called with three arguments: the project root, the
item id, and the verb, a symbol such as `create' or `handoff'.")

(defvar ordo-crew--said nil
  "What the write whose hook is running said on its item, as (ACTOR . TEXT).
Bound while `ordo-crew-changed-hook' runs for a note (verb `note') and
for a line ordo wrote itself (verbs `pool' and `gate'), where ACTOR is
nil.  Nil for every other write.  The pool reads it to deliver the text
to the session that works the item; see `ordo-crew--slot-tell'.")

(define-error 'ordo-crew-error "ordo-crew")

(defun ordo-crew-slot-name-p (name)
  "Non-nil when NAME has the form of a pool slot's name.
A slot is `w-N', with or without @PROJECT; see `ordo-crew-profiles'."
  (and (stringp name)
       (string-match-p "\\`w-[1-9][0-9]*\\(?:@.*\\)?\\'" name)))

(defconst ordo-crew-lead-actor "lead"
  "The name every lead session writes to the queue as.
It is reserved, as `gate' is.  A member's own name always ends in
@PROJECT, so no member has it; see `ordo-crew-lead'.")

(defconst ordo-crew--todo-line
  "#+TODO: PENDING ACTIVE PARKED | DONE HANDED CANCELED"
  "The TODO keyword line every queue file starts with.")

(defun ordo-crew--fail (format-string &rest args)
  "Signal `ordo-crew-error' with FORMAT-STRING and ARGS."
  (signal 'ordo-crew-error (list (apply #'format format-string args))))

(defun ordo-crew-project-name (root)
  "Return the project name for ROOT, a directory."
  (file-name-nondirectory (directory-file-name (expand-file-name root))))

(defun ordo-crew-queue-file (root)
  "Return the queue file for the project at ROOT.
Named after the project and a short hash of its full path, so two
projects in folders with the same name never share a queue."
  (let ((dir (file-name-as-directory (expand-file-name root))))
    (expand-file-name (format "%s-%s.org" (ordo-crew-project-name dir)
                              (substring (secure-hash 'sha1 dir) 0 6))
                      ordo-crew-directory)))

(defun ordo-crew--ensure-header (root)
  "Give the current, empty buffer the queue header for ROOT."
  (when (= (buffer-size) 0)
    (insert (format "#+TITLE: crew: %s\n#+CREW_ROOT: %s\n%s\n\n"
                    (ordo-crew-project-name root)
                    (file-name-as-directory (expand-file-name root))
                    ordo-crew--todo-line))
    (org-mode-restart)))

(defun ordo-crew--sync-with-disk ()
  "Make the current queue buffer match its file, or refuse."
  (when (and (buffer-file-name) (not (verify-visited-file-modtime)))
    (cond
     ((buffer-modified-p)
      (ordo-crew--fail "%s has unsaved edits and changed on disk; save or revert it first"
                       (buffer-file-name)))
     ((file-exists-p (buffer-file-name)) (revert-buffer t t t))
     ;; The file was removed under a live buffer: the queue is empty now,
     ;; and `revert-buffer' would signal on every call until the buffer died.
     (t (erase-buffer)
        (clear-visited-file-modtime)
        (set-buffer-modified-p nil)))))

(defun ordo-crew--discard-changes ()
  "Throw away what is unsaved in the current queue buffer.
Called when a write fails part-way, so a half-written item is never
saved and never mistaken for a human's unsaved edit."
  (if (and (buffer-file-name) (file-exists-p (buffer-file-name)))
      (revert-buffer t t t)
    (erase-buffer)
    (set-buffer-modified-p nil)))

(defun ordo-crew--quiet-org ()
  "Turn off Org's element cache in the current buffer.
The crew writes this buffer by inserting and deleting text, often while
the human has it open, and the cache falls out of step with edits made
that way: \"org-element--cache: Added org-data parent to non-headline
element\", nine times in one morning on a live queue.  Nothing here reads
the cache, so it is only ever a source of those warnings."
  (setq-local org-element-use-cache nil)
  (when (fboundp 'org-element-cache-reset) (org-element-cache-reset)))

(defun ordo-crew--write (fn)
  "Call FN in the current queue buffer, widened, and save what it changed.
Return what FN returns.  When FN or the save exits early, by an error
such as a full disk or by a quit, the buffer goes back to what is on
disk and the exit continues to the caller.  A buffer left modified
would make every later write refuse it as an unsaved hand edit."
  ;; Where backup files are turned off, a plain save rewrites
  ;; the file in place, and a kill part-way through leaves a short
  ;; queue.  With this flag the save writes a temporary file beside the
  ;; queue and renames it over the old one.
  (setq-local file-precious-flag t)
  (let (saved)
    (unwind-protect
        (prog1 (save-excursion (save-restriction (widen) (funcall fn)))
          (when (buffer-modified-p)
            (let ((save-silently t)) (save-buffer)))
          (setq saved t))
      (unless saved
        (let ((inhibit-quit t)) (ordo-crew--discard-changes))))))

(defmacro ordo-crew--with-queue (root &rest body)
  "Run BODY in the queue buffer for ROOT, then save it.
Creates the file and its header when missing.  Refuses when the buffer
has unsaved edits, so a hand edit is never silently written over."
  (declare (indent 1) (debug t))
  `(let ((file (ordo-crew-queue-file ,root)))
     (make-directory (file-name-directory file) t)
     (with-current-buffer (let ((find-file-hook nil)) (find-file-noselect file t))
       (ordo-crew--sync-with-disk)
       (when (buffer-modified-p)
         (ordo-crew--fail "%s has unsaved edits; save or revert it first" file))
       (unless (derived-mode-p 'org-mode) (org-mode))
       (ordo-crew--quiet-org)
       (ordo-crew--ensure-header ,root)
       (ordo-crew--write (lambda () ,@body)))))

(defun ordo-crew--queue-p (root)
  "Non-nil when ROOT has a queue file.
A read asks first, so looking at a project never creates its queue."
  (file-exists-p (ordo-crew-queue-file root)))

(defun ordo-crew--changed (root id verb)
  "Run `ordo-crew-changed-hook' for ROOT, ID and VERB.
The write is already saved, so a failing hook function is reported and
never turned into an error for the caller."
  (condition-case err
      (run-hook-with-args 'ordo-crew-changed-hook root id verb)
    (error (message "ordo-crew: changed-hook failed: %s" (error-message-string err)))))

(defun ordo-crew--new-id ()
  "Return a fresh item id."
  (format "c-%s-%04x" (format-time-string "%m%d-%H%M%S") (random 65536)))

(defun ordo-crew--now ()
  "Return an inactive Org timestamp for now."
  (format-time-string "[%Y-%m-%d %a %H:%M]"))

(defun ordo-crew--goto (id)
  "Move to the heading of item ID in the current buffer."
  (let ((pos (org-find-property "CREW_ID" id)))
    (unless pos (ordo-crew--fail "No crew item %s" id))
    (goto-char pos)
    (org-back-to-heading t)))

(defun ordo-crew--log (format-string &rest args)
  "Append a timestamped log line built from FORMAT-STRING and ARGS.
Point must be inside the item; the Log child is its last child.
Point does not move, so the item can still be read afterwards."
  (save-excursion
    (org-back-to-heading t)
    (org-end-of-subtree t t)
    (unless (bolp) (insert "\n"))
    (insert (format "- %s %s\n" (ordo-crew--now) (apply #'format format-string args)))))

(defun ordo-crew--clean-line (text)
  "Collapse TEXT onto one trimmed line."
  (string-trim (replace-regexp-in-string "[\n\r\t ]+" " " (or text ""))))

(defun ordo-crew--escape-body (text)
  "Keep TEXT inside an item: indent every line beginning with a star."
  (replace-regexp-in-string "^\\*" " *" (string-trim-right text)))

(defun ordo-crew--put-outcome (status branch)
  "Record STATUS and BRANCH on the item at point when they are non-blank.
STATUS is one sentence on where the work stands and whether it worked;
BRANCH is its git branch.  Blank values leave what was there."
  (unless (ordo-crew--blank-p status)
    (org-entry-put nil "STATUS" (ordo-crew--clean-line status)))
  (unless (ordo-crew--blank-p branch)
    (org-entry-put nil "BRANCH" (ordo-crew--clean-line branch))))

(defun ordo-crew--blank-p (value)
  "Non-nil when VALUE is nil or a blank string."
  (or (null value) (and (stringp value) (string-empty-p (string-trim value)))))

(defun ordo-crew-queue-find-request (root actor request)
  "Return the id of the item ACTOR created in ROOT's queue with REQUEST.
nil when REQUEST is blank or no such item exists.  A call that timed out
on the way back may still have landed; retried with the same request id,
it finds that item instead of making a second one."
  (when (and (not (ordo-crew--blank-p request)) (ordo-crew--queue-p root))
    (plist-get (seq-find (lambda (item)
                           (and (equal (plist-get item :request) request)
                                (equal (plist-get item :from) actor)))
                         (ordo-crew-queue-list root))
               :id)))

;;; The exact base

;; An item records the checkout its work starts from, so a member that
;; would build on the wrong commit is refused at the claim rather than
;; found out at the hand-off.  The plumbing is the work grouping's: git in the
;; project root, `rev-parse' to resolve, `merge-base --is-ancestor' to
;; compare.  An item whose root is not a repository records no base, and
;; every check below then does nothing.

(defvar ordo-crew-queue-workdir-function nil
  "Function of MEMBER and ROOT returning the directory MEMBER works in.
A member of a profiled crew works in its own worktree, so that is the
tree a claim has to find clean and on the item's base.  Nil, or a nil
answer, means ROOT.")

(defun ordo-crew--workdir (root member)
  "The directory MEMBER of ROOT's crew works in; see the variable above.
A relative one is relative to ROOT, whatever buffer is current.  When the
function fails the call is refused: checking ROOT in its place would be
a check of the wrong tree."
  (let ((dir (and ordo-crew-queue-workdir-function member
                  (condition-case err
                      (funcall ordo-crew-queue-workdir-function member root)
                    (error (ordo-crew--fail "Cannot tell which directory %s works in: %s"
                                            member (error-message-string err)))))))
    (file-name-as-directory (expand-file-name (or dir root) root))))

(defun ordo-crew--git (root &rest args)
  "Run git ARGS in ROOT; return its exit status, or nil without git."
  (let ((default-directory root))
    (condition-case nil (apply #'process-file "git" nil nil nil args) (error nil))))

(defun ordo-crew--git-out (root &rest args)
  "Run git ARGS in ROOT; return its trimmed output, or nil on failure."
  (let ((default-directory root))
    (ignore-errors
      (with-temp-buffer
        (when (eql 0 (apply #'process-file "git" nil t nil args))
          (let ((out (string-trim (buffer-string))))
            (unless (string-empty-p out) out)))))))

(defun ordo-crew--head (root)
  "The commit ROOT has checked out, or nil when ROOT is not a repository."
  (ordo-crew--git-out root "rev-parse" "--verify" "HEAD^{commit}"))

(defun ordo-crew-queue-base (root)
  "Return ROOT's exact base as (BRANCH . SHA), or nil outside a repository.
BRANCH is nil on a detached HEAD.  SHA is HEAD's commit: the checkout a
member that claims an item must find."
  (when-let* ((sha (ordo-crew--head root)))
    (let ((branch (ordo-crew--git-out root "rev-parse" "--abbrev-ref" "HEAD")))
      (cons (unless (equal branch "HEAD") branch) sha))))

(defun ordo-crew--base-sha ()
  "The base commit recorded on the item at point, or nil."
  (let ((sha (org-entry-get nil "BASE")))
    (unless (ordo-crew--blank-p sha) sha)))

(defun ordo-crew--base-branch ()
  "The base branch recorded on the item at point, or nil."
  (let ((branch (org-entry-get nil "BASE_BRANCH")))
    (unless (ordo-crew--blank-p branch) branch)))

(defun ordo-crew--put-base (root &optional base branch)
  "Record an exact base on the item at point: commit BASE, on BRANCH.
Without BASE both are read from ROOT, and a root that is not a
repository records neither.  A hand-off child passes its parent's BASE
and BRANCH, so it inherits the base its parent's work must descend from
rather than whatever HEAD happens to be."
  (let* ((own (unless (ordo-crew--blank-p base) base))
         (here (unless own (ordo-crew-queue-base root)))
         (sha (or own (cdr here)))
         (name (if own branch (car here))))
    (when sha
      (org-entry-put nil "BASE" sha)
      (unless (ordo-crew--blank-p name) (org-entry-put nil "BASE_BRANCH" name)))))

(defun ordo-crew--dirty (root)
  "Non-nil when git reports changes in ROOT's working tree."
  (ordo-crew--git-out root "status" "--porcelain"))

(defcustom ordo-crew-clean-claim-roles '("check")
  "Member roles whose claim is not refused for a dirty working tree.
A checker verifies somebody else's uncommitted work, so it finds dirt by
design.  Only the dirty case is exempt: a claim is still refused when
HEAD does not descend from the recorded base, or the base branch is gone.  A
member's role is the part of its name before the `@', so `check@my-app'
has the role `check'.  nil exempts nobody."
  :type '(repeat string)
  :group 'ordo-crew)

(defun ordo-crew--clean-claim-p (actor)
  "Non-nil when ACTOR's role may claim over a dirty tree.
See `ordo-crew-clean-claim-roles'."
  (and (stringp actor)
       (member (car (split-string actor "@")) ordo-crew-clean-claim-roles)))

(defun ordo-crew--base-disagreement (root actor)
  "Why ROOT does not match the base recorded on the item at point, or nil.
nil when the item records no base, and when ROOT's HEAD is the recorded
base or a commit descending from it, on the base branch, with a clean
tree.  Descending is allowed because another item's work landing is the
ordinary flow, not a mismatch; what a claim refuses is a workspace that
diverged from the base, since that would start the work somewhere other
than where the brief says it goes.  A dirty tree is not refused to ACTOR
when its role is in `ordo-crew-clean-claim-roles' -- a checker verifies
somebody else's working tree, and finds dirt there by design."
  (when-let* ((base (ordo-crew--base-sha)))
    (let ((head (ordo-crew--head root))
          (branch (ordo-crew--base-branch)))
      (cond
       ((null head) (format "%s is not a git repository" (abbreviate-file-name root)))
       ((and (ordo-crew--dirty root) (not (ordo-crew--clean-claim-p actor)))
        "the working tree has uncommitted changes")
       ;; A directory outside the crew's repository can never pass, and
       ;; "does not descend" would send the member off to rebase.
       ((not (ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                 (concat base "^{commit}")))
        (format "%s does not have the recorded base %s, so it is not a checkout of \
the crew's repository and no claim made from it can pass"
                (abbreviate-file-name root) (substring base 0 7)))
       ((not (eql 0 (ordo-crew--git root "merge-base" "--is-ancestor"
                                    base head)))
        (format "HEAD %s does not descend from the recorded base %s"
                (substring head 0 7) (substring base 0 7)))
       ((and branch
             (not (ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                            (concat branch "^{commit}"))))
        (format "the recorded branch %s is gone" branch))))))

(defun ordo-crew--reason-sha (reason)
  "The commit REASON names in its sha field, or nil.
A done reports itself in the hand-off's line of fields, so that is where
its own sha is written down."
  (when (and (stringp reason)
             ;; A whole word of seven or more hex digits: \"sha added\" and
             ;; \"sha deadline\" are prose, and were once read as commits.
             (string-match "\\bsha[ \t]+\\([0-9a-fA-F]\\{7,40\\}\\)\\b" reason))
    (match-string 1 reason)))

(defun ordo-crew--done-disagreement (root reason branch)
  "Why a done in ROOT with REASON and BRANCH breaks the base at point, or nil.
The commit the done names -- the sha in REASON, else BRANCH -- must
descend from the recorded base.  A named commit the repository does not
have is refused too: nothing descends from a commit that is not there.
nil when the item records no base, or the done names no commit at all."
  (when-let* ((base (ordo-crew--base-sha)))
    (let ((ref (or (ordo-crew--reason-sha reason)
                   (unless (ordo-crew--blank-p branch) branch))))
      (when ref
        (let ((sha (ordo-crew--git-out root "rev-parse" "--verify" "--quiet"
                                            (concat ref "^{commit}"))))
          (cond
           ((null sha) (format "%s is not a commit in this repository" ref))
           ((not (eql 0 (ordo-crew--git root "merge-base" "--is-ancestor" base sha)))
            (format "%s does not descend from the base %s"
                    ref (substring base 0 7)))))))))

(cl-defun ordo-crew-queue-create (root actor &key title brief owner evidence ref parent
                                              status branch base base-branch request
                                              kind)
  "Create an item in ROOT's queue on behalf of ACTOR and return its id.
TITLE and OWNER are required.  BRIEF, EVIDENCE, REF, PARENT, STATUS,
BRANCH, BASE, BASE-BRANCH and REQUEST are optional strings.  REQUEST is
the caller's id for this call; see `ordo-crew-queue-find-request'.  BASE
is the recorded base commit, read from ROOT when nil; a hand-off passes
its parent's, so the child inherits it.  KIND makes the item a pool
item, and OWNER must then be `pool'; see `ordo-crew--insert-item'."
  (when (ordo-crew--blank-p title) (ordo-crew--fail "An item needs a title"))
  (when (ordo-crew--blank-p owner) (ordo-crew--fail "An item needs an owner"))
  (let ((id (ordo-crew--with-queue root
              (ordo-crew--insert-item root actor title brief owner evidence ref parent
                                      status branch base base-branch request kind))))
    (ordo-crew--changed root id 'create)
    id))

(defun ordo-crew--insert-item (root actor title brief owner evidence ref parent
                                    status branch base base-branch request
                                    &optional kind)
  "Write a new item into the current queue buffer and return its id.
ROOT, ACTOR, TITLE, BRIEF, OWNER, EVIDENCE, REF, PARENT, STATUS,
BRANCH, BASE, BASE-BRANCH, REQUEST and KIND are those of
`ordo-crew-queue-create', which see.  A hand-off calls this inside its
own write, so closing the source and opening the new item are one save.

KIND and the owner `pool' come together.  An item of a kind starts as
`pool''s, because only `ordo-crew-queue-assign' gives a pool item to a
slot, and an item `pool' owns with no kind could never be assigned."
  (cond ((and (ordo-crew--blank-p kind) (equal owner "pool"))
         (ordo-crew--fail "An item for the pool needs a kind"))
        ((and (not (ordo-crew--blank-p kind)) (not (equal owner "pool")))
         (ordo-crew--fail "An item of kind %s needs the owner pool (owner: %s)" kind owner)))
  (unless (ordo-crew--blank-p parent)
    (let ((pos (or (org-find-property "CREW_ID" parent)
                   (ordo-crew--fail "No crew item %s to be the parent" parent))))
      ;; A child that closes can close its parent, so only whoever may
      ;; close or cancel the parent may put an item under it.
      (unless (member actor (list "human" (org-entry-get pos "OWNER")
                                  (org-entry-get pos "FROM")))
        (ordo-crew--fail
         "%s cannot put an item under %s: a parent must be an item you own or created \
\(it is owned by %s, created by %s).  Create the item without `parent', or ask its owner"
         actor parent (org-entry-get pos "OWNER") (org-entry-get pos "FROM")))))
  ;; The suffix is random, so a clash within one second is possible;
  ;; this buffer is the only writer, so checking here makes it unique.
  (let ((id (ordo-crew--new-id)))
    (while (org-find-property "CREW_ID" id)
      (setq id (ordo-crew--new-id)))
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert (format "* PENDING %s :crew:\n" (ordo-crew--clean-line title)))
    (forward-line -1)
    (org-entry-put nil "CREW_ID" id)
    (org-entry-put nil "OWNER" owner)
    (org-entry-put nil "FROM" actor)
    (unless (ordo-crew--blank-p kind)
      (org-entry-put nil "KIND" (ordo-crew--clean-line kind)))
    (ordo-crew--put-base root base base-branch)
    (unless (ordo-crew--blank-p parent) (org-entry-put nil "PARENT" parent))
    (unless (ordo-crew--blank-p request)
      (org-entry-put nil "REQUEST" (ordo-crew--clean-line request)))
    (unless (ordo-crew--blank-p evidence)
      (org-entry-put nil "EVIDENCE" (ordo-crew--clean-line evidence)))
    (unless (ordo-crew--blank-p ref)
      (org-entry-put nil "REF" (ordo-crew--clean-line ref)))
    (ordo-crew--put-outcome status branch)
    (org-end-of-subtree t t)
    (unless (bolp) (insert "\n"))
    (unless (ordo-crew--blank-p brief)
      (insert (ordo-crew--escape-body brief) "\n"))
    (insert "** Log\n")
    (ordo-crew--goto id)
    (ordo-crew--log "created by %s for %s" actor owner)
    id))

(defun ordo-crew--read-item ()
  "Return the item at point as a plist."
  (org-back-to-heading t)
  (let* ((end (save-excursion (org-end-of-subtree t t) (point)))
         (log-heading (save-excursion
                        (when (re-search-forward "^\\*\\* Log[ \t]*$" end t)
                          (line-beginning-position))))
         (body-start (save-excursion (org-end-of-meta-data t) (point)))
         (body-end (or log-heading end))
         (log (when log-heading
                (save-excursion
                  (goto-char log-heading)
                  (forward-line 1)
                  (let (lines)
                    (while (re-search-forward "^- \\(.*\\)$" end t)
                      (push (match-string-no-properties 1) lines))
                    (nreverse lines))))))
    (list :id (org-entry-get nil "CREW_ID")
          :title (org-get-heading t t t t)
          :state (org-get-todo-state)
          :owner (org-entry-get nil "OWNER")
          :from (org-entry-get nil "FROM")
          :kind (org-entry-get nil "KIND")
          :pool-slot (org-entry-get nil "POOL_SLOT")
          :pool-item (org-entry-get nil "POOL_ITEM")
          :dropped-owner (org-entry-get nil "DROPPED_OWNER")
          :parent (org-entry-get nil "PARENT")
          :request (org-entry-get nil "REQUEST")
          :evidence (org-entry-get nil "EVIDENCE")
          :ref (org-entry-get nil "REF")
          :status (org-entry-get nil "STATUS")
          :branch (org-entry-get nil "BRANCH")
          :base (org-entry-get nil "BASE")
          :base-branch (org-entry-get nil "BASE_BRANCH")
          :checkpoint (org-entry-get nil "CHECKPOINT")
          :cost (when-let* ((c (org-entry-get nil "COST"))) (string-to-number c))
          :brief-version (org-entry-get nil "BRIEF_VERSION")
          :model (org-entry-get nil "MODEL")
          :question (org-entry-get nil "QUESTION")
          :decision (org-entry-get nil "DECISION")
          :gate (cl-loop for (name . value) in (org-entry-properties nil 'standard)
                         when (string-prefix-p "GATE_" name) collect (cons name value))
          :brief (string-trim (buffer-substring-no-properties
                               (min body-start body-end) body-end))
          :log log)))

(defvar ordo-crew--item-cache (make-hash-table :test 'equal)
  "Each queue file's items as last read: file -> (key -> item).
A key is the TODO keywords the file declares and the item's text.")

(defun ordo-crew--buffer-items (file)
  "Return the items in the current buffer, which holds queue FILE.
An item whose text has not changed since FILE was last read is taken
from `ordo-crew--item-cache'.  Reading one costs about 20 property
searches, and the watch tick lists the queue several times: on 460 items
that kept Emacs from reading the keyboard for 7 seconds each minute."
  (let ((old (gethash file ordo-crew--item-cache))
        (new (make-hash-table :test 'equal))
        acc)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^\\* " nil t)
        (let* ((start (line-beginning-position))
               (end (if (re-search-forward "^\\* " nil t) (line-beginning-position) (point-max)))
               (key (cons org-todo-keywords-1 (buffer-substring-no-properties start end)))
               (item (or (and old (gethash key old))
                         (progn (goto-char start) (ordo-crew--read-item)))))
          (puthash key item new)
          (when (plist-get item :id) (push (copy-sequence item) acc))
          (goto-char end))))
    (puthash file new ordo-crew--item-cache)
    (nreverse acc)))

(defun ordo-crew-queue-get (root id)
  "Return item ID from ROOT's queue as a plist."
  (unless (ordo-crew--queue-p root) (ordo-crew--fail "No crew item %s" id))
  (ordo-crew--with-queue root
    (ordo-crew--goto id)
    (ordo-crew--read-item)))

(defun ordo-crew-queue-list (root &optional owner)
  "Return ROOT's items in file order, only OWNER's when OWNER is non-nil."
  (let ((items (and (ordo-crew--queue-p root)
                    (ordo-crew--with-queue root
                      (ordo-crew--buffer-items (ordo-crew-queue-file root))))))
    (if owner
        (seq-filter (lambda (item) (equal (plist-get item :owner) owner)) items)
      items)))

(defun ordo-crew-pool-item-p (item)
  "Non-nil when ITEM, a plist, is a pool item: it has a kind.
It stays one after a slot owns it."
  (not (ordo-crew--blank-p (plist-get item :kind))))

(defun ordo-crew-waiting-pool-item-p (item)
  "Non-nil when ITEM, a plist, is a pool item that waits for a slot.
It is PENDING and its owner is `pool'."
  (and (ordo-crew-pool-item-p item)
       (equal (plist-get item :state) "PENDING")
       (equal (plist-get item :owner) "pool")))

(defmacro ordo-crew--mutate (root id verb &rest body)
  "Run BODY at item ID in ROOT's queue, then run the hook with VERB."
  (declare (indent 3) (debug t))
  `(prog1 (ordo-crew--with-queue ,root
            (ordo-crew--goto ,id)
            ,@body)
     (ordo-crew--changed ,root ,id ,verb)))

(defun ordo-crew--require-owner (actor)
  "Fail unless ACTOR owns the item at point."
  (let ((owner (org-entry-get nil "OWNER")))
    (unless (equal owner actor)
      (ordo-crew--fail "%s does not own %s (owner: %s)"
                              actor (org-entry-get nil "CREW_ID") owner))))

(defun ordo-crew--require-state (&rest states)
  "Fail unless the item at point is in one of STATES."
  (let ((state (org-get-todo-state)))
    (unless (member state states)
      (ordo-crew--fail "%s is %s; this needs %s"
                              (org-entry-get nil "CREW_ID") state
                              (string-join states " or ")))))

(defun ordo-crew--set-state (state)
  "Set the item at point to STATE without the user's TODO side effects."
  (org-back-to-heading t)
  (let ((org-loop-over-headlines-in-active-region nil)
        (mark-active nil)
        (org-inhibit-logging t)
        (org-todo-log-states nil)
        (org-log-done nil)
        (org-after-todo-state-change-hook nil)
        (org-trigger-hook nil)
        (org-blocker-hook nil))
    (org-todo state)))

(defconst ordo-crew--claim-question-options
  "(1) the workspace will be put back on the item's base, then re-claim; (2) cancel this item"
  "The options a refused-claim question ends with, answerable by number.
They are inline in the question because `ordo-crew-queue-park' has no
field for them, and the human's decision prompt reads them out of it.")

(defun ordo-crew--claim-question (id why)
  "Return the question to park ID on the human with, refused for WHY.
It stands alone: the human reads it in the decision prompt, without the
refusal it came from."
  (format "%s cannot be claimed: %s.  Do you want: %s?"
          id why ordo-crew--claim-question-options))

(defun ordo-crew--claim-refusal (why id base)
  "Return the message a refused claim gives, naming WHY, ID and BASE.
A member reads this as a tool result with nothing beside it, so it says
what to do about the refusal: stop, do not work in the tree, and park
the item on the human.  Working in a tree a claim refused leaves the
item PENDING with its work finished, and the queue offers it again."
  (format "Claim refused: %s.  Item %s is still PENDING, not ACTIVE; put the workspace back on its base %s and claim again.

Stop here.  Do not work in this tree, and do not claim again until its base is right: work done where a claim was refused leaves %s PENDING with its work finished, and the queue offers it again.  Park it on the human with crew_park, and wait for the answer; it returns the item to PENDING, and you claim it again then, or cancel it with crew_done if that is the answer.  The question: \"%s\"  Put this refusal in `evidence', and the item whose work is in the tree when you know which one it is."
          why id base id (ordo-crew--claim-question id why)))

(defun ordo-crew-queue-claim (root actor id)
  "ACTOR claims item ID in ROOT's queue: PENDING to ACTIVE.
Refused when ROOT disagrees with the item's recorded base, so the work
starts exactly where its brief says it does.  The item is left PENDING,
so it can be claimed once the workspace is back on that base.  A claim
by a role in `ordo-crew-clean-claim-roles' is exempt from the dirty
case alone; see `ordo-crew--base-disagreement'.

The refusal is all a member has to go on, so it does not stop at naming
the disagreement: it tells the member to stop, not to work in the tree,
and to park the item on the human; see `ordo-crew--claim-refusal'.  Every
disagreement reads the same way -- a dirty tree, a HEAD that does not
descend from the base, a branch that is gone -- because what this
changes is the refusal, never when a claim is refused."
  (ordo-crew--mutate root id 'claim
    (ordo-crew--require-owner actor)
    (ordo-crew--require-state "PENDING")
    (when-let* ((why (ordo-crew--base-disagreement (ordo-crew--workdir root actor) actor)))
      (ordo-crew--fail
       "%s"
       (ordo-crew--claim-refusal
        why id (concat (substring (ordo-crew--base-sha) 0 7)
                       (if (ordo-crew--base-branch)
                           (format " on %s" (ordo-crew--base-branch)) "")))))
    (ordo-crew--set-state "ACTIVE")
    (ordo-crew--log "claimed by %s" actor)))

(defun ordo-crew-queue-assign (root id slot)
  "Give waiting pool item ID in ROOT's queue to SLOT, a pool slot's name.
The item stays PENDING and keeps its kind; SLOT claims it as any owner
does.  Anything other than a waiting pool item is refused (see
`ordo-crew-waiting-pool-item-p'), and so is a SLOT that does not have a
slot's name (see `ordo-crew-slot-name-p'), such as a named member.
This is the only code that gives a pool item to a slot.  The check and
the write happen in one write of the queue, so two callers cannot both
get the item."
  (unless (ordo-crew-slot-name-p slot)
    (ordo-crew--fail "%S cannot be given a pool item: it is not a slot" slot))
  (ordo-crew--mutate root id 'assign
    (let ((item (ordo-crew--read-item)))
      (unless (ordo-crew-waiting-pool-item-p item)
        (ordo-crew--fail
         "%s cannot be assigned: only a PENDING item of a kind that pool owns can \
\(it is %s, kind %s, owned by %s)"
         id (plist-get item :state) (or (plist-get item :kind) "none")
         (plist-get item :owner))))
    (org-entry-put nil "OWNER" slot)
    (ordo-crew--log "assigned to %s" slot)))

(defun ordo-crew-queue-note (root actor id text)
  "Append TEXT to item ID's log in ROOT's queue on behalf of ACTOR.
Only the owner or the human may add notes.  A lead session, the actor
`ordo-crew-lead-actor', may also add one to a pool item, which is how
the human steers a job through the lead's chat."
  (when (ordo-crew--blank-p text) (ordo-crew--fail "A note needs text"))
  (let ((ordo-crew--said (cons actor (ordo-crew--clean-line text))))
    (ordo-crew--mutate root id 'note
      (unless (or (equal actor "human")
                  (and (equal actor ordo-crew-lead-actor)
                       (ordo-crew-pool-item-p (ordo-crew--read-item))))
        (ordo-crew--require-owner actor))
      (ordo-crew--log "note by %s: %s" actor (cdr ordo-crew--said)))))

(defun ordo-crew-queue-set-status (root actor id status)
  "ACTOR rewrites the one-sentence STATUS of item ID in ROOT's queue.
Only the owner or the human may; the change is logged with the old text."
  (when (ordo-crew--blank-p status) (ordo-crew--fail "A status needs text"))
  (ordo-crew--mutate root id 'status
    (unless (equal actor "human") (ordo-crew--require-owner actor))
    (ordo-crew--log "status by %s: %s" actor (ordo-crew--clean-line status))
    (ordo-crew--put-outcome status nil)))

(defun ordo-crew-queue-stage (root actor id stage evidence &optional status)
  "ACTOR records that item ID in ROOT's queue has reached STAGE.
EVIDENCE says how it is known; STATUS is as for
`ordo-crew--put-outcome'.  Only the owner or the human may: a
member records what it did, the human records what they saw.  Works in
any state, since stages such as \"deployed\" come after an item closes."
  (when (ordo-crew--blank-p stage) (ordo-crew--fail "A stage needs a name"))
  (when (ordo-crew--blank-p evidence) (ordo-crew--fail "A stage needs evidence"))
  (ordo-crew--mutate root id 'stage
    (unless (equal actor "human") (ordo-crew--require-owner actor))
    (ordo-crew--log "stage %s by %s: %s" (ordo-crew--clean-line stage) actor
                           (ordo-crew--clean-line evidence))
    (ordo-crew--put-outcome status nil)))

(defun ordo-crew-queue-set-branch (root actor id branch)
  "ACTOR records BRANCH as the git branch of item ID in ROOT's queue.
Only the owner or the human may."
  (when (ordo-crew--blank-p branch) (ordo-crew--fail "A branch needs a name"))
  (ordo-crew--mutate root id 'branch
    (unless (equal actor "human") (ordo-crew--require-owner actor))
    (ordo-crew--log "branch by %s: %s" actor (ordo-crew--clean-line branch))
    (ordo-crew--put-outcome nil branch)))

(defun ordo-crew-queue-checkpoint (root actor id text &optional branch)
  "ACTOR records TEXT as the checkpoint of item ID in ROOT's queue.
One line: the phase reached and what is next.  It replaces the previous
checkpoint and is logged, so a member restarted with a fresh context
\(or after a usage limit) resumes from it.  BRANCH, when non-blank, is
recorded as the item's git branch, which is where a pool slot's
directory is put when the item resumes.  Owner only."
  (when (ordo-crew--blank-p text) (ordo-crew--fail "A checkpoint needs text"))
  (ordo-crew--mutate root id 'checkpoint
    (ordo-crew--require-owner actor)
    (org-entry-put nil "CHECKPOINT" (ordo-crew--clean-line text))
    (ordo-crew--put-outcome nil branch)
    (ordo-crew--log "checkpoint by %s: %s" actor (ordo-crew--clean-line text))))

(defun ordo-crew-queue-record-usage (root id cost &optional context)
  "Add COST, in the agent's currency, to item ID's `:COST:' in ROOT's queue.
CONTEXT, when a number, is the session's context size in tokens at the
time, and is logged.  Written by the crew itself, not on any member's
behalf, so it works on a closed item and needs no owner."
  (ordo-crew--mutate root id 'usage
    (let ((total (+ cost (string-to-number (or (org-entry-get nil "COST") "0")))))
      (org-entry-put nil "COST" (format "%.2f" total)))
    (ordo-crew--log "usage: %.2f%s" cost
                           (if (numberp context) (format ", context %dk" (round context 1000)) ""))))

(defun ordo-crew-queue-record-run (root id brief model)
  "Record on item ID in ROOT's queue what did the work: BRIEF and MODEL.
BRIEF is a short fingerprint of the brief text the member started with,
MODEL the agent's model id; either may be nil.  Written by the crew
itself, like `ordo-crew-queue-record-usage', so outcomes can be
compared per brief version and model."
  (ordo-crew--mutate root id 'run
    (unless (ordo-crew--blank-p brief)
      (org-entry-put nil "BRIEF_VERSION" (ordo-crew--clean-line brief)))
    (unless (ordo-crew--blank-p model)
      (org-entry-put nil "MODEL" (ordo-crew--clean-line model)))))

(defun ordo-crew--record (root id verb prefix props line)
  "Set the properties PROPS on item ID in ROOT's queue, as the crew itself.
The hook runs with VERB.  PROPS is an alist of (NAME . VALUE); a nil
VALUE deletes the property.
LINE, when non-nil, is logged as \"PREFIX: LINE\", and is in
`ordo-crew--said' while the hook runs.  Any state and no owner check.
Returns nil."
  (let ((ordo-crew--said (and line (cons nil (ordo-crew--clean-line line)))))
    (ordo-crew--mutate root id verb
      (pcase-dolist (`(,name . ,value) props)
        (if value
            (org-entry-put nil name (ordo-crew--clean-line value))
          (org-entry-delete nil name)))
      (when line (ordo-crew--log "%s: %s" prefix (cdr ordo-crew--said)))))
  nil)

(defun ordo-crew-queue-record-gate (root id props &optional line)
  "Set the `GATE_' properties PROPS on item ID in ROOT's queue.
PROPS is an alist of (NAME . VALUE); a nil VALUE deletes the property.
LINE, when non-nil, is logged as \"gate: LINE\".  Written by the crew
itself, like `ordo-crew-queue-record-run', so any state and no owner check.
Returns nil."
  (ordo-crew--record root id 'gate "gate" props line))

(defun ordo-crew-queue-record-pool (root id props &optional line)
  "Set the properties PROPS on item ID in ROOT's queue for the pool.
PROPS is an alist of (NAME . VALUE); a nil VALUE deletes the property.
LINE, when non-nil, is logged as \"pool: LINE\".  A pool slot is never
told anything by name, so LINE is how ordo tells its worker something: a
session reads the item's log when it starts, and the session that works
the item is also given LINE; see `ordo-crew--slot-tell'.  Written by the
crew itself, like `ordo-crew-queue-record-gate', so any state and no
owner check.  Returns nil."
  (ordo-crew--record root id 'pool "pool" props line))

(defun ordo-crew-queue-park-dropped (root id question)
  "Park open item ID in ROOT's queue on the human with QUESTION, for the pool.
The item's owner is no longer a member of the crew, or its kind is no
longer one of the crew's, so nobody can park it as its owner.  Written
by the crew itself, like
`ordo-crew-queue-record-pool', so no owner check.  The owner's name is
kept in the DROPPED_OWNER property, which marks QUESTION as the one
`ordo-crew-queue-to-pool' answers.  A closed item is refused."
  (ordo-crew--mutate root id 'park
    (ordo-crew--require-state "PENDING" "ACTIVE" "PARKED")
    (org-entry-put nil "QUESTION" (ordo-crew--clean-line question))
    (org-entry-put nil "DROPPED_OWNER" (or (org-entry-get nil "OWNER") ""))
    (ordo-crew--set-state "PARKED")
    (ordo-crew--log "parked on human by pool: %s" (ordo-crew--clean-line question))))

(defun ordo-crew-queue-to-pool (root id kind)
  "Make open item ID in ROOT's queue a waiting pool item of KIND.
Its owner becomes `pool', its state PENDING and its KIND property KIND.
Its ref, branch, base, brief and log stay.  This is how an item whose
owner left the crew goes on once the human has chosen its kind; see
`ordo-crew-queue-park-dropped'.  It is also how a pool item whose kind
the crew dropped goes on: such an item is owned by `pool' or a slot.
Written by the crew itself, so no owner check.  A closed item is
refused."
  (when (ordo-crew--blank-p kind) (ordo-crew--fail "A pool item needs a kind"))
  (ordo-crew--mutate root id 'pool
    (ordo-crew--require-state "PENDING" "ACTIVE" "PARKED")
    (let ((owner (org-entry-get nil "OWNER"))
          (old (org-entry-get nil "KIND")))
      (org-entry-put nil "OWNER" "pool")
      (org-entry-put nil "KIND" (ordo-crew--clean-line kind))
      (org-entry-delete nil "DROPPED_OWNER")
      (ordo-crew--set-state "PENDING")
      (if (or (equal owner "pool") (ordo-crew-slot-name-p owner))
          (ordo-crew--log "pool: %s is no longer a kind of this crew, so this is now a pool \
item of kind %s" old (ordo-crew--clean-line kind))
        (ordo-crew--log "pool: %s is no longer a member, so this is now a pool item of kind %s"
                        owner (ordo-crew--clean-line kind)))))
  nil)

(defun ordo-crew-queue-record-permission (root id member tool outcome)
  "Log on item ID in ROOT's queue that MEMBER was asked about TOOL: OUTCOME.
OUTCOME is the option picked, such as \"allow\", or \"cancelled\".
Written by the crew itself, like `ordo-crew-queue-record-usage',
so each item keeps an audit of what its owner was allowed to do."
  (ordo-crew--mutate root id 'permission
    (ordo-crew--log "permission for %s: %s -> %s" member
                           (ordo-crew--clean-line (or tool "a tool call"))
                           (ordo-crew--clean-line (or outcome "unknown")))))

(defun ordo-crew-queue-park (root actor id question &optional evidence status)
  "ACTOR parks item ID in ROOT's queue on the human with QUESTION.
EVIDENCE, when non-blank, replaces the item's evidence.  STATUS is as for
`ordo-crew--put-outcome'.  Parking an item that is already parked
replaces its question: once the situation changes the old question is a
wrong question, and a note under it is not what the decision prompt shows.

A `PENDING' item may be parked too, which is how a member asks about a
claim that was refused: the refusal leaves the item `PENDING`, so it can
be neither worked nor claimed until the base is right, and the question
is the move the refusal asks for."
  (when (ordo-crew--blank-p question) (ordo-crew--fail "Parking needs a question"))
  (ordo-crew--mutate root id 'park
    (ordo-crew--require-owner actor)
    (ordo-crew--require-state "PENDING" "ACTIVE" "PARKED")
    (let ((reparked (equal (org-get-todo-state) "PARKED")))
      (org-entry-put nil "QUESTION" (ordo-crew--clean-line question))
      (ordo-crew--put-outcome status nil)
      (unless (ordo-crew--blank-p evidence)
        (org-entry-put nil "EVIDENCE" (ordo-crew--clean-line evidence)))
      (ordo-crew--set-state "PARKED")
      (ordo-crew--log "%s by %s: %s" (if reparked "re-parked on human" "parked on human")
                             actor (ordo-crew--clean-line question)))))

(defun ordo-crew-queue-decide (root id decision)
  "Record the human's DECISION on parked item ID in ROOT's queue.
Returns the item's owner, who should be told.  The item returns to
ACTIVE, or to PENDING when it was never claimed: an item parked over a
refused claim still has to pass the claim, so the answer cannot be a way
round the base check."
  (when (ordo-crew--blank-p decision) (ordo-crew--fail "A decision needs text"))
  (ordo-crew--mutate root id 'decide
    (ordo-crew--require-state "PARKED")
    (org-entry-put nil "DECISION" (ordo-crew--clean-line decision))
    (ordo-crew--set-state
     ;; The claim's own log line, whole: a note that quotes one is not a claim.
     (if (seq-some (lambda (line)
                     (string-match-p "\\`\\[[^]]+\\] claimed by .+\\'" line))
                   (plist-get (ordo-crew--read-item) :log))
         "ACTIVE"
       "PENDING"))
    (ordo-crew--log "decided by human: %s" (ordo-crew--clean-line decision))
    (org-entry-get nil "OWNER")))

(defconst ordo-crew--open-states '("PENDING" "ACTIVE" "PARKED")
  "The states of an item that is not closed.")

(defun ordo-crew--queue-links ()
  "Return this queue's parent links, as (PARENT CHILD STATE OWNER).
Read from the current queue buffer, which is where every walk over the
queue's shape starts."
  (let (links)
    (org-map-entries
     (lambda ()
       (when-let* ((parent (org-entry-get nil "PARENT")))
         (push (list parent (org-entry-get nil "CREW_ID") (org-get-todo-state)
                     (org-entry-get nil "OWNER"))
               links)))
     "LEVEL=1")
    links))

(defun ordo-crew--link-to (links id)
  "Return the link in LINKS whose child is ID, or nil."
  (seq-find (lambda (link) (equal (nth 1 link) id)) links))

(defun ordo-crew--state-of (id)
  "Return the TODO state of item ID in the current queue buffer, or nil.
nil when the queue has no such item: a parent that was archived, or
never existed.  A link carries the state of its child, so an item with
no parent of its own -- the top of a chain -- has to be read rather than
looked up."
  (when-let* ((pos (org-find-property "CREW_ID" id)))
    (save-excursion
      (goto-char pos)
      (org-get-todo-state))))

(defun ordo-crew--open-descendants (id)
  "The open items below ID by `:PARENT:', deepest first, as (ID . OWNER).
Read from the current queue buffer."
  (let ((links (ordo-crew--queue-links))
        (frontier (list id)) (seen (list id)) (found nil))
    (while frontier
      (let ((next nil))
        (dolist (link links)
          (when (and (member (nth 0 link) frontier) (not (member (nth 1 link) seen)))
            (push (nth 1 link) seen)
            (push (nth 1 link) next)
            (when (member (nth 2 link) ordo-crew--open-states)
              (push (cons (nth 1 link) (nth 3 link)) found))))
        (setq frontier next)))
    ;; `found' was pushed shallowest first, so it already reads deepest first.
    found))

(defun ordo-crew--close-finished-ancestors (id actor)
  "Close the ancestors of ID whose work is finished, and return their ids.
ID has just closed, so a PENDING ancestor with no open item left anywhere
below it has nothing left to do: it closes as HANDED, with one log line,
and the walk goes on above it, because a closed ancestor does not hold
its own parent open.

An ancestor with open work below it is left alone -- at any depth, since
a hand-off's new item hangs under the item it closed -- and so is a
parked one, whose question is still the human's to answer, and an ACTIVE
one, which its owner claimed and is working.  Nothing above any of them
can be finished while they are open, so the walk stops there, as it does
at a parent the queue no longer holds.  A cycle in the parent links,
which nothing should be able to make, is bounded rather than followed
for ever.  ACTOR is the member that closed ID."
  (let ((current id) (closed nil) (guard 0) (walking t))
    (while (and walking (< (setq guard (1+ guard)) 100))
      ;; Read afresh: closing an ancestor changes what the next step of
      ;; the walk sees, and a link carries its child's state.
      (let* ((links (ordo-crew--queue-links))
             (link (ordo-crew--link-to links current)))
        (if (null link)
            (setq walking nil)
          (setq current (nth 0 link))
          (let ((state (ordo-crew--state-of current)))
            (cond
             ;; Archived, or never there: nothing above it to find.
             ((null state) (setq walking nil))
             ;; Already closed: leave it alone, and go on above it.
             ((not (member state ordo-crew--open-states)) nil)
             ;; Claimed, waiting on the human, or still holding open work: stop.
             ((or (not (equal state "PENDING"))
                  (ordo-crew--open-descendants current))
              (setq walking nil))
             (t
              (ordo-crew--goto current)
              (ordo-crew--set-state "HANDED")
              (ordo-crew--log "closed with its descendants by %s" actor)
              (push current closed)))))))
    (nreverse closed)))

(defun ordo-crew-queue-done (root actor id reason &optional canceled status branch)
  "ACTOR closes item ID in ROOT's queue for REASON.
The item becomes CANCELED when CANCELED is non-nil, DONE otherwise.
STATUS and BRANCH are as for `ordo-crew--put-outcome'.

A done is refused when the commit it names -- the sha in REASON, else
BRANCH -- does not descend from the item's recorded base: that is what
turns the hand-off's sha from a claim into a promise, and nothing is
closed when it fails.

Closing as DONE is the owner's alone.  Cancelling is also allowed to the
item's creator (its FROM) and the human, so a lead can withdraw work it
slated, and it reaches a PARKED item too.  A cancel cascades: every open
item below ID by `:PARENT:' is cancelled first, deepest first, each
logged.  Returns those as (ID . OWNER), so their owners can be told.

An ancestor whose last open child ID was closes with it, as HANDED; see
`ordo-crew--close-finished-ancestors'."
  (let (cascaded ancestors)
    (ordo-crew--mutate root id 'done
      (if (and canceled
               (or (equal actor "human") (equal actor (org-entry-get nil "FROM"))))
          (ordo-crew--require-state "PENDING" "ACTIVE" "PARKED")
        (ordo-crew--require-owner actor)
        (ordo-crew--require-state "PENDING" "ACTIVE"))
      (unless canceled
        (when-let* ((why (ordo-crew--done-disagreement (ordo-crew--workdir root actor)
                                                       reason branch)))
          (ordo-crew--fail
           "Done refused: %s.  Item %s was not closed and is still %s; put \
the work back on the base and hand off again"
           why id (org-get-todo-state))))
      (when canceled
        (setq cascaded (ordo-crew--open-descendants id))
        (dolist (child cascaded)
          (ordo-crew--goto (car child))
          (ordo-crew--set-state "CANCELED")
          (ordo-crew--log "canceled with parent %s by %s" id actor))
        (ordo-crew--goto id))
      (ordo-crew--set-state (if canceled "CANCELED" "DONE"))
      (ordo-crew--put-outcome status branch)
      (ordo-crew--log "%s by %s: %s" (if canceled "canceled" "done") actor
                             (if (ordo-crew--blank-p reason) "-"
                               (ordo-crew--clean-line reason)))
      (setq ancestors (ordo-crew--close-finished-ancestors id actor)))
    (dolist (child cascaded) (ordo-crew--changed root (car child) 'done))
    (dolist (ancestor ancestors) (ordo-crew--changed root ancestor 'done))
    cascaded))

(defun ordo-crew-queue-handoff (root actor id to summary &optional brief status branch
                                            request kind)
  "ACTOR hands item ID in ROOT's queue to TO with SUMMARY and BRIEF.
KIND is the new item's kind when TO is `pool', which makes it a waiting
pool item; see `ordo-crew--insert-item'.
Closes ID as HANDED and returns the id of the new item TO owns, which
inherits the ref, the branch, the base and the status.  The base is
inherited rather than read afresh, so the checker is held to the commit
the owner was held to.  STATUS and BRANCH are as
for `ordo-crew--put-outcome'.  REQUEST is stored on the new item;
see `ordo-crew-queue-find-request'.

Both happen in one write, so a failure leaves the source ACTIVE, never
HANDED with nothing after it.  No ancestor closes here: the new item is
open work below every one of them."
  (when (ordo-crew--blank-p to) (ordo-crew--fail "A hand-off needs a recipient"))
  (when (equal to actor) (ordo-crew--fail "%s cannot hand off to itself" actor))
  (when (ordo-crew--blank-p summary) (ordo-crew--fail "A hand-off needs a summary"))
  (let ((new (ordo-crew--mutate root id 'handoff
               (ordo-crew--require-owner actor)
               (ordo-crew--require-state "ACTIVE")
               (ordo-crew--set-state "HANDED")
               (ordo-crew--put-outcome status branch)
               (ordo-crew--log "handed to %s: %s" to (ordo-crew--clean-line summary))
               (let ((source (ordo-crew--read-item)))
                 (ordo-crew--insert-item
                  root actor (plist-get source :title)
                  (concat "Handed off by " actor ": " summary
                          (if (ordo-crew--blank-p brief) "" (concat "\n\n" brief)))
                  to (plist-get source :evidence) (plist-get source :ref) id
                  (plist-get source :status) (plist-get source :branch)
                  (plist-get source :base) (plist-get source :base-branch) request
                  kind)))))
    (ordo-crew--changed root new 'create)
    new))

(defun ordo-crew--file-root (file)
  "Return the project root recorded in queue FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 4096)
    (goto-char (point-min))
    (when (re-search-forward "^#\\+CREW_ROOT: \\(.+\\)$" nil t)
      (match-string-no-properties 1))))

(defun ordo-crew--queue-file-root (file)
  "Return FILE's project root when FILE is that project's queue, else nil.
Lock files, sync-conflict copies and anything else in the directory
fail this test, so they are never counted as queues."
  (condition-case nil
      (when (and (file-regular-p file)
                 (not (string-prefix-p ".#" (file-name-nondirectory file))))
        (when-let* ((root (ordo-crew--file-root file))
                    ((equal (expand-file-name file) (ordo-crew-queue-file root))))
          root))
    (error nil)))

(defun ordo-crew--file-items (file)
  "Return the items in queue FILE, read from disk without visiting it."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((org-inhibit-startup t) (org-mode-hook nil)) (org-mode))
    (ordo-crew--quiet-org)
    (ordo-crew--buffer-items file)))

(defvar ordo-crew--conflicts-warned nil
  "The sync-conflict copies this Emacs has already warned about.")

(defun ordo-crew--warn-conflict (file)
  "Warn, once per Emacs session, when FILE is a sync-conflict copy.
Syncthing writes one when two machines changed the same queue.  The
copy is never read as a queue, so the writes in it are lost until
someone merges them by hand."
  (when (and (string-match-p "\\.sync-conflict-" (file-name-nondirectory file))
             (not (member file ordo-crew--conflicts-warned)))
    (push file ordo-crew--conflicts-warned)
    (display-warning
     'ordo-crew
     (format "%s is a sync-conflict copy of a queue and is ignored; merge it by hand, then delete it"
             (abbreviate-file-name file))
     :warning)))

(defun ordo-crew--file-parked-p (file)
  "Non-nil when queue FILE has a heading in the PARKED state.
Searches the text on disk, which costs far less than the Org parse in
`ordo-crew--file-items'.  The pattern accepts every heading Org reads
as PARKED, so a file that fails it has no parked item."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((case-fold-search nil))
      (re-search-forward "^\\*+[ \t]+PARKED\\(?:[ \t]\\|$\\)" nil t))))

(defun ordo-crew-parked ()
  "Return every PARKED item in every project as (ROOT . ITEM) pairs.
Reads the files on disk, so an unsaved hand edit in any queue buffer
never breaks it.  Only a file with a PARKED heading is parsed: the
mode line calls this on every queue change."
  (when (file-directory-p ordo-crew-directory)
    (apply #'append
           (mapcar
            (lambda (file)
              (ordo-crew--warn-conflict file)
              (when-let* ((root (ordo-crew--queue-file-root file))
                          ((ordo-crew--file-parked-p file)))
                (mapcar (lambda (item) (cons root item))
                        (seq-filter (lambda (item) (equal (plist-get item :state) "PARKED"))
                                    (ordo-crew--file-items file)))))
            (directory-files ordo-crew-directory t "\\.org\\'")))))

;;; Archive

(defcustom ordo-crew-archive-days 7
  "Days a closed item stays in the queue before it is archived.
See `ordo-crew-queue-archive'.  nil never archives."
  :type '(choice (const :tag "Never" nil) number)
  :group 'ordo-crew)

(defun ordo-crew-archive-file (root)
  "Return the archive file beside ROOT's queue file."
  (concat (file-name-sans-extension (ordo-crew-queue-file root)) "-archive.org"))

(defun ordo-crew-archive-list (root)
  "Return the items archived from ROOT's queue, oldest first.
nil when nothing has been archived."
  (let ((file (ordo-crew-archive-file root)))
    (and (file-readable-p file) (ordo-crew--file-items file))))

(defun ordo-crew--line-time (line)
  "The time stamped at the start of log LINE, or nil."
  (when (string-match "\\`\\[\\([^]]+\\)\\]" line)
    (ignore-errors (org-time-string-to-time (match-string 1 line)))))

(defun ordo-crew--item-last-time (item)
  "The time of ITEM's latest log line, or nil."
  (when-let* ((line (car (last (plist-get item :log)))))
    (ordo-crew--line-time line)))

(defun ordo-crew--archivable (items days)
  "The ids among ITEMS to archive.
An item qualifies when it closed more than DAYS ago and no open item
shares its ref.  An item marked ready for the gate (`GATE_READY') stays
until it has landed (`GATE_LANDED')."
  (let* ((cutoff (time-subtract nil (* days 86400)))
         (open-keys (delq nil (mapcar (lambda (i)
                                        (and (member (plist-get i :state) ordo-crew--open-states)
                                             (or (plist-get i :ref) (plist-get i :id))))
                                      items))))
    (delq nil
          (mapcar (lambda (i)
                    (let ((time (ordo-crew--item-last-time i)))
                      (and (member (plist-get i :state) '("DONE" "HANDED" "CANCELED"))
                           time (time-less-p time cutoff)
                           (not (member (or (plist-get i :ref) (plist-get i :id)) open-keys))
                           (let ((gate (plist-get i :gate)))
                             (or (not (assoc "GATE_READY" gate))
                                 (assoc "GATE_LANDED" gate)))
                           (plist-get i :id))))
                  items))))

(defun ordo-crew-queue-archive (root &optional days)
  "Move ROOT's items closed more than DAYS ago into its archive file.
DAYS defaults to `ordo-crew-archive-days'.  An item whose ref still
has open work stays, so a hand-off chain in progress keeps its history.
The archive is written before the queue is cut: a failure between the two
leaves an item in both files, never in neither.  Returns how many moved."
  (let ((days (or days ordo-crew-archive-days)))
    (if (not days)
        0
      (let* ((ids (ordo-crew--archivable (ordo-crew-queue-list root) days))
             (texts (when ids
                      (ordo-crew--with-queue root
                        (mapcar (lambda (id)
                                  (ordo-crew--goto id)
                                  (buffer-substring-no-properties
                                   (point) (save-excursion (org-end-of-subtree t t) (point))))
                                ids)))))
        (when ids
          (let ((file (ordo-crew-archive-file root)))
            (with-current-buffer (let ((find-file-hook nil)) (find-file-noselect file t))
              (ordo-crew--sync-with-disk)
              (when (buffer-modified-p)
                (ordo-crew--fail "%s has unsaved edits; save or revert it first" file))
              (unless (derived-mode-p 'org-mode) (org-mode))
              (ordo-crew--quiet-org)
              (ordo-crew--write
               (lambda ()
                 (when (= (buffer-size) 0)
                   (insert (format "#+TITLE: crew archive: %s\n#+CREW_ROOT: %s\n%s\n\n"
                                   (ordo-crew-project-name root)
                                   (file-name-as-directory (expand-file-name root))
                                   ordo-crew--todo-line)))
                 (goto-char (point-max))
                 (unless (bolp) (insert "\n"))
                 (dolist (text texts)
                   (insert text)
                   (unless (bolp) (insert "\n")))))))
          (ordo-crew--with-queue root
            (dolist (id ids)
              (ordo-crew--goto id)
              (delete-region (point) (save-excursion (org-end-of-subtree t t) (point)))))
          (ordo-crew--changed root nil 'archive))
        (length ids)))))

(provide 'ordo-crew-queue)
;;; ordo-crew-queue.el ends here
