;;; ordo-crew.el --- A crew of ordo sessions sharing a work queue -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson

;; Author: Scott Whitson <scott@scottwhitson.com>
;; Keywords: tools, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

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

;; A small crew of ordo sessions -- a lead, a builder, a checker -- sharing
;; a work queue.  Every item has one owner, hand-offs are recorded, and
;; anything that needs a human decision is parked, with its evidence, for
;; `ordo-crew-decide'.  See crew/docs/design.md.
;;
;; A member is an ordinary `ordo-session' titled MEMBER@PROJECT.  The crew
;; learns what its members do only through `ordo-session-events-functions'
;; and the sessions' public slots, and keeps its own state per session in
;; `ordo-crew--members'.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'seq)
(require 'subr-x)
(require 'server)
(require 'ordo-session)
(require 'ordo-acp)
(require 'ordo-chat)
(require 'ordo-crew-queue)
(require 'ordo-crew-rpc)

(defconst ordo-crew--package-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Where this package is installed.")

(defcustom ordo-crew-roles
  (mapcar (lambda (role)
            (list role
                  :brief (expand-file-name (format "crew/briefs/%s.md" role) ordo-crew--package-dir)
                  :backend "claude"))
          '("lead" "owner" "check"))
  "Crew roles.
Each element is (ROLE . PLIST).  PLIST has :brief, a file name or the
brief text itself; :backend, the name in `ordo-session-backends' of the
agent a member runs (default `ordo-session-default-backend'); and
optionally :model, the model id its session asks the agent for; and
optionally :claude-settings, a plist of Claude Code settings merged into
a member's .claude/settings.local.json when it starts in a directory
other than the crew root (see `ordo-crew--write-claude-settings')."
  :type '(alist :key-type string :value-type plist)
  :group 'ordo-crew)

(defcustom ordo-crew-protocol
  (expand-file-name "crew/briefs/protocol.md" ordo-crew--package-dir)
  "How every member hands off, checkpoints and reaches the others.
A file name or the text itself, sent after each member's brief, so the
briefs need not repeat it; nil sends none.  Seven briefs once carried
their own copies, and the copies drifted apart."
  :type '(choice (const :tag "None" nil) file string)
  :group 'ordo-crew)

(defcustom ordo-crew-profiles nil
  "Named crews whose members work in their own directories.
Each element is (NAME . PLIST).  PLIST has :root, the crew's project
root (it names the queue and the @PROJECT of every member), and
:members, a list of member plists: :role, and optionally :name
\(default: the role), :directory (default: the root) and :brief (a file
name or the brief text, overriding the role's), :claude-settings, :backend
and :model (each overriding the role's).  :fresh-per-item t, on
the profile or a member (the member's wins), gives that member a new
session after each item it closes; see `ordo-crew--maybe-refresh'.  Such
a member sleeps when it has no PENDING or ACTIVE item and no message
waiting: its session ends until a nudge wakes it; see
`ordo-crew--maybe-sleep'.  :fresh-at-context N, on the profile or a
member (the member's wins), asks a member whose context passes N tokens
while it owns an ACTIVE item to checkpoint, then gives it a new session;
see `ordo-crew--context-check'.  :max-awake N, on the profile, lets at
most N of the crew's members run: another wake waits until one sleeps or
ends.  The lead and a member the human wakes start at once and count
towards N; see `ordo-crew-wake'.

:check, an argv list, gates the crew's work: a checked item is merged
into trunk after one approval, see `ordo-crew-gate'.  The other gate
keys are optional: :check-ignore, a list of path prefixes whose changes
need no check; :after-check, an argv started with each verdict the gate
reaches about items, see `ordo-crew-gate--report'; :after-merge, an argv
run after a landing; :remote, the remote the gate pushes to (default
\"origin\").  One profile per root
sets :check; a second profile for the root may omit it and shares the
gate, but two different :check values are refused.

:pool, a plist, gives the crew a pool of interchangeable worker slots.
Its :size is the number of slots, and its :directory is a format string
that takes the slot number and names one worktree per slot, such as
\"~/wt/app-%d/\".  Each of those directories must be a git worktree of
its own, and none may be the crew's root.  Its optional :claude-settings
is as for a member.
The slots are members named w-1 to w-N, so no entry in :members may have
a name of that form.  A pool item names one of the crew's
kinds, which are `ordo-crew-shipped-kinds' and the profile's :kinds, a list of
\(NAME . PLIST) with :brief, :backend and :model.  A :kinds entry with
a shipped kind's name overrides the keys it sets and keeps the others,
and an entry with a new name adds a kind; see `ordo-crew-kinds'.  A kind
may not have the name of a role in `ordo-crew-roles' or the name lead.

:lead-brief, a file name, is the project's own rules for a lead session.
`ordo-crew-lead' sends the file's text after the lead protocol, and
refuses to start when it cannot read the file.  The key belongs to the
root, as :pool does: the first profile for the root that sets it wins."
  :type '(alist :key-type string :value-type plist)
  :group 'ordo-crew)

(defconst ordo-crew-shipped-kinds
  (mapcar (lambda (kind)
            (list (car kind)
                  :brief (expand-file-name (format "crew/briefs/kinds/%s.md" (car kind))
                                           ordo-crew--package-dir)
                  :backend "claude"
                  :model (cdr kind)))
          '(("build" . "opus") ("review" . "sonnet") ("fix" . "opus") ("rules" . "sonnet")))
  "The job kinds every pool takes, as (NAME . PLIST).
PLIST has :brief, :backend and :model, as a role in `ordo-crew-roles'
does.  Builds and fixes run on Opus and reviews on Sonnet because the
Pearl crew ran its owners and checkers that way.  A profile changes or
adds kinds with :kinds; see `ordo-crew-profiles'.")

(defun ordo-crew--profiles-for-root (root)
  "Return every profile (NAME . PLIST) whose root is ROOT."
  (let ((root (ordo-crew--normal-root root)))
    (seq-filter (lambda (profile)
                  (when-let* ((r (plist-get (cdr profile) :root)))
                    (equal (ordo-crew--normal-root r) root)))
                ordo-crew-profiles)))

(defun ordo-crew--pool (root)
  "Return the :pool plist of the first profile for ROOT that has one, or nil."
  (seq-some (lambda (profile) (plist-get (cdr profile) :pool))
            (ordo-crew--profiles-for-root root)))

(defun ordo-crew--lead-brief (root)
  "Return the expanded :lead-brief file name of ROOT's crew, or nil.
It is the :lead-brief of the first profile for ROOT that sets one.  A
relative name is read from ROOT, so the check at the start and the later
read name the same file whatever buffer is current."
  (when-let* ((file (seq-some (lambda (profile) (plist-get (cdr profile) :lead-brief))
                              (ordo-crew--profiles-for-root root))))
    (expand-file-name file root)))

(defun ordo-crew--merge-kinds (kinds)
  "Return `ordo-crew-shipped-kinds' with the profile entries KINDS applied.
An entry with a shipped name overrides the keys it sets; any other entry
is added after the shipped kinds."
  (let ((merged (mapcar #'copy-sequence ordo-crew-shipped-kinds)))
    (dolist (kind kinds)
      (if-let* ((cell (assoc (car kind) merged)))
          (cl-loop for (key value) on (cdr kind) by #'cddr
                   do (setcdr cell (plist-put (cdr cell) key value)))
        (setq merged (append merged (list (copy-sequence kind))))))
    merged))

(defun ordo-crew-kinds (root)
  "Return the job kinds ROOT's pool takes, as (NAME . PLIST), or nil.
Nil means no profile for ROOT has a :pool.  The kinds are
`ordo-crew-shipped-kinds' with the :kinds of every profile for ROOT
applied in order; see `ordo-crew--merge-kinds'."
  (when (ordo-crew--pool root)
    (ordo-crew--merge-kinds
     (mapcan (lambda (profile) (copy-sequence (plist-get (cdr profile) :kinds)))
             (ordo-crew--profiles-for-root root)))))

(defun ordo-crew-kind-names (root)
  "Return the names of the kinds ROOT's pool takes, or nil without a pool."
  (mapcar #'car (ordo-crew-kinds root)))

(defun ordo-crew-kind (root name)
  "Return the plist of kind NAME in ROOT's crew.
An undeclared kind fails with the declared ones in the message."
  (or (cdr (assoc name (ordo-crew-kinds root)))
      (ordo-crew--fail "%s is not a kind of this crew (kinds: %s)"
                       (if (ordo-crew--blank-p name) "(none)" name)
                       (string-join (ordo-crew-kind-names root) ", "))))

(defun ordo-crew--slot-specs (root)
  "Return a member spec for each slot of ROOT's pool, or nil without a pool.
Slot N is named w-N and works in the pool's :directory formatted with N.
A spec has :name, :slot (the number), :directory and :claude-settings.
It has no :role, :backend, :model or :brief: those come from the kind of
the item a slot works."
  (when-let* ((pool (ordo-crew--pool root))
              (size (plist-get pool :size))
              (directory (plist-get pool :directory))
              ;; A malformed pool has no slots, so listing the members
              ;; never signals; `ordo-crew--pool-refusal' reports it.
              ((integerp size))
              ((stringp directory)))
    (cl-loop for n from 1 to size
             collect (list :name (format "w-%d" n)
                           :slot n
                           :directory (format directory n)
                           :claude-settings (plist-get pool :claude-settings)))))

(defun ordo-crew--pool-refusal (root)
  "Return why ROOT's pool cannot be used, or nil.
Nil also when no profile for ROOT has a :pool.  The pool, its slots and
its kinds belong to the root, so the member names and the kind briefs of
every profile for ROOT are checked, whichever profile is being started.
A kind may not have the name of a member role or of the lead actor: a
slot's session is started with its kind as its role, and would take that
role's settings.  Each slot directory must be a git worktree of its own
and not the crew's root, because ordo checks branches out there.
Checked before anything starts; see `ordo-crew-start-profile'."
  (when-let* ((profiles (ordo-crew--profiles-for-root root))
              (owner (seq-find (lambda (profile) (plist-get (cdr profile) :pool)) profiles)))
    (let* ((name (car owner))
           (pool (plist-get (cdr owner) :pool))
           (size (plist-get pool :size))
           (directory (plist-get pool :directory)))
      (cond
       ((not (and (integerp size) (> size 0)))
        (format "Crew profile %s: :pool needs a :size of 1 or more" name))
       ((not (stringp directory))
        (format "Crew profile %s: :pool needs a :directory format string" name))
       ((not (string-match-p "%d" directory))
        (format "Crew profile %s: the :pool :directory %s must take the slot number \
\(%%d), so that every slot has its own worktree" name directory))
       ((seq-some
         (lambda (profile)
           (seq-some (lambda (spec)
                       (and (ordo-crew-slot-name-p (ordo-crew--spec-name spec))
                            (format "Crew profile %s: its root has a pool, so its member %s \
cannot have a slot's name (w-1, w-2, ...); give it another :name"
                                    (car profile) (ordo-crew--spec-name spec))))
                     (plist-get (cdr profile) :members)))
         profiles))
       ((let ((roles (cons ordo-crew-lead-actor (mapcar #'car ordo-crew-roles))))
          (when-let* ((kind (seq-find (lambda (kind) (member kind roles))
                                      (ordo-crew-kind-names root))))
            (format "Crew kind %s has the name of a member role (%s); give the kind \
another name" kind (string-join roles ", ")))))
       ((cl-loop for n from 1 to size
                 for dir = (format directory n)
                 unless (file-directory-p dir)
                 return (format "Crew slot w-%d: no directory %s" n dir)))
       ((cl-loop for (kind . spec) in (ordo-crew-kinds root)
                 for brief = (plist-get spec :brief)
                 unless (and (stringp brief) (not (ordo-crew--unreadable brief)))
                 return (format "Crew kind %s has no readable brief%s"
                                kind
                                (if (stringp brief) (format " file at %s" brief) ""))))
       ((cl-loop for n from 1 to size
                 for dir = (format directory n)
                 for top = (ordo-crew--git-out dir "rev-parse" "--show-toplevel")
                 unless (and top (file-equal-p top dir))
                 return (format "Crew slot w-%d: its directory %s is not a git worktree of \
its own%s" n dir (if top (format ": it is inside the repository at %s" top) ""))
                 when (file-equal-p dir root)
                 return (format "Crew slot w-%d: its directory %s is the crew's root; give \
each slot a worktree of its own" n dir)))))))

(defun ordo-crew--gated-p (root)
  "Non-nil when any profile for ROOT has a non-nil :check."
  (seq-some (lambda (profile) (plist-get (cdr profile) :check))
            (ordo-crew--profiles-for-root root)))

(declare-function ordo-session-backend-for "ordo-sessions")
(declare-function ordo-crew-gate-config "ordo-crew-gate")
(declare-function ordo-crew-gate-tick "ordo-crew-gate")
(declare-function ordo-crew-gate--on-change "ordo-crew-gate")

(defun ordo-crew--gate-on-change (root id verb)
  "Hand VERB on ID in ROOT's queue to its gate, loading it first.
A gated root's checked items are marked ready, and its bundles decided,
whether or not a crew member runs; see `ordo-crew-gate--on-change'."
  (when (and (memq verb '(done decide)) (ordo-crew--gated-p root))
    (require 'ordo-crew-gate)
    (ordo-crew-gate--on-change root id verb)))

(add-hook 'ordo-crew-changed-hook #'ordo-crew--gate-on-change)

(defconst ordo-crew--gated-check-brief
  (expand-file-name "crew/briefs/check-gated.md" ordo-crew--package-dir)
  "The extra rule a checker gets in a crew with a gate.")

(defun ordo-crew--spec-name (spec)
  "Return the member name of profile member SPEC, without @PROJECT."
  (or (plist-get spec :name) (plist-get spec :role)))

(defcustom ordo-crew-ack-turns 2
  "Turns a member may end without touching an item it was told about.
Past that, while it is idle and has no other item ACTIVE, it counts as
stuck.  Delivering a nudge does not prove the member acted on it; a
crew_* call naming the item does.  Nil never checks."
  :type '(choice (const :tag "Never" nil) natnum)
  :group 'ordo-crew)

(defcustom ordo-crew-log-permissions t
  "When non-nil, each permission a member answers is logged on its item.
The line names the tool and the answer, so an item's log shows what its
owner was allowed to do.  The member's ACTIVE item most recently touched
gets it; a member with none logs nothing."
  :type 'boolean
  :group 'ordo-crew)

(defvar ordo-crew-session-changed-hook nil
  "Hook run when a crew session's status may have changed.
Each function is called with the member's project root.  Runs when a
member's session changes status or ends, and when it is first heard from.")

;;; Member sessions

(defvar ordo-crew--members (make-hash-table :test #'equal)
  "Session id to the crew's state for that member's session, a plist.
:member   the member name, MEMBER@PROJECT.
:root     the crew's project root.
:spec     how it was started, so it can be started again the same way:
          a plist of :role, :name, :directory, :brief, :socket, :fresh,
          :fresh-at-context, :claude-settings, :backend and :model.
:pending  nudges held until the session is idle, then sent as one prompt.
:urgent   non-nil when a held nudge asked to be steered into the turn.
:refresh  non-nil once it closed an item and is due a fresh session.
:context-asked  non-nil once it was asked to checkpoint because its
          context passed its :fresh-at-context.
:heard    non-nil once its crew MCP program has been heard from.  A
          member whose tools never load looks just like one with
          nothing to do; see `ordo-crew--member-stuck'.
:turns    how many turns it has finished.
:expected alist of (ID . TURNS): items it was told about and has not
          named since.  TURNS is how many turns have ended since the
          nudge was submitted, nil until it is: a nudge held behind a
          busy turn has not been seen yet.
:cost-baseline  the session's cost when it last closed an item.
:last-activity  when an entry of the session was last added or changed.
An `ended' event removes the session's entry.  A `failed' session's
entry stays, so the nudges it held go to the member's next session.")

(defun ordo-crew--get (session key)
  "Return KEY of the crew's state for SESSION."
  (plist-get (gethash (ordo-session-id session) ordo-crew--members) key))

(defun ordo-crew-session-member (session)
  "Return the crew member name (MEMBER@PROJECT) of SESSION, or nil.
Nil for a session that is not a crew member's."
  (ordo-crew--get session :member))

(defvar ordo-crew--leads (make-hash-table :test #'equal)
  "Session id to crew root for each lead session; see `ordo-crew-lead'.
A lead session is the human's own chat.  It has no entry in
`ordo-crew--members', so the crew never counts, nudges, wakes, refreshes
or ends it.  The one message the crew sends it is CREW IDLE; see
`ordo-crew--note-idle'.  An `ended' event removes the session's entry.")

(defvar ordo-crew--pool-busy (make-hash-table :test #'equal)
  "Crew root to t while its pool had work at the last look.
`ordo-crew--note-idle' tells the leads once when that work is finished.")

(defvar ordo-crew--lead-news (make-hash-table :test #'equal)
  "Crew root to the lines the next CREW IDLE message carries, newest first.
The gate adds one for each bundle that lands; see `ordo-crew--lead-news'.")

(defun ordo-crew--lead-news (root line)
  "Keep LINE for the next CREW IDLE message to ROOT's leads."
  (let ((root (ordo-crew--normal-root root)))
    (puthash root (cons line (gethash root ordo-crew--lead-news)) ordo-crew--lead-news)))

(defun ordo-crew--tell-leads (root text)
  "Send TEXT to each lead session of ROOT that has had its first message.
A busy lead gets it when its turn ends.  Never signals."
  (maphash
   (lambda (id lead-root)
     (condition-case err
         (when-let* (((equal (ordo-crew--normal-root lead-root) root))
                     (session (ordo-session-get id))
                     ((not (memq (ordo-session-status session) '(done failed))))
                     ;; Before its first message a lead is still starting, and
                     ;; a prompt now would take the place of the protocol.
                     ((ordo-session-last-entry session 'user)))
           (ordo-session-send session text))
       (error (message "ordo-crew: lead not told: %s" (error-message-string err)))))
   ordo-crew--leads))

(defun ordo-crew--note-idle (root)
  "Tell ROOT's leads once when the pool has finished the work it had.
The pool has work while a pool item is PENDING or ACTIVE, or the gate
runs a bundle.  A bundle parked on the human is not work the crew can
do.  The message begins CREW IDLE, lists what landed since the last one
and counts the questions that wait on the human.  A lead is the human's
chat and is told nothing else, so without this message finished work
waited until the human happened to ask."
  (let* ((items (ordo-crew-queue-list root))
         (busy (seq-some
                (lambda (item)
                  (if (ordo-crew-pool-item-p item)
                      (member (plist-get item :state) '("PENDING" "ACTIVE"))
                    (and (equal (plist-get item :from) "gate")
                         (member (plist-get item :state) '("PENDING" "ACTIVE")))))
                items)))
    (cond
     (busy (puthash root t ordo-crew--pool-busy))
     ((gethash root ordo-crew--pool-busy)
      (remhash root ordo-crew--pool-busy)
      (let ((news (reverse (gethash root ordo-crew--lead-news)))
            (parked (seq-count (lambda (item)
                                 (and (equal (plist-get item :state) "PARKED")
                                      (equal (plist-get item :owner) "human")))
                               items)))
        (remhash root ordo-crew--lead-news)
        (ordo-crew--tell-leads
         root
         (concat "CREW IDLE. No pool item is waiting or being worked."
                 (when news
                   (concat "\nLanded since the last CREW IDLE:\n"
                           (mapconcat (lambda (line) (concat "- " line)) news "\n")))
                 (format "\nQuestions parked on the human: %d." parked)
                 "\nFollow CREW IDLE in your protocol.")))))))

(defun ordo-crew-lead-session-p (session)
  "Return the crew root SESSION is a lead for, or nil."
  (gethash (ordo-session-id session) ordo-crew--leads))

(defun ordo-crew-session-identity (session)
  "Return (MEMBER . ROOT) for SESSION's crew member, or nil.
They are what `ordo crew-mcp' gets as CREW_AGENT and CREW_PROJECT; a
native member's crew tools act as them (see ordo-native-tools.el).  A
lead session's MEMBER is `ordo-crew-lead-actor'."
  (if-let* ((member (ordo-crew--get session :member)))
      (cons member (ordo-crew--get session :root))
    (when-let* ((root (ordo-crew-lead-session-p session)))
      (cons ordo-crew-lead-actor root))))

(defun ordo-crew--put (session key value)
  "Set KEY of the crew's state for SESSION to VALUE."
  (let ((id (ordo-session-id session)))
    (puthash id (plist-put (gethash id ordo-crew--members) key value) ordo-crew--members)))

(defun ordo-crew--live-p (session)
  "Non-nil while SESSION has not ended or failed."
  (not (memq (ordo-session-status session) '(done failed))))

(defun ordo-crew--busy-p (session)
  "Non-nil while SESSION runs a turn, waiting at a permission prompt included."
  (memq (ordo-session-status session) '(working needs-you)))

(defun ordo-crew--member-sessions (&optional root)
  "Every running member session, of ROOT's crew when ROOT is non-nil.
The most recently started comes first."
  (let ((root (and root (ordo-crew--normal-root root)))
        sessions)
    (maphash (lambda (id state)
               (let ((session (ordo-session-get id)))
                 (when (and session (ordo-crew--live-p session)
                            (or (null root) (equal (plist-get state :root) root)))
                   (push session sessions))))
             ordo-crew--members)
    sessions))

(defun ordo-crew-member-session (member &optional root)
  "Return the running session of crew MEMBER, of the project at ROOT if given.
Nil when MEMBER has none.  Two projects in folders with the same name
have members with the same name; ROOT tells them apart."
  (seq-find (lambda (session) (equal (ordo-crew--get session :member) member))
            (ordo-crew--member-sessions root)))

(defun ordo-crew--take-dead-pending (member root)
  "Forget MEMBER of ROOT's sessions that failed, and return what they held."
  (let ((root (ordo-crew--normal-root root)) dead held)
    (maphash (lambda (id state)
               (let ((session (ordo-session-get id)))
                 (when (and (equal (plist-get state :member) member)
                            (equal (plist-get state :root) root)
                            (not (and session (ordo-crew--live-p session))))
                   (push id dead)
                   (setq held (append held (plist-get state :pending))))))
             ordo-crew--members)
    (dolist (id dead) (remhash id ordo-crew--members))
    held))

(defvar ordo-crew--sleepers nil
  "Members asleep, as a list of (ROOT MEMBER . SPEC).
SPEC is the :spec the member is started from again when it wakes; see
`ordo-crew--maybe-sleep'.  In memory only: `ordo-crew-start-profile'
rebuilds it after a restart of Emacs.")

(defvar ordo-crew--wake-queue nil
  "Wakes waiting for room under a profile's :max-awake, oldest first.
Each is (ROOT MEMBER TIME . TEXTS): TIME is when it began to wait, and
TEXTS the nudges it gets once it starts.")

(defvar ordo-crew--failed-starts nil
  "Alist of ((ROOT . MEMBER) . N).
N counts the sessions of a fresh member that failed before finishing a
turn, in a row.  From 2 on, only the human restarts it (see
`ordo-crew-wake'): each start costs a brief's worth of tokens, and a
member whose agent cannot start would otherwise restart every minute.")

(defvar ordo-crew--wake-expected nil
  "Alist of ((ROOT . MEMBER) . IDS): items a sleeping member is told about.
They become its session's :expected when it wakes; see `ordo-crew--expect'.")

(defvar ordo-crew--pools nil
  "The roots whose pool takes work, as normal directory names.
`ordo-crew-start-profile' adds a root that has a :pool and
`ordo-crew-stop' removes it.  `ordo-crew--assign' starts a slot session
only for a root listed here, so a stopped crew stays stopped.  In
memory only, as `ordo-crew--sleepers' is.")

(defun ordo-crew--asleep (member root)
  "Return MEMBER of ROOT's entry in `ordo-crew--sleepers', or nil."
  (let ((root (ordo-crew--normal-root root)))
    (seq-find (lambda (e) (and (equal (car e) root) (equal (cadr e) member)))
              ordo-crew--sleepers)))

(defun ordo-crew-member-name (role root)
  "Return the member name for ROLE in the project at ROOT."
  (format "%s@%s" role (ordo-crew-project-name root)))

(defun ordo-crew--normal-root (root)
  "Return ROOT as an absolute directory name."
  (file-name-as-directory (expand-file-name root)))

(defun ordo-crew-members (root)
  "Return every name that may own items in ROOT's crew.
A profiled crew's members come from every profile with that root -- a
small profile is often a subset of a full one -- and any other crew's
from `ordo-crew-roles'.  The slots of a pool come after the named
members; see `ordo-crew--slot-specs'."
  (cons "human"
        (if-let* ((profiles (ordo-crew--profiles-for-root root)))
            (delete-dups
             (mapcar (lambda (spec) (ordo-crew-member-name (ordo-crew--spec-name spec) root))
                     (append
                      (mapcan (lambda (profile) (copy-sequence (plist-get (cdr profile) :members)))
                              profiles)
                      (ordo-crew--slot-specs root))))
          (mapcar (lambda (role) (ordo-crew-member-name (car role) root))
                  ordo-crew-roles))))

(defun ordo-crew--member-directory (member root)
  "The directory MEMBER of ROOT's crew works in, or nil when it is ROOT.
Its running session's, else the `:directory' a profile gives it, so an
item can be checked against a member that has not started yet."
  (if-let* ((session (ordo-crew-member-session member root)))
      (plist-get (ordo-crew--get session :spec) :directory)
    (seq-some (lambda (profile)
                (seq-some (lambda (spec)
                            (and (equal (ordo-crew-member-name (ordo-crew--spec-name spec) root)
                                        member)
                                 (plist-get spec :directory)))
                          (append (plist-get (cdr profile) :members)
                                  (ordo-crew--slot-specs root))))
              (ordo-crew--profiles-for-root root))))

(declare-function tabulated-list-print "tabulated-list")

(defun ordo-crew--refresh-views (mode root-var root refresh)
  "Call REFRESH and reprint in every MODE buffer whose ROOT-VAR is ROOT."
  (let ((root (ordo-crew--normal-root root)))
    (dolist (buffer (buffer-list))
      (when (and (eq (buffer-local-value 'major-mode buffer) mode)
                 (equal (buffer-local-value root-var buffer) root))
        (with-current-buffer buffer
          (funcall refresh)
          (tabulated-list-print t))))))

(defun ordo-crew-member-status (member root)
  "Return MEMBER's status in ROOT's crew.
One of `working', `needs-you' (at a permission prompt), `limited'
\(waiting inside a usage limit whose reset is still to come), `idle',
`stuck' (see `ordo-crew--member-stuck'), `asleep' (see
`ordo-crew--maybe-sleep') or `not-running'.  A session still starting
is `idle': nudges wait for it either way."
  (let ((session (ordo-crew-member-session member root)))
    (cond ((not session) (if (ordo-crew--asleep member root) 'asleep 'not-running))
          ((ordo-crew--limit-waiting session) 'limited)
          ((ordo-crew--member-stuck session) 'stuck)
          (t (pcase (ordo-session-status session)
               ('working 'working)
               ('needs-you 'needs-you)
               (_ 'idle))))))

(defun ordo-crew--provider-p (backend &optional role)
  "Non-nil when BACKEND, else ROLE's :backend, else the default, is a provider.
Such a member runs natively: it needs neither the crew MCP server nor
the Emacs server that server reaches."
  (assoc (or backend (plist-get (ordo-crew--role role) :backend) ordo-session-default-backend)
         ordo-session-providers))

(defun ordo-crew--server-socket ()
  "Return the Emacs server socket, starting the server when needed."
  (when server-use-tcp
    (user-error "Crew sessions need a local-socket Emacs server; `server-use-tcp' is set"))
  (unless (server-running-p) (server-start))
  (expand-file-name server-name server-socket-dir))

(defun ordo-crew--mcp-server (member root socket)
  "Return the crew MCP server entry for MEMBER of ROOT, reaching SOCKET.
It runs this checkout's `bin/ordo', so the tool server always matches
the Lisp that answers it."
  (list :name "crew"
        :command (expand-file-name "bin/ordo" ordo-crew--package-dir)
        :args '("crew-mcp")
        :env `(("CREW_AGENT" . ,member)
               ("CREW_PROJECT" . ,(ordo-crew--normal-root root))
               ("CREW_EMACS_SOCKET" . ,(or socket "")))))

(defun ordo-crew--role (role)
  "Return ROLE's plist from `ordo-crew-roles', or nil."
  (cdr (assoc role ordo-crew-roles)))

(defun ordo-crew--text (text)
  "Return TEXT, or the contents of the file it names when it is one.
TEXT that is an absolute file name and cannot be read is returned as it
is: this function does not refuse it, because a caller that is not
starting a member has nothing better to do with it.  A start does
refuse it; see `ordo-crew--start-refusal'."
  (let ((file (and (file-name-absolute-p text) (expand-file-name text))))
    (if (and file (file-readable-p file))
        (with-temp-buffer (insert-file-contents file) (string-trim (buffer-string)))
      text)))

(defun ordo-crew--brief (role &optional override)
  "Return the brief text for ROLE, or OVERRIDE when non-nil.
Either may be an absolute file name or the text itself; no brief at
all is the empty string."
  (ordo-crew--text (or override (plist-get (ordo-crew--role role) :brief) "")))

(defun ordo-crew--role-brief (role root &optional override)
  "The brief ROLE gets in ROOT's crew, OVERRIDE as for `ordo-crew--brief'.
A checker in a crew with a gate also gets `ordo-crew--gated-check-brief'."
  (concat (ordo-crew--brief role override)
          (if (and (equal role "check") (ordo-crew--gated-p root))
              (concat "\n\n" (ordo-crew--text ordo-crew--gated-check-brief))
            "")))

(defconst ordo-crew--gated-review-brief
  (expand-file-name "crew/briefs/kinds/review-gated.md" ordo-crew--package-dir)
  "The extra rule a pool reviewer gets in a crew with a gate.")

(defconst ordo-crew--pool-protocol
  (expand-file-name "crew/briefs/pool-protocol.md" ordo-crew--package-dir)
  "The protocol a pool slot's session gets in place of `ordo-crew-protocol'.
It tells a worker to hand work to `pool' with a kind, where the other
tells a member to reach role@project.")

(defconst ordo-crew--lead-protocol
  (expand-file-name "crew/briefs/lead-protocol.md" ordo-crew--package-dir)
  "The first message of a lead session; see `ordo-crew-lead'.")

(defun ordo-crew--lead-intro (root)
  "Return the first prompt of a lead session for ROOT's crew.
One line names the project and the kinds its pool takes, and the text of
`ordo-crew--lead-protocol' follows.  The text of the crew's :lead-brief
file comes last when a profile sets one; see `ordo-crew--lead-brief'."
  (concat (format "You are a lead for the crew of project %s.  Your crew_* tools act as \
`%s`.  Its pool takes these kinds of job: %s.\n\n"
                  (ordo-crew-project-name root) ordo-crew-lead-actor
                  (string-join (ordo-crew-kind-names root) ", "))
          (ordo-crew--text ordo-crew--lead-protocol)
          (when-let* ((brief (ordo-crew--lead-brief root)))
            (concat "\n\n" (ordo-crew--text brief)))))

(defun ordo-crew-kind-brief (root name)
  "Return the brief text a worker of kind NAME gets in ROOT's crew.
It is the text of the kind's :brief, a file name or the text itself.  A
`review' worker in a crew with a gate also gets
`ordo-crew--gated-review-brief', as a named checker gets
`ordo-crew--gated-check-brief'; see `ordo-crew--role-brief'.  An
undeclared kind fails as in `ordo-crew-kind'."
  (concat (ordo-crew--text (or (plist-get (ordo-crew-kind root name) :brief) ""))
          (if (and (equal name "review") (ordo-crew--gated-p root))
              (concat "\n\n" (ordo-crew--text ordo-crew--gated-review-brief))
            "")))

(defun ordo-crew--unreadable (text)
  "Return TEXT when it is a file name that cannot be read, else nil.
Plain text is not an absolute file name, so a brief written out in the
config is left alone."
  (when (and (stringp text)
             (file-name-absolute-p text)
             (not (file-readable-p (expand-file-name text))))
    text))

(defun ordo-crew--start-refusal (member role brief &optional slot)
  "Return why MEMBER with ROLE cannot start on BRIEF, or nil when it can.
SLOT non-nil means MEMBER is a pool slot, whose protocol is
`ordo-crew--pool-protocol' in place of `ordo-crew-protocol'.
A brief or protocol written as an absolute file name that cannot be
read would reach the member as the path itself, because
`ordo-crew--text' hands back what it could not read: the member would
have a file name where its instructions should be, and would either
stop and guess or work with none.  So the start is refused, and nothing
is started.  A brief that is plain text is not a path, and starts as it
always did."
  (cl-loop for (what . text) in (list (cons "brief" brief)
                                      (cons "protocol" (if slot ordo-crew--pool-protocol
                                                         ordo-crew-protocol)))
           for path = (ordo-crew--unreadable text)
           when path
           return (format "Crew not started: %s (%s) has no readable %s file at %s"
                          member role what path)))

(defun ordo-crew--intro (role member root &optional brief)
  "Return the first prompt for MEMBER, who has ROLE in ROOT's crew.
BRIEF overrides ROLE's brief."
  (let ((owned (seq-filter (lambda (item) (member (plist-get item :state) ordo-crew--open-states))
                           (ordo-crew-queue-list root member))))
    (concat (format "You are %s, the %s in this project's crew.  Your crew identity is %s; the crew_* tools act as you.\n\n"
                    member role member)
            (ordo-crew--role-brief role root brief)
            (if ordo-crew-protocol
                (concat "\n\n" (ordo-crew--text ordo-crew-protocol))
              "")
            (if owned
                (format "\n\nYou already own: %s.  Start with crew_mine."
                        (mapconcat (lambda (item)
                                     (let ((cp (plist-get item :checkpoint)))
                                       (if cp (format "%s (checkpoint: %s)" (plist-get item :id) cp)
                                         (plist-get item :id))))
                                   owned "; "))
              ""))))

(defun ordo-crew--introduce (session)
  "Send SESSION's member its intro, now that its agent has started.
Not when the session is created: the intro lists the items the member
owns, and an item created while the agent starts must be on it.  It
goes ahead of any prompt queued while the agent started, unlike the
crew's other nudges: the member needs its brief before anything else."
  (let ((spec (ordo-crew--get session :spec)))
    (cond
     ((not (plist-get spec :item))
      (ordo-session-send session (ordo-crew--intro (plist-get spec :role)
                                                 (ordo-crew--get session :member)
                                                 (ordo-crew--get session :root)
                                                 (plist-get spec :brief))))
     ;; A slot's item can close while its agent starts.  The session
     ;; then has nothing to work, so it ends unprompted.
     ((ordo-crew--maybe-end-slot session))
     (t (ordo-session-send session (ordo-crew--slot-intro
                                    (ordo-crew--get session :member)
                                    (ordo-crew--get session :root)
                                    spec))))))

;;; Delivering nudges

(defun ordo-crew--steer (session texts)
  "Steer TEXTS, SESSION's held nudges and the new one, into its running turn.
`ordo-session-steer' uses the agent's own steer when it has one.  When
it does not, it cancels the turn and sends the text first, so it still
arrives before the agent acts again."
  (ordo-crew--put session :pending nil)
  (ordo-crew--put session :urgent nil)
  (ordo-session-steer session (ordo-crew--combine texts)))

(defun ordo-crew--deliver (session text &optional urgent)
  "Send TEXT to SESSION without disturbing it.
Held while the session is starting or busy.  URGENT non-nil steers TEXT,
with whatever SESSION holds, into the turn already running (see
`ordo-crew--steer').  Used for \"stop work on this\": on 2026-10-07 a
rule change reached two members only after they had built what it
forbade.  A member at a permission prompt holds TEXT instead, because
steering it there would deny the permission; it is steered in once the
prompt is answered (see `ordo-crew--steer-held')."
  (if (and urgent (eq (ordo-session-status session) 'working))
      (ordo-crew--steer session (append (ordo-crew--get session :pending) (list text)))
    (ordo-crew--send session text urgent)))

(defun ordo-crew--send (session text &optional urgent)
  "Send TEXT to SESSION if it is idle, else hold it until its turn ends.
URGENT marks TEXT held at a permission prompt as one to steer in.  Held
nudges go as one prompt (see `ordo-crew--flush').  Without that, each
nudge would wait in the session's queue; the queue now goes out as one
prompt at turn end, but a queue the person held stays until resumed or
removed, and nudges queued behind it would wait too."
  (if (eq (ordo-session-status session) 'idle)
      (ordo-session-send session text)
    (ordo-crew--put session :pending (append (ordo-crew--get session :pending) (list text)))
    ;; Only a permission prompt holds an urgent TEXT back.  One that came
    ;; while the agent started is an ordinary nudge after the intro: the
    ;; intro's own send must not steer it into a turn not yet prompted.
    (when (and urgent (eq (ordo-session-status session) 'needs-you))
      (ordo-crew--put session :urgent t))))

(defun ordo-crew--combine (texts)
  "Return TEXTS, a list of nudges, as one prompt."
  (if (cdr texts)
      (format "%d crew messages arrived while you worked:\n\n%s"
              (length texts) (mapconcat #'identity texts "\n\n---\n\n"))
    (car texts)))

(defun ordo-crew--flush (session)
  "Deliver the nudges SESSION was holding, as one prompt.
Not while SESSION's own queue holds a prompt: the session sends all its
queued prompts together when the turn ends, and the crew's nudges must
not go ahead of them.  A queue the person held stays until resumed or
removed, so crew nudges wait behind it too.  The next turn end flushes
them.  An urgent batch, held at a permission
prompt, is the exception: it goes now, ahead of the queue, so it arrives
before the agent acts again."
  (when-let* ((texts (ordo-crew--get session :pending))
              ((or (ordo-crew--get session :urgent)
                   (null (ordo-session-queue session)))))
    (let ((urgent (ordo-crew--get session :urgent)))
      (ordo-crew--put session :pending nil)
      (ordo-crew--put session :urgent nil)
      (ordo-crew--deliver session (ordo-crew--combine texts) urgent))))

(defun ordo-crew--steer-held (session)
  "Steer SESSION's held nudges into its turn when one of them is urgent.
For a member that was at a permission prompt when an urgent one came,
and is `working' again now the prompt is answered."
  (when-let* (((ordo-crew--get session :urgent))
              (texts (ordo-crew--get session :pending))
              ((eq (ordo-session-status session) 'working)))
    (ordo-crew--steer session texts)))

(defun ordo-crew--turn-ended (session)
  "Act on SESSION's member now its turn has ended.
A pool slot's session ends when its item is no longer its open work (see
`ordo-crew--maybe-end-slot').  Any other member sleeps when it has
nothing to do (see `ordo-crew--maybe-sleep'), is refreshed when due, or
is asked to checkpoint when its context is past
its limit (see `ordo-crew--context-check'); otherwise its held nudges are
delivered.  A refresh carries the held nudges into the new session, so
new work starts in a fresh context rather than at the end of the old one."
  (ordo-crew--count-turn session)
  (unless (or (ordo-crew--maybe-end-slot session)
              (ordo-crew--maybe-sleep session)
              (ordo-crew--maybe-refresh session)
              (ordo-crew--context-check session))
    (ordo-crew--flush session)))

;;; Heard from, and acted on

(defun ordo-crew--count-turn (session)
  "Count a finished turn of SESSION, and against each item it was told about."
  (ordo-crew--put session :turns (1+ (or (ordo-crew--get session :turns) 0)))
  (setf (alist-get (cons (ordo-crew--get session :root) (ordo-crew--get session :member))
                   ordo-crew--failed-starts nil t #'equal)
        nil)
  (dolist (entry (ordo-crew--get session :expected))
    (when (cdr entry) (setcdr entry (1+ (cdr entry))))))

(defun ordo-crew--input-submitted (session)
  "Start counting turns for each item SESSION was told about but had not seen."
  (dolist (entry (ordo-crew--get session :expected))
    (unless (cdr entry) (setcdr entry 0))))

(defun ordo-crew--expect (member root id)
  "Expect MEMBER of ROOT's crew to act on item ID it is about to be told about.
A sleeping member's expectation waits for the session its wake starts.
Nothing is expected of a pool slot by name: its session is expected to
act on the one item it was started for; see `ordo-crew--start-slot'."
  (cond
   ((ordo-crew--slot-p member root) nil)
   ((ordo-crew-member-session member root)
    (let ((session (ordo-crew-member-session member root)))
      (ordo-crew--put session :expected
                      (cons (cons id nil)
                            (assoc-delete-all id (ordo-crew--get session :expected))))))
   ((ordo-crew--asleep member root)
    (let ((key (cons (ordo-crew--normal-root root) member)))
      (cl-pushnew id (alist-get key ordo-crew--wake-expected nil nil #'equal)
                  :test #'equal)))))

(defun ordo-crew--heard (actor root id)
  "Note a request from ACTOR of ROOT's crew, naming item ID or nil.
Any request shows ACTOR's crew tools work; one naming an item it was
told about shows it acted on it."
  (when-let* ((session (ordo-crew-member-session actor root)))
    (let ((first (not (ordo-crew--get session :heard))))
      (ordo-crew--put session :heard t)
      (when id
        (ordo-crew--put session :expected (assoc-delete-all id (ordo-crew--get session :expected))))
      (when first
        (ordo-crew--session-changed (ordo-crew--get session :root))))))

(defun ordo-crew--unacted (session)
  "The (ID . TURNS) SESSION's member was told about and has left alone, or nil.
Only past `ordo-crew-ack-turns', and only while the member has no
other item ACTIVE: one working an item through several turns may leave
the next untouched.  Forgets items that closed or changed owner."
  (let ((late (lambda (entry) (and (cdr entry) (>= (cdr entry) ordo-crew-ack-turns)))))
    (when (and ordo-crew-ack-turns
               (seq-find late (ordo-crew--get session :expected)))
      (let* ((owned (seq-filter (lambda (item) (member (plist-get item :state)
                                                       ordo-crew--open-states))
                                (ordo-crew-queue-list (ordo-crew--get session :root)
                                                     (ordo-crew--get session :member))))
             (owned-ids (mapcar (lambda (item) (plist-get item :id)) owned))
             (expected (seq-filter (lambda (entry) (member (car entry) owned-ids))
                                   (ordo-crew--get session :expected))))
        (ordo-crew--put session :expected expected)
        (unless (seq-find (lambda (item)
                            (and (equal (plist-get item :state) "ACTIVE")
                                 (not (assoc (plist-get item :id) expected))))
                          owned)
          (seq-find late expected))))))

(defun ordo-crew--working-item (root member)
  "MEMBER's ACTIVE item in ROOT's queue that was touched last, or nil."
  (car (seq-sort-by (lambda (item)
                      (float-time (or (ordo-crew--item-last-time item) 0)))
                    #'>
                    (seq-filter (lambda (item) (equal (plist-get item :state) "ACTIVE"))
                                (ordo-crew-queue-list root member)))))

(defun ordo-crew--permission-answered (session entry)
  "Log SESSION's permission ENTRY, which has just been answered.
See `ordo-crew-log-permissions'."
  (when ordo-crew-log-permissions
    (when-let* ((member (ordo-crew--get session :member))
                (root (ordo-crew--get session :root))
                (item (ordo-crew--working-item root member)))
      (ordo-crew-queue-record-permission
       root (plist-get item :id) member
       (plist-get entry :title) (format "%s" (plist-get entry :answer))))))

(defun ordo-crew--held (session)
  "How many messages SESSION's member has waiting: the crew's and the session's."
  (+ (length (ordo-crew--get session :pending))
     (length (ordo-session-queue session))))

;;; Stuck members

(defcustom ordo-crew-stall-minutes 10
  "Minutes a member may read busy with no activity before it counts as stuck.
A turn whose end never arrives leaves it busy forever, and every nudge
sent to it waits behind that turn.  Seen 2026-09-30: a gate held two of
the human's decisions for an hour behind a turn that had ended."
  :type 'number
  :group 'ordo-crew)

(defconst ordo-crew--limit-re
  (concat "hit your [a-z ]*limit[^\n]*?resets[^0-9\n]*"
          "\\([0-9]\\{1,2\\}\\)\\(?::\\([0-9]\\{2\\}\\)\\)? ?\\([ap]m\\)"
          ;; and the time zone, which is not output that came after it.
          "\\(?: ([^)\n]*)\\)?")
  "Matches the agent's usage-limit error, capturing its reset time of day.")

(defun ordo-crew--limit-reset (tail &optional now)
  "The reset time in TAIL's last usage-limit error, or nil when TAIL has none.
TAIL is the end of a member's output.  Only the LAST error counts, and
only when nothing but the prompt follows it: a session that has run
since is not limited.  The time is today's at NOW (default: the current
time), so a reset earlier today is in the past."
  (let ((start nil) (pos 0))
    (while (string-match ordo-crew--limit-re tail pos)
      (setq start (match-beginning 0) pos (match-end 0)))
    (when (and start
               (string-match ordo-crew--limit-re tail start)
               ;; After the error: its "Details" fold, box lines and the prompt.
               (not (string-match-p "[[:alnum:]]\\{4,\\}"
                                    (replace-regexp-in-string
                                     "Details\\|Claude>" "" (substring tail (match-end 0))))))
      (let* ((hour (string-to-number (match-string 1 tail)))
             (minute (if (match-string 2 tail) (string-to-number (match-string 2 tail)) 0))
             (pm (equal (match-string 3 tail) "pm"))
             (hour24 (+ (mod hour 12) (if pm 12 0)))
             (d (decode-time (or now (current-time)))))
        (encode-time (list 0 minute hour24 (nth 3 d) (nth 4 d) (nth 5 d)
                           nil -1 (nth 8 d)))))))

(defvar ordo-crew--limit-nudged nil
  "Alist of (SESSION-ID . TIME): when a limited member was last told to resume.")

(defun ordo-crew--limit-answer (session)
  "Return SESSION's last answer or notice entry, or nil.
A user entry is not an answer: the member was prompted since, so
nothing said before it is its current word."
  (let ((entry (seq-find (lambda (e) (memq (plist-get e :type) '(user agent notice)))
                         (reverse (ordo-session-entries session)))))
    (and (memq (plist-get entry :type) '(agent notice)) entry)))

(defun ordo-crew--limited (session)
  "Non-nil when SESSION stopped at a usage limit that has since reset.
The error is the agent's last answer, or the notice of its failed
prompt, and counts only while nobody has said anything since."
  (when-let* ((entry (ordo-crew--limit-answer session))
              (reset (ordo-crew--limit-reset (or (plist-get entry :text) ""))))
    (and (time-less-p reset nil) reset)))

(defun ordo-crew--limit-waiting (session &optional now)
  "SESSION's reset time while it waits inside a usage limit, or nil.
The last answer or notice is a limit error whose reset has not come by
NOW (default: the current time), so the member is sitting inside a
window that clears itself with no recovery.  The reset is read at the
notice's own time: a clock time at or before the notice cannot be that
day's -- an evening notice of a weekly limit that \"resets 12pm\" -- so
it is taken to be the next day's."
  (let ((now (or now (current-time))))
    (when-let* ((entry (ordo-crew--limit-answer session))
                (time (or (ordo-crew--get session :last-activity) now))
                (reset (ordo-crew--limit-reset (or (plist-get entry :text) "") time)))
      (when (time-less-p reset time)
        (setq reset (time-add reset 86400)))
      (and (time-less-p now reset) reset))))

(defun ordo-crew--member-stuck (session)
  "Why the member SESSION is stuck, or nil when it is not.
Two ways that recovery handles: busy with no activity for
`ordo-crew-stall-minutes'; or idle after a usage-limit error whose reset
time has passed -- the turn was cut off and nothing restarts it, as on
2026-10-01, when the whole crew sat idle for 40 minutes after the reset.
A member inside a limit window is not stuck but waiting: nothing to
recover, and no clock of ours to watch (see `ordo-crew--limit-waiting'),
so every branch here is silent until the window closes.
Two more need no recovery, only the human: a turn ended and its crew MCP
program was never heard from, so it has no crew tools; or it left an item
it was told about untouched (see `ordo-crew--unacted').
Never signals."
  (condition-case nil
      (let* ((busy (ordo-crew--busy-p session))
             (last (ordo-crew--get session :last-activity))
             (quiet (and last (/ (float-time (time-subtract nil last)) 60.0)))
             (held (ordo-crew--held session))
             (waiting (if (> held 0)
                          (format " (%d message%s waiting)" held (if (= held 1) "" "s"))
                        "")))
        (cond
         ((ordo-crew--limit-waiting session) nil)
         ((and (not busy) (ordo-crew--limited session))
          "stopped at a usage limit that has since reset; tell it to resume")
         ;; Only a running turn stalls.  One at a permission prompt waits
         ;; on the human, and cancelling it would deny the prompt.
         ((and (eq (ordo-session-status session) 'working)
               quiet (>= quiet ordo-crew-stall-minutes))
          (format "busy with no activity for %d min%s; cancel its turn with C-c C-c in its session"
                  (round quiet) waiting))
         ((and (not busy) (not (ordo-crew--get session :heard))
               (> (or (ordo-crew--get session :turns) 0) 0))
          "its crew tools never answered: no crew_* call or tool list from its MCP program \
since it started; check its MCP servers, then restart it")
         ((and (not busy) (zerop held))
          (when-let* ((late (ordo-crew--unacted session)))
            (format "has not touched item %s in %d turn%s since it was told about it"
                    (car late) (cdr late) (if (= (cdr late) 1) "" "s"))))))
    (error nil)))

(defvar ordo-crew--watch-timer nil
  "The timer `ordo-crew-watch-mode' runs.")

(defvar ordo-crew--warned nil
  "Ids of member sessions already warned about for their current stuck episode.")

(defcustom ordo-crew-auto-recover nil
  "When non-nil, `ordo-crew-watch-mode' recovers a stuck member itself.
Only a member with messages waiting: one that reads busy and silent past
`ordo-crew-stall-minutes' has its turn cancelled.  A member waiting at a
permission prompt is never touched, because a cancel denies the prompt.
It can still cancel a member genuinely silent in a long step, which is
why it needs messages waiting and why it is off by default."
  :type 'boolean
  :group 'ordo-crew)

(defconst ordo-crew--interrupted-text
  (concat "Your last turn was interrupted by the crew's stall recovery, so its last "
          "action may not have finished. Check git status and your checkpoint before "
          "you carry on, and re-run anything that was cut off.")
  "Sent to a member that recovery interrupted.
Without it, a member can take an interrupted commit or test run as done.")

(defun ordo-crew--recover (session)
  "Unstick the member SESSION; return what was done, or nil."
  (let* ((held (ordo-crew--held session))
         (id (ordo-session-id session))
         (nudged (alist-get id ordo-crew--limit-nudged nil nil #'equal)))
    (cond
     ;; Cut off by a usage limit: nothing to resume, so say so.  At most
     ;; every 30 minutes, because a limit that is still on (a weekly one
     ;; read as today's time) answers the nudge with the same error.
     ((and (not (ordo-crew--busy-p session)) (ordo-crew--limited session))
      (unless (and nudged (< (float-time (time-subtract nil nudged)) 1800))
        (setf (alist-get id ordo-crew--limit-nudged nil nil #'equal) (current-time))
        (ordo-crew--deliver
         session (concat "The usage limit that stopped your last turn has reset. Resume: "
                         "check your open items and carry on from where you stopped, "
                         "re-running anything that was cut off."))
        "told it to resume"))
     ((zerop held) nil)
     ((eq (ordo-session-status session) 'needs-you) nil)
     ((eq (ordo-session-status session) 'working)
      ;; `ordo-session-cancel' drops the session's own queue, so it moves
      ;; to the crew's first and nothing waiting is lost.
      (ordo-crew--put session :pending (append (ordo-session-queue session)
                                              (ordo-crew--get session :pending)))
      (ordo-session-cancel session)
      ;; Held with the rest, so it arrives with them when the turn ends.
      (ordo-crew--deliver session ordo-crew--interrupted-text)
      "cancelled its turn; what it holds goes when the turn ends")
     (t
      (ordo-crew--flush session)
      (format "delivered %d held message%s" held (if (= held 1) "" "s"))))))

(defun ordo-crew--say (text)
  "Tell the human TEXT where they will see it: a warning and the echo area."
  (display-warning 'ordo-crew text :warning)
  (message "%s" text))

(defun ordo-crew--deliver-stranded (session)
  "Deliver what SESSION holds if it is idle.
The backstop for a turn end the crew missed.  A queue the session holds
after a turn that stopped short (`ordo-session-queue-held-p') is sent
first, as the crew once recovered with agent-shell's prompt-queue
resume: no person is there to resume it.  Then held nudges go, once
nothing is running."
  (when (ordo-session-queue-held-p session)
    (ordo-session-send-queue session))
  (when (and (ordo-crew--get session :pending)
             (eq (ordo-session-status session) 'idle))
    (ordo-crew--flush session)))

(defun ordo-crew--ledger (spec)
  "The HISTORY.md the lead started from SPEC should review.
It is the one beside the lead's brief when that brief is an absolute
file name with a readable HISTORY.md in its directory, else the generic
`crew/briefs/HISTORY.md' of this package."
  (let* ((brief (or (plist-get spec :brief)
                    (plist-get (ordo-crew--role (plist-get spec :role)) :brief)))
         (own (and (stringp brief) (file-name-absolute-p brief)
                   (expand-file-name "HISTORY.md"
                                     (file-name-directory (expand-file-name brief))))))
    (if (and own (file-readable-p own))
        own
      (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir))))

(defun ordo-crew--lead-member-p (root)
  "Non-nil when a profile for ROOT has a member with role `lead'."
  (seq-some (lambda (profile)
              (seq-some (lambda (spec) (equal (plist-get spec :role) "lead"))
                        (plist-get (cdr profile) :members)))
            (ordo-crew--profiles-for-root root)))

(defun ordo-crew--ensure-rule-review (root &optional time)
  "Give ROOT's lead its rule-review item for the ISO week of TIME (default now).
Returns the item's id, or nil when no lead member of ROOT's crew is
running or asleep.  The request id is the week, so a second call in the
same week finds the item it made instead of creating another; see
`ordo-crew-queue-find-request'.

A crew with a pool and no member with role `lead' has nobody to give
the item to.  There it is filed as a waiting pool item of kind `rules',
and its brief names the HISTORY.md beside the kind's brief, else the
generic one; see `ordo-crew--ledger'."
  (if (and (ordo-crew--pool root) (not (ordo-crew--lead-member-p root)))
      (let ((request (format-time-string "rule-review-%G-W%V" time)))
        (or (ordo-crew-queue-find-request root "ordo" request)
            (ordo-crew-queue-create
             root "ordo"
             :title (format-time-string "Weekly rule review %G-W%V" time)
             :owner "pool" :kind "rules"
             :request request
             :brief (format "Review the rules in %s, as your WEEKLY rule says."
                            (ordo-crew--ledger
                             (list :brief (plist-get (ordo-crew-kind root "rules") :brief)))))))
    (ordo-crew--ensure-lead-rule-review root time)))

(defun ordo-crew--ensure-lead-rule-review (root time)
  "Give the lead member of ROOT's crew its rule-review item for TIME's week.
See `ordo-crew--ensure-rule-review', which calls this for a crew with a
lead member or without a pool."
  (let* ((session (seq-find (lambda (session)
                              (equal (plist-get (ordo-crew--get session :spec) :role) "lead"))
                            (ordo-crew--member-sessions root)))
         ;; A sleeping lead gets it too; the item is PENDING, so the
         ;; watch tick wakes the lead for it.
         (asleep (and (not session)
                      (seq-find (lambda (e) (and (equal (car e) (ordo-crew--normal-root root))
                                                 (equal (plist-get (cddr e) :role) "lead")))
                                ordo-crew--sleepers)))
         (lead (if session (ordo-crew--get session :member) (cadr asleep)))
         (spec (if session (ordo-crew--get session :spec) (cddr asleep)))
        (request (format-time-string "rule-review-%G-W%V" time)))
    (when lead
      (or (ordo-crew-queue-find-request root "ordo" request)
          (ordo-crew-queue-create
           root "ordo"
           :title (format-time-string "Weekly rule review %G-W%V" time)
           :owner lead
           :request request
           :brief (format "Review the rules in %s, as your WEEKLY rule says."
                          (ordo-crew--ledger spec)))))))

(defun ordo-crew--watch ()
  "Warn once about each member that has become stuck, recovering it if allowed.
First wakes each sleeping member that owns a PENDING or ACTIVE item, and
delivers nudges held by an idle member whose turn end was missed.  Ends
an idle slot session whose item is no longer its open work, and gives
each free slot of a started pool its next item; see `ordo-crew--assign'."
  ;; The backstop for a slot's turn end the crew missed.
  (dolist (session (ordo-crew--member-sessions))
    (when (eq (ordo-session-status session) 'idle)
      (condition-case nil (ordo-crew--maybe-end-slot session) (error nil))))
  (let ((sessions (ordo-crew--member-sessions)))
    (dolist (root (ordo-crew--running-roots))
      (condition-case err (ordo-crew--ensure-rule-review root)
        (error (message "ordo-crew: weekly rule review for %s: %s"
                        root (error-message-string err))))
      (condition-case err
          (when (ordo-crew--gated-p root)
            (require 'ordo-crew-gate)
            (ordo-crew-gate-tick root))
        (error (message "ordo-crew: gate for %s: %s" root (error-message-string err)))))
    ;; Room can appear without an end: a cap raised, a member failed
    ;; while its event was missed.
    (dolist (root (ordo-crew--running-roots))
      (condition-case err (ordo-crew--admit root)
        (error (message "ordo-crew: waking %s: %s" root (error-message-string err))))
      (ordo-crew--assign root))
    ;; The backstop wake: an item written into the queue by hand, or a
    ;; wake whose start failed.
    (dolist (entry (copy-sequence ordo-crew--sleepers))
      (condition-case err
          (when (ordo-crew--owns-work-p (cadr entry) (car entry))
            (ordo-crew-wake (cadr entry) (car entry)))
        (error (message "ordo-crew: waking %s: %s" (cadr entry) (error-message-string err)))))
    (dolist (session sessions)
      (condition-case nil (ordo-crew--deliver-stranded session) (error nil))
      (let ((why (ordo-crew--member-stuck session))
            (id (ordo-session-id session))
            (name (ordo-crew--get session :member)))
        (cond
         (why
          (let ((done (and ordo-crew-auto-recover
                           (condition-case err (ordo-crew--recover session)
                             (error (format "recovery failed: %s" (error-message-string err)))))))
            (cond
             (done (ordo-crew--say (format "%s was stuck (%s); %s" name why done)))
             ((not (member id ordo-crew--warned))
              (push id ordo-crew--warned)
              (ordo-crew--say (format "%s looks stuck: %s" name why))))))
         (t
          (setq ordo-crew--warned (delete id ordo-crew--warned))))))
    (setq ordo-crew--warned
          (seq-filter (lambda (id) (seq-find (lambda (s) (equal (ordo-session-id s) id)) sessions))
                      ordo-crew--warned)))
  (ordo-crew--archive-daily))

;;;###autoload
(define-minor-mode ordo-crew-watch-mode
  "Check every crew member each minute, and warn once when one is stuck.
Also archives each running crew's long-closed items once a day; see
`ordo-crew-archive-days', and advances the gate of each running crew
with a `:check' profile; see `ordo-crew-gate'."
  :global t
  :group 'ordo-crew
  (when ordo-crew--watch-timer
    (cancel-timer ordo-crew--watch-timer)
    (setq ordo-crew--watch-timer nil))
  (when ordo-crew-watch-mode
    (setq ordo-crew--watch-timer
          (run-with-timer 60 60 #'ordo-crew--watch))))

(defun ordo-crew--notify (member root text &optional urgent)
  "Tell crew MEMBER of the project at ROOT TEXT if its session is running.
A sleeping member is woken, and gets TEXT after its brief; see
`ordo-crew-wake'.  URGENT is as for `ordo-crew--deliver'.  A pool slot
is told nothing by name and is never woken: its session works one item,
and what it has to know is written on that item and given to the session
that works it; see `ordo-crew--slot-note' and `ordo-crew--slot-tell'."
  (cond ((ordo-crew--slot-p member root) nil)
        ((ordo-crew-member-session member root)
         (ordo-crew--deliver (ordo-crew-member-session member root) text urgent))
        (t (ordo-crew-wake member root (list text)))))

;;; Session events

(defun ordo-crew--session-changed (root)
  "Run `ordo-crew-session-changed-hook' with ROOT.  Never signals."
  (condition-case nil
      (run-hook-with-args 'ordo-crew-session-changed-hook root)
    (error nil)))

(defun ordo-crew--on-lead-event (session event)
  "Follow lead SESSION through EVENT; do nothing for any other session.
The first `idle' ends startup and sends `ordo-crew--lead-intro', as a
member gets its intro.  An `ended' session is forgotten.  Never signals."
  (when-let* ((root (ordo-crew-lead-session-p session)))
    (condition-case err
        (pcase event
          ('status-changed
           (when (and (eq (ordo-session-status session) 'idle)
                      (not (ordo-session-last-entry session 'user)))
             (ordo-session-send session (ordo-crew--lead-intro root))))
          ('ended (remhash (ordo-session-id session) ordo-crew--leads)))
      (error (message "ordo-crew: %s: %s" (ordo-session-title session)
                      (error-message-string err))))))

(defvar ordo-crew--restarting nil
  "Non-nil while a member's session ends only to start again at once.
Its place under :max-awake is its own, so no waiting wake is admitted.")

(defun ordo-crew--on-event (session event entry)
  "Hook function: follow member SESSION through EVENT with ENTRY.
The first `idle' ends startup and sends the intro; each later one ends a
turn.  An urgent nudge held at a permission prompt is steered in once
the turn runs again.  Every entry added or changed is activity, a user
entry is input submitted, and an answered permission is logged.  A lead
session gets only its first message; see `ordo-crew--on-lead-event'."
  (ordo-crew--on-lead-event session event)
  (when (gethash (ordo-session-id session) ordo-crew--members)
    (let ((root (ordo-crew--get session :root)))
      (condition-case err
          (pcase event
            ((or 'entry-added 'entry-updated)
             (ordo-crew--put session :last-activity (current-time))
             (pcase (plist-get entry :type)
               ('user (when (eq event 'entry-added) (ordo-crew--input-submitted session)))
               ('permission (when (and (eq event 'entry-updated) (plist-get entry :answer))
                              (ordo-crew--permission-answered session entry)))))
            ('status-changed
             (pcase (ordo-session-status session)
               ('idle (if (ordo-session-last-entry session 'user)
                          (ordo-crew--turn-ended session)
                        (ordo-crew--introduce session)))
               ('working (ordo-crew--steer-held session))
               ('failed (ordo-crew--failed session)
                        (ordo-crew--admit root)
                        (when (plist-get (ordo-crew--get session :spec) :item)
                          (ordo-crew--slot-ended (ordo-crew--get session :member) root))))
             (ordo-crew--session-changed root))
            ('ended
             (let ((member (ordo-crew--get session :member))
                   (slot (plist-get (ordo-crew--get session :spec) :item)))
               (remhash (ordo-session-id session) ordo-crew--members)
               (setf (alist-get (ordo-session-id session) ordo-crew--limit-nudged
                                nil 'remove #'equal)
                     nil)
               (unless ordo-crew--restarting (ordo-crew--admit root))
               (when slot (ordo-crew--slot-ended member root)))
             (ordo-crew--session-changed root)))
        (error (message "ordo-crew: %s: %s" (ordo-session-title session)
                        (error-message-string err)))))))

(add-hook 'ordo-session-events-functions #'ordo-crew--on-event)

(defun ordo-crew--failed (session)
  "Record SESSION's member asleep when its session failed and it was fresh.
Otherwise a member a wake started would be neither running nor asleep,
and no nudge or tick would start it again.  The nudges it held stay with
the failed session and go to the next one; see
`ordo-crew--take-dead-pending'."
  (let ((spec (ordo-crew--get session :spec))
        (root (ordo-crew--get session :root))
        (member (ordo-crew--get session :member)))
    ;; A slot is never recorded asleep: assignment starts it again.  The
    ;; count stops that after two sessions that never finished a turn.
    (when (and (plist-get spec :item)
               (zerop (or (ordo-crew--get session :turns) 0)))
      (cl-incf (alist-get (cons root member) ordo-crew--failed-starts 0 nil #'equal)))
    (when (and (plist-get spec :fresh)
               (not (ordo-crew-member-session member root)))
      (when (zerop (or (ordo-crew--get session :turns) 0))
        (cl-incf (alist-get (cons root member) ordo-crew--failed-starts 0 nil #'equal)))
      (ordo-crew--record-asleep root member spec)
      (ordo-crew--session-changed root))))

(defun ordo-crew--running-roots ()
  "Return the roots of every crew with a running member, most recent first.
A crew whose members are all asleep still runs, and so does a started
pool with no session; see `ordo-crew--pools'."
  (delete-dups (append (mapcar (lambda (session) (ordo-crew--get session :root))
                               (ordo-crew--member-sessions))
                       (mapcar #'car ordo-crew--sleepers)
                       (seq-filter #'ordo-crew--pool ordo-crew--pools))))

(defun ordo-crew--read-root (prompt)
  "Return a crew root, asking with PROMPT only when it is not obvious.
Inside a member's session buffer, its crew; with one crew running, that
one; with several, a choice among them; with none, a directory."
  (let ((here (seq-find (lambda (session) (eq (ordo-chat-buffer session) (current-buffer)))
                        (ordo-crew--member-sessions)))
        (roots (ordo-crew--running-roots)))
    (cond (here (ordo-crew--get here :root))
          ((null roots) (read-directory-name prompt (ordo-crew--default-root)))
          ((null (cdr roots)) (car roots))
          (t (completing-read prompt roots nil t nil nil (car roots))))))

(defun ordo-crew--default-root ()
  "Return the current project root, or `default-directory'."
  (if-let* ((project (project-current))) (project-root project) default-directory))

(defun ordo-crew--write-claude-settings (directory root settings)
  "Merge SETTINGS into DIRECTORY's .claude/settings.local.json.
SETTINGS is a plist of top-level Claude Code settings, keyword keys as
`json-serialize' takes them.  Keys already in the file and not in
SETTINGS, such as `permissions', are kept.  Returns `written';
`skipped-root' when the settings directory, links followed, is inside
the crew ROOT (the human's own checkout is never written);
`skipped-malformed' when the existing file is not a JSON object (it is
left untouched); `failed' when the file cannot be written; or nil when
SETTINGS is nil."
  (let ((dir (file-truename (expand-file-name ".claude/" directory))))
    (cond
     ((null settings) nil)
     ((file-in-directory-p dir (file-truename root)) 'skipped-root)
     (t
      (condition-case nil
          (ordo-crew--merge-claude-settings
           (expand-file-name "settings.local.json" dir) settings)
        (file-error 'failed))))))

(defun ordo-crew--merge-claude-settings (file settings)
  "Merge SETTINGS into the JSON object in FILE.
See `ordo-crew--write-claude-settings' for the result."
  (let ((current (if (file-exists-p file)
                        (condition-case nil
                            (with-temp-buffer
                              (insert-file-contents file)
                              (json-parse-buffer :object-type 'plist
                                                 :null-object :null :false-object :false))
                          (error 'malformed))
                      nil)))
    (if (or (eq current 'malformed) (and current (not (plistp current))))
        'skipped-malformed
      (cl-loop for (key value) on settings by #'cddr
               do (setq current (plist-put current key value)))
      (make-directory (file-name-directory file) t)
      (let ((temp (make-temp-file (expand-file-name ".settings-" (file-name-directory file))))
            (coding-system-for-write 'utf-8-unix))
        (unwind-protect
            (progn
              (with-temp-file temp (json-insert current))
              (rename-file temp file t))
          (when (file-exists-p temp) (delete-file temp))))
      'written)))

(cl-defun ordo-crew--start-member (root role &key name directory brief socket fresh
                                        fresh-at-context claude-settings backend model
                                        item)
  "Start crew member NAME (default ROLE) of ROOT's crew and return its session.
The session runs in DIRECTORY (default ROOT) but acts on ROOT's queue.
BRIEF overrides ROLE's brief.  SOCKET is the Emacs server to reach.
FRESH non-nil gives the member a new session after each item it closes;
see `ordo-crew--maybe-refresh'.  FRESH-AT-CONTEXT, a number of tokens,
asks the member to checkpoint once its context passes it; see
`ordo-crew--context-check'.  BACKEND and MODEL, else ROLE's :backend
and :model, choose the agent and its model.  CLAUDE-SETTINGS, else ROLE's
:claude-settings, is merged into DIRECTORY's Claude settings when the
member runs the \"claude\" backend; see
`ordo-crew--write-claude-settings'.  ITEM is the id of the one item a
pool slot's session works; see `ordo-crew--start-slot'.  Nudges a failed
session of the member
was holding go to the new one.  Returns nil when the member is already
running, and signals `user-error' when its brief or the protocol cannot
be read; see `ordo-crew--start-refusal'."
  (let* ((root (ordo-crew--normal-root root))
         (member (ordo-crew-member-name (or name role) root)))
    (if (ordo-crew-member-session member root)
        (progn (message "%s is already running" member) nil)
      ;; Nothing is made for a member that would be handed a path where
      ;; its brief should be.  A member that is already running is left
      ;; alone: it was started when the brief could still be read.
      (when-let* ((refusal (ordo-crew--start-refusal
                            member role (or brief (plist-get (ordo-crew--role role) :brief))
                            item)))
        (user-error "%s" refusal))
      (let* ((plist (ordo-crew--role role))
             (backend-arg backend)
             (backend (or backend (plist-get plist :backend) ordo-session-default-backend))
             (settings (or claude-settings (plist-get plist :claude-settings)))
             (written (and (equal backend "claude")
                           (ordo-crew--write-claude-settings (or directory root) root settings)))
             (held (ordo-crew--take-dead-pending member root))
             (session (ordo-session-create
                       (ordo-session-make-backend backend)
                       (ordo-crew--normal-root (or directory root))
                       member)))
        ;; A lane's conversation is crew work, not the person's, so
        ;; closing its buffer must never distill it.
        (setf (ordo-session-crew session) t)
        ;; However it starts, it is no longer asleep.
        (setq ordo-crew--sleepers (delq (ordo-crew--asleep member root) ordo-crew--sleepers))
        (puthash (ordo-session-id session)
                 (list :member member :root root
                       :spec (list :role role :name name :directory directory
                                   :brief brief :socket socket :fresh fresh
                                   :fresh-at-context fresh-at-context
                                   :claude-settings claude-settings
                                   :backend backend-arg :model model
                                   :item item)
                       :pending held :urgent nil :refresh nil :heard nil :turns 0
                       :expected nil :cost-baseline 0 :last-activity (current-time))
                 ordo-crew--members)
        ;; A native member's crew tools run in this Emacs (ordo-native-tools.el).
        (setf (ordo-session-mcp-servers session)
              (if (ordo-crew--provider-p backend)
                  ordo-session-mcp-servers
                (append ordo-session-mcp-servers
                        (list (ordo-crew--mcp-server member root socket)))))
        (setf (ordo-session-model session) (or model (plist-get plist :model)))
        (when-let* ((why (alist-get written
                                    '((skipped-root . "it runs in the crew root")
                                      (skipped-malformed . ".claude/settings.local.json is not a JSON object")
                                      (failed . ".claude/settings.local.json cannot be written")))))
          (message "ordo-crew: %s: Claude settings not written (%s)" member why))
        (ordo-backend-start (ordo-session-backend session) session)
        (when (equal role "lead")
          (condition-case err (ordo-crew--ensure-rule-review root)
            (error (message "ordo-crew: weekly rule review for %s: %s"
                            root (error-message-string err)))))
        session))))

;;; A fresh context per item

(defun ordo-crew--brief-fingerprint (spec root)
  "A short fingerprint of the brief and protocol for a SPEC member in ROOT.
It changes when either text changes, so a report can tell versions apart."
  (when spec
    (substring (sha1 (concat (ordo-crew--role-brief (plist-get spec :role) root (plist-get spec :brief))
                             "\n" (cond ((plist-get spec :item)
                                         (ordo-crew--text ordo-crew--pool-protocol))
                                        (ordo-crew-protocol
                                         (ordo-crew--text ordo-crew-protocol))
                                        (t ""))))
               0 8)))

(defun ordo-crew--item-closed (member root id)
  "MEMBER of ROOT's crew closed or handed off item ID.
Records on ID what the member's session spent since its last close (see
`ordo-crew-queue-record-usage') and which brief and model did the
work (see `ordo-crew-queue-record-run'), then marks the member due
a fresh context (see `ordo-crew--fresh-due')."
  (when-let* ((session (ordo-crew-member-session member root)))
    (ordo-crew--record-usage session id)
    (condition-case err
        (ordo-crew-queue-record-run
         root id (ordo-crew--brief-fingerprint (ordo-crew--get session :spec) root)
         (ordo-session-model session))
      (error (message "ordo-crew: brief and model for %s not recorded: %s"
                      id (error-message-string err)))))
  (ordo-crew--fresh-due member root))

(defun ordo-crew--record-usage (session id)
  "Record on item ID what SESSION spent since its member's last close.
See `ordo-crew-queue-record-usage'.  The spend counts from now on."
  ;; The agent's usage: `used' is the context in tokens, 0 when the
  ;; agent sent none, and `cost' the session's cost so far.
  (let* ((root (ordo-crew--get session :root))
         (usage (ordo-session-usage-summary session))
         (used (plist-get usage :used))
         (cost (or (plist-get usage :cost) 0))
         (spent (max 0 (- cost (or (ordo-crew--get session :cost-baseline) 0)))))
    (ordo-crew--put session :cost-baseline cost)
    (when (> spent 0)
      (condition-case err
          (ordo-crew-queue-record-usage root id spent (and (> used 0) used))
        (error (message "ordo-crew: usage for %s not recorded: %s"
                        id (error-message-string err)))))))

(defun ordo-crew--record-spend (session)
  "Record what SESSION spent since its last close on its member's ACTIVE item.
Called before the session ends for a restart or for sleep, which would
otherwise lose that spend.  Nothing is recorded without an ACTIVE item."
  (when-let* ((item (ordo-crew--working-item (ordo-crew--get session :root)
                                             (ordo-crew--get session :member))))
    (ordo-crew--record-usage session (plist-get item :id))))

(defun ordo-crew--fresh-due (member root)
  "Note that MEMBER of ROOT's crew closed an item.
A member started with :fresh-per-item gets a new session once its turn
ends.  Every call re-reads the whole session, so a member that has done
twenty items carries all twenty into the twenty-first: on 2026-10-07 the
pearl crew re-read 1.47 billion tokens, at 258k to 814k per call."
  (when-let* ((session (ordo-crew-member-session member root))
              ((plist-get (ordo-crew--get session :spec) :fresh)))
    (ordo-crew--put session :refresh t)))

(defun ordo-crew--refresh-blocker (session)
  "Why SESSION cannot be given a fresh session now, or nil when it can.
Never while it works, waits at a permission prompt, holds a human's draft
in its session buffer or has prompts queued, which a new session would
lose."
  (pcase (ordo-session-status session)
    ('needs-you "at a permission prompt")
    ((or 'starting 'working) "busy")
    (_ (cond ((ordo-chat-draft-p session) "a draft in its input")
             ((ordo-session-queue session) "queued messages")))))

(defun ordo-crew--maybe-refresh (session)
  "Give SESSION's member a new session if it is due one and nothing blocks it.
The new session gets the brief and, through `ordo-crew--intro', the
items the member still owns with their checkpoints.  Nudges SESSION was
holding move to the new session.  When something blocks it, it stays
due and the next turn end tries again.  Never for a pool slot: its
session ends and assignment starts the next one, with the spec of the
next item's kind; see `ordo-crew--maybe-end-slot'.
Returns the new session, or nil."
  (when-let* (((ordo-crew--get session :refresh))
              ((not (plist-get (ordo-crew--get session :spec) :item)))
              ((ordo-crew--live-p session))
              ((not (ordo-crew--refresh-blocker session)))
              ;; A brief that can no longer be read would leave no session
              ;; at all: keep this one, still due, with what it holds.
              ((not (ordo-crew--refresh-refusal session))))
    (let ((spec (ordo-crew--get session :spec))
          (root (ordo-crew--get session :root))
          (held (ordo-crew--get session :pending)))
      (ordo-crew--record-spend session)
      (let ((ordo-crew--restarting t))
        (ordo-session-end session))
      (when-let* ((new (ordo-crew--start-spec root spec)))
        (ordo-crew--put new :pending held)
        new))))

(defun ordo-crew--refresh-refusal (session)
  "Why SESSION's member could not be started again now, or nil.
See `ordo-crew--start-refusal'.  The reason is also said in the echo area."
  (let* ((spec (ordo-crew--get session :spec))
         (role (plist-get spec :role))
         (why (ordo-crew--start-refusal
               (ordo-crew--get session :member) role
               (or (plist-get spec :brief) (plist-get (ordo-crew--role role) :brief))
               (plist-get spec :item))))
    (when why (message "ordo-crew: not refreshed: %s" why))
    why))

(defun ordo-crew--start-spec (root spec)
  "Start the member SPEC describes in ROOT's crew; return its session, or nil.
SPEC is a member's :spec, so a restart or a wake starts it as it was:
with its own :fresh, :fresh-at-context, :backend, :model and
:claude-settings."
  (apply #'ordo-crew--start-member root (plist-get spec :role)
         (cl-loop for key in '(:name :directory :brief :socket :fresh :fresh-at-context
                               :claude-settings :backend :model)
                  append (list key (plist-get spec key)))))

;;; A fresh session at a context threshold

(defun ordo-crew--context-check (session)
  "Ask SESSION's member once to checkpoint, when its context is past its limit.
The limit is the member's :fresh-at-context, in tokens.  Only a member
that owns an ACTIVE item is asked, and only when nothing blocks a
refresh.  The member is then due one, so its next turn end gives it a
new session with its items and checkpoints in the intro (see
`ordo-crew--maybe-refresh').  Owners once closed at a median of 119k
tokens of context, with a tail past 500k, and every call re-reads it
all.  Returns non-nil when it asked."
  (let ((limit (plist-get (ordo-crew--get session :spec) :fresh-at-context))
        (used (plist-get (ordo-session-usage-summary session) :used)))
    (when (and (numberp limit) (> used limit)
               (not (ordo-crew--get session :context-asked))
               (not (ordo-crew--refresh-blocker session))
               (ordo-crew--working-item (ordo-crew--get session :root)
                                        (ordo-crew--get session :member)))
      (ordo-crew--put session :context-asked t)
      (ordo-crew--put session :refresh t)
      (ordo-crew--deliver
       session
       (format (concat "Your context is %dk, over the crew's limit of %dk. "
                       "Call crew_checkpoint on each item you are working on with exactly "
                       "where you are and what is next, then end your turn. "
                       "You will continue in a fresh session.")
               (round used 1000) (round limit 1000)))
      t)))

;;; Sleeping members

(defun ordo-crew--owns-work-p (member root)
  "Non-nil when MEMBER owns a PENDING or ACTIVE item in ROOT's queue.
A PARKED item does not count: it waits on the human, and the decision
comes as a nudge."
  (seq-some (lambda (item) (member (plist-get item :state) '("PENDING" "ACTIVE")))
            (ordo-crew-queue-list root member)))

(defun ordo-crew--record-asleep (root member spec)
  "Record MEMBER of ROOT's crew asleep, to be started again from SPEC."
  (let ((root (ordo-crew--normal-root root)))
    (setq ordo-crew--sleepers
          (cons (cons root (cons member spec))
                (delq (ordo-crew--asleep member root) ordo-crew--sleepers)))))

(defun ordo-crew--maybe-sleep (session)
  "End SESSION and record its member asleep when it has nothing to do.
Only a member started with :fresh-per-item whose crew tools have
answered, with nothing blocking a refresh, no PENDING or ACTIVE item
and no held messages.  A member whose tools never answered stays awake,
so its stuck warning is seen.  Each session holds about 250 MB, and a
full crew plus a build has run whistle out of memory.  A nudge wakes the
member; see `ordo-crew-wake'.  Returns non-nil when it slept."
  (let ((spec (ordo-crew--get session :spec))
        (root (ordo-crew--get session :root))
        (member (ordo-crew--get session :member)))
    (when (and (plist-get spec :fresh)
               (ordo-crew--get session :heard)
               (ordo-crew--live-p session)
               (not (ordo-crew--refresh-blocker session))
               (zerop (ordo-crew--held session))
               (not (ordo-crew--owns-work-p member root)))
      (ordo-crew--record-spend session)
      (ordo-crew--record-asleep root member spec)
      (ordo-session-end session)
      t)))

(defun ordo-crew--max-awake (root)
  "The :max-awake of ROOT's profiles, or nil when none sets it."
  (seq-some (lambda (profile) (plist-get (cdr profile) :max-awake))
            (ordo-crew--profiles-for-root root)))

(defun ordo-crew--room-p (root)
  "Non-nil when one more of ROOT's members may run under its :max-awake."
  (let ((cap (ordo-crew--max-awake root)))
    (or (null cap) (< (length (ordo-crew--member-sessions root)) cap))))

(defun ordo-crew--queued (member root)
  "Return MEMBER of ROOT's entry in `ordo-crew--wake-queue', or nil."
  (seq-find (lambda (e) (and (equal (car e) root) (equal (cadr e) member)))
            ordo-crew--wake-queue))

(defun ordo-crew-wake (member root &optional texts now)
  "Wake MEMBER of ROOT's crew, which is asleep, and give it TEXTS after its brief.
TEXTS is a list of nudges.  The wake waits in `ordo-crew--wake-queue'
with its TEXTS when there is no room under the profile's :max-awake, or
when older wakes wait: they go first.  It starts when another member
sleeps or ends, or at the watch tick.  The lead, and a wake with NOW
non-nil (the human's, or the queue's own), start at once and count
towards the cap.  A wake whose start fails stays in the queue, in its
place, with its TEXTS.  A member whose session failed twice before
finishing a turn (see `ordo-crew--failed-starts') only queues its TEXTS,
until NOW is `human', which also clears the count.  A pool slot is
never woken by name: only `ordo-crew--assign' starts its session, and a
wake by the human runs that and returns the session the slot then has.
Returns the new session, or nil."
  (let* ((root (ordo-crew--normal-root root))
         (entry (ordo-crew--asleep member root))
         (queued (ordo-crew--queued member root))
         (texts (append (cdddr queued) texts))
         (key (cons root member)))
    (when (eq now 'human)
      (setf (alist-get key ordo-crew--failed-starts nil t #'equal) nil))
    (cond
     ((ordo-crew--slot-p member root)
      (when (eq now 'human)
        (ordo-crew--assign root)
        (ordo-crew-member-session member root)))
     ;; Started some other way while its wake waited: it gets the texts.
     ((null entry)
      (when queued
        (setq ordo-crew--wake-queue (delq queued ordo-crew--wake-queue))
        (when-let* ((session (ordo-crew-member-session member root)))
          (dolist (text texts) (ordo-crew--deliver session text))))
      nil)
     ((and (>= (alist-get key ordo-crew--failed-starts 0 nil #'equal) 2)
           (not (eq now 'human)))
      (if queued
          (setcdr (cddr queued) texts)
        (setq ordo-crew--wake-queue
              (append ordo-crew--wake-queue (list (cl-list* root member (current-time) texts)))))
      nil)
     ((or now (equal (plist-get (cddr entry) :role) "lead")
          (and (ordo-crew--room-p root)
               (not (seq-find (lambda (e) (and (equal (car e) root) (not (eq e queued))))
                              ordo-crew--wake-queue))))
      (condition-case err
          (when-let* ((session (ordo-crew--start-spec root (cddr entry))))
            (setq ordo-crew--wake-queue (delq queued ordo-crew--wake-queue))
            (ordo-crew--put session :pending (append (ordo-crew--get session :pending) texts))
            (when-let* ((ids (alist-get key ordo-crew--wake-expected nil nil #'equal)))
              (ordo-crew--put session :expected (mapcar #'list ids))
              (setf (alist-get key ordo-crew--wake-expected nil t #'equal) nil))
            (ordo-crew--session-changed root)
            session)
        (error
         (if queued
             (setcdr (cddr queued) texts)
           (setq ordo-crew--wake-queue
                 (append ordo-crew--wake-queue (list (cl-list* root member (current-time) texts)))))
         (message "ordo-crew: %s did not wake: %s" member (error-message-string err))
         nil)))
     (queued (setcdr (cddr queued) texts) nil)
     (t (setq ordo-crew--wake-queue
              (append ordo-crew--wake-queue (list (cl-list* root member (current-time) texts))))
        nil))))

(defun ordo-crew--admit (root)
  "Start the wakes waiting for ROOT's crew, oldest first, while there is room.
A wake that does not start stops the rest, so none passes it."
  (let ((root (ordo-crew--normal-root root)))
    (catch 'done
      (dolist (entry (seq-filter (lambda (e) (equal (car e) root)) ordo-crew--wake-queue))
        (unless (and (ordo-crew--room-p root)
                     (or (ordo-crew-wake (cadr entry) root nil t)
                         ;; One only the human restarts does not hold back the rest.
                         (>= (alist-get (cons root (cadr entry)) ordo-crew--failed-starts
                                        0 nil #'equal)
                             2)))
          (throw 'done nil))))))

(defun ordo-crew--wake-waits (root &optional minutes)
  "ROOT's queued wakes that have waited MINUTES or longer, as (MEMBER . MINUTES).
MINUTES defaults to `ordo-crew-stall-minutes'."
  (let ((root (ordo-crew--normal-root root)) waits)
    (dolist (e ordo-crew--wake-queue)
      (let ((waited (/ (float-time (time-subtract nil (nth 2 e))) 60)))
        (when (and (equal (car e) root) (>= waited (or minutes ordo-crew-stall-minutes)))
          (push (cons (cadr e) (round waited)) waits))))
    (nreverse waits)))

;;; The pool: assignment and the slot session

(defvar ordo-crew--assigning nil
  "Non-nil while `ordo-crew--assign' runs or a slot question is written.
Assignment writes to the queue, and every write runs
`ordo-crew-changed-hook', which calls assignment again.")

(defun ordo-crew--slot-p (member root)
  "Non-nil when MEMBER is a pool slot of ROOT's crew.
It has a slot's name and ROOT has a pool.  Without a pool a member may
have a name of that form, and is a member like any other."
  (and (ordo-crew-slot-name-p member) (ordo-crew--pool root) t))

(defun ordo-crew--slot-note (root id text)
  "Write TEXT on item ID in ROOT's queue for the worker that has it next.
This is what a message to a pool slot becomes.  The session that works
ID, when one runs, is also given TEXT, by `ordo-crew--pool-on-change'.
See `ordo-crew-queue-record-pool'.  Never signals."
  (condition-case err
      (ordo-crew-queue-record-pool root id nil text)
    (error (message "ordo-crew: note on %s not written: %s" id (error-message-string err)))))

(defun ordo-crew--slot-tell (root id text)
  "Give TEXT to the running slot session of ROOT's crew that works item ID.
A session that works another item gets nothing, and no session is
started.  TEXT is steered into a running turn, because a slot's session
ends with the turn in which its item closes, and a cancel or a lead's
note has to arrive before that.  Never signals."
  (when-let* ((session (seq-find (lambda (session)
                                   (equal (plist-get (ordo-crew--get session :spec) :item) id))
                                 (ordo-crew--member-sessions root))))
    (condition-case err
        (ordo-crew--deliver session text t)
      (error (message "ordo-crew: %s not told about %s: %s"
                      (ordo-crew--get session :member) id (error-message-string err))))))

(defun ordo-crew--session-item (member root)
  "Return the id of the one item MEMBER's running session in ROOT works, or nil.
Only a pool slot's session has one.  The crew tools refuse such a
session a write on any other item; see `ordo-crew-rpc-own-item-function'."
  (when-let* ((session (ordo-crew-member-session member root)))
    (plist-get (ordo-crew--get session :spec) :item)))

(defun ordo-crew--slot-question (member items)
  "Return the open item in ITEMS that keeps slot MEMBER out of assignment.
It carries MEMBER in its POOL_SLOT property; see `ordo-crew--park-slot'.
The mark is in the queue, so it survives a restart of Emacs."
  (seq-find (lambda (item)
              (and (equal (plist-get item :pool-slot) member)
                   (member (plist-get item :state) ordo-crew--open-states)))
            items))

(defun ordo-crew--slot-git (directory &rest args)
  "Run git ARGS in DIRECTORY; return nil when it worked, else why it did not."
  (with-temp-buffer
    (let ((code (condition-case err
                    (let ((default-directory (file-name-as-directory directory)))
                      (apply #'process-file "git" nil t nil args))
                  (error (insert (error-message-string err)) nil))))
      (unless (eql code 0)
        (format "`git %s` failed: %s" (string-join args " ")
                (ordo-crew--clean-line (buffer-string)))))))

(defun ordo-crew--park-slot (root spec why &optional item)
  "Take the slot SPEC describes out of ROOT's assignment, because of WHY.
Creates an item from `pool', parked on the human, that names the slot
and its directory.  Nothing in the directory is changed.  The slot is
out while that item is open; see `ordo-crew--slot-question'.  ITEM,
when non-nil, is the waiting item the directory could not be prepared
for: its id is kept in POOL_ITEM, and no slot is given that item while
the question is open, so one item that cannot be checked out takes one
slot out and leaves the others working.  Does nothing when the slot is
out already."
  (let ((member (ordo-crew-member-name (plist-get spec :name) root))
        (directory (abbreviate-file-name (plist-get spec :directory)))
        (ordo-crew--assigning t))
    (unless (ordo-crew--slot-question member (ordo-crew-queue-list root))
      (let ((id (ordo-crew-queue-create
                 root "pool" :owner "human"
                 :title (format "Slot %s gets no work: check %s" (plist-get spec :name) directory)
                 :brief (format "Slot %s works in %s.  %s." member directory why))))
        (ordo-crew-queue-record-pool
         root id `(("POOL_SLOT" . ,member)
                   ("POOL_ITEM" . ,(and item (plist-get item :id)))))
        (ordo-crew-queue-park root "human" id
                              (ordo-crew--slot-question-text member why directory))
        id))))

(defun ordo-crew--slot-question-text (member why directory)
  "The question that keeps slot MEMBER out of assignment because of WHY.
DIRECTORY is the slot's."
  (format "Slot %s gets no new item: %s. Its directory is %s, and ordo changed \
nothing in it. Put it right, then answer here. Any answer makes ordo look at the \
directory again: a clean one gets work, and anything else brings this question back. \
\(1) It is put right, look again"
          member why directory))

(defun ordo-crew--slot-spec (member root)
  "Return the spec of slot MEMBER of ROOT's pool, or nil."
  (seq-find (lambda (spec)
              (equal (ordo-crew-member-name (plist-get spec :name) root) member))
            (ordo-crew--slot-specs root)))

(defun ordo-crew--slot-dirt (directory)
  "Return why the tree in DIRECTORY is not clean, or nil when it is clean.
A tree is dirty when `git status --porcelain' prints anything, which
includes an untracked file.  A status that fails is not clean either:
nothing is checked out after a status ordo could not read."
  (with-temp-buffer
    (let ((code (ignore-errors
                  (let ((default-directory (file-name-as-directory directory)))
                    (process-file "git" nil t nil "status" "--porcelain")))))
      (cond ((not (eql code 0))
             "`git status` failed in its directory, so ordo cannot tell that it is clean")
            ((> (buffer-size) 0) "its directory has uncommitted or untracked files")))))

(defun ordo-crew--slot-branch (directory)
  "Return the branch checked out in DIRECTORY, or nil on a detached HEAD."
  (ordo-crew--git-out directory "symbolic-ref" "--short" "-q" "HEAD"))

(defun ordo-crew--slot-open-item (member items)
  "Return the first PENDING or ACTIVE item in ITEMS that slot MEMBER owns, or nil."
  (seq-find (lambda (item)
              (and (equal (plist-get item :owner) member)
                   (member (plist-get item :state) '("PENDING" "ACTIVE"))))
            items))

(defun ordo-crew--free-slot-directory (spec &optional keep)
  "Leave the directory of the slot SPEC describes on a detached HEAD.
Only a clean one: a dirty tree is left as it is; see
`ordo-crew--slot-dirt'.  Detached, the directory holds no branch, so
another slot can check out the branch the last job was on.  KEEP
non-nil skips the detach and only looks: the slot owns an open item,
and `ordo-crew--assign-slot' puts the directory where that item needs
it.  Returns nil when the directory is clean and, without KEEP,
detached, else why it is not."
  (let ((directory (plist-get spec :directory)))
    (or (ordo-crew--slot-dirt directory)
        (unless keep
          (when-let* ((why (ordo-crew--slot-git directory "checkout" "--detach")))
            (format "its directory could not be detached: %s" why))))))

(defun ordo-crew--settle-slot (member root)
  "Look at the directory of slot MEMBER of ROOT's pool now its session is gone.
While the slot owns a PENDING or ACTIVE item the directory is left
alone, because that item resumes there.  Otherwise a clean directory is
detached, and a dirty one is left as it is and takes the slot out of
assignment with a parked question; see `ordo-crew--free-slot-directory'
and `ordo-crew--park-slot'.  Until this the package ran git in the gate
and in the queue's base checks only."
  (when-let* ((spec (ordo-crew--slot-spec member root))
              ((not (ordo-crew-member-session member root))))
    (let ((items (ordo-crew-queue-list root)))
      (unless (or (ordo-crew--slot-open-item member items)
                  (ordo-crew--slot-question member items))
        (when-let* ((why (ordo-crew--free-slot-directory spec)))
          (ordo-crew--park-slot root spec why))))))

(defun ordo-crew--slot-answered (root id)
  "Act on the human's answer to item ID in ROOT when it is a slot's question.
The slot's directory is looked at again.  A clean one is detached and the
question closes, which returns the slot to assignment.  Anything else
parks the question again, with what is wrong now.  While the slot owns
a PENDING or ACTIVE item the directory is not detached: it may be on
that item's branch, and assignment prepares it for the item."
  (when-let* ((item (ignore-errors (ordo-crew-queue-get root id)))
              (member (plist-get item :pool-slot))
              ((member (plist-get item :state) '("PENDING" "ACTIVE"))))
    (let* ((spec (ordo-crew--slot-spec member root))
           (why (and spec (ordo-crew--free-slot-directory
                           spec (ordo-crew--slot-open-item
                                 member (ordo-crew-queue-list root)))))
           (ordo-crew--assigning t))
      (if why
          (ordo-crew-queue-park
           root "human" id
           (ordo-crew--slot-question-text
            member why (abbreviate-file-name (plist-get spec :directory))))
        (ordo-crew-queue-done root "human" id
                              "the directory is clean, so the slot takes work again")))))

(defun ordo-crew--prepare-slot (spec item &optional resume)
  "Put the clean directory of the slot SPEC describes where ITEM needs it.
A waiting `review' or `fix' item gets its branch checked out, which no
other slot holds because an idle slot is detached.  A waiting item of
any other kind gets a detached HEAD at the item's base.  A claim is
refused when HEAD does not descend from the item's base, and the
directory was left at the last job's commit.  RESUME non-nil means the
slot already owns ITEM and goes on with it: whatever its kind, it gets
its branch when it records one, else its base.  Returns nil when the
directory is ready, else why it is not."
  (let ((directory (plist-get spec :directory))
        (id (plist-get item :id))
        (kind (plist-get item :kind))
        (branch (plist-get item :branch))
        (base (plist-get item :base)))
    (cond
     ((if resume
          (not (ordo-crew--blank-p branch))
        (member kind '("review" "fix")))
      (if (ordo-crew--blank-p branch)
          (format "item %s (%s) records no branch to check out" id kind)
        (when-let* ((why (ordo-crew--slot-git directory "checkout" branch "--")))
          (format "the directory could not be prepared for item %s (%s): %s" id kind why))))
     ((ordo-crew--blank-p base)
      (format "item %s (%s) records no base to start from" id kind))
     (t
      (when-let* ((why (ordo-crew--slot-git directory "checkout" "--detach" base)))
        (format "the directory could not be prepared for item %s (%s): %s" id kind why))))))

(defun ordo-crew--held-branches (root member)
  "Return the branches the slot directories of ROOT other than MEMBER's hold.
A directory holds the branch it has checked out.  Every other slot
counts, with or without a session: a builder hands its
branch to the pool while its session still runs, and a slot that is out
of assignment with a dirty tree keeps its branch too.  Git refuses to
check a branch out in two worktrees, so an item for such a branch waits
until that directory is detached; see `ordo-crew--assign-slot'."
  (delq nil
        (mapcar (lambda (spec)
                  (and (not (equal (ordo-crew-member-name (plist-get spec :name) root) member))
                       (ordo-crew--slot-branch (plist-get spec :directory))))
                (ordo-crew--slot-specs root))))

(defun ordo-crew--start-slot (root spec item)
  "Start the session of the slot SPEC describes for ITEM in ROOT's crew.
The backend, the model and the brief are those of ITEM's kind, and the
directory and the Claude settings are the slot's.  The session works
ITEM alone, and is expected to act on it, so the stuck warning covers a
slot that leaves its item untouched; see `ordo-crew--maybe-end-slot'
and `ordo-crew--unacted'.  Returns the session."
  (let* ((name (plist-get item :kind))
         (kind (ordo-crew-kind root name))
         (backend (plist-get kind :backend))
         (session
          (ordo-crew--start-member
           root name
           :name (plist-get spec :name)
           :directory (plist-get spec :directory)
           :brief (ordo-crew-kind-brief root name)
           :socket (unless (ordo-crew--provider-p backend) (ordo-crew--server-socket))
           :fresh-at-context (seq-some (lambda (profile)
                                         (and (plist-get (cdr profile) :pool)
                                              (plist-get (cdr profile) :fresh-at-context)))
                                       (ordo-crew--profiles-for-root root))
           :claude-settings (plist-get spec :claude-settings)
           :backend backend
           :model (plist-get kind :model)
           :item (plist-get item :id))))
    (when session
      (ordo-crew--put session :expected (list (list (plist-get item :id)))))
    session))

(defun ordo-crew--resume-slot (root spec member own)
  "Start a session for slot MEMBER of ROOT, described by SPEC, to go on with OWN.
OWN is an open item the slot owns.  The session starts at once when the
directory is on OWN's recorded branch.  Otherwise a clean directory is
prepared first: OWN's branch when it records one, else its base; see
`ordo-crew--prepare-slot'.  While another slot's directory holds that
branch, OWN waits and nothing is parked.  A tree that is dirty and not
on OWN's branch is left as it is and takes the slot out of assignment
with a parked question, and so does a directory that cannot be
prepared.  Returns the session, or nil."
  (let* ((directory (plist-get spec :directory))
         (branch (plist-get own :branch))
         (recorded (not (ordo-crew--blank-p branch)))
         (on-branch (and recorded (equal (ordo-crew--slot-branch directory) branch)))
         (dirt (and (not on-branch) (ordo-crew--slot-dirt directory))))
    (cond
     (on-branch (ordo-crew--start-slot root spec own))
     (dirt
      (ordo-crew--park-slot
       root spec (format "%s, and it is not on the branch of item %s, which the slot \
owns and has to go on with" dirt (plist-get own :id)))
      nil)
     ((and recorded (member branch (ordo-crew--held-branches root member))) nil)
     (t (if-let* ((why (ordo-crew--prepare-slot spec own t)))
            (progn (ordo-crew--park-slot root spec why) nil)
          (ordo-crew--start-slot root spec own))))))

(defun ordo-crew--assign-slot (root spec)
  "Start a session for the slot SPEC describes in ROOT's crew, if it is due one.
See `ordo-crew--assign' for the order.  Returns the session, or nil."
  (let ((member (ordo-crew-member-name (plist-get spec :name) root)))
    (when (and (not (ordo-crew-member-session member root))
               (ordo-crew--room-p root)
               ;; Two sessions that never finished a turn: only the
               ;; human starts it again; see `ordo-crew-wake'.
               (< (alist-get (cons root member) ordo-crew--failed-starts 0 nil #'equal) 2))
      (let* ((items (ordo-crew-queue-list root))
             (kinds (ordo-crew-kind-names root))
             (questions (seq-filter (lambda (item)
                                      (and (plist-get item :pool-slot)
                                           (member (plist-get item :state)
                                                   ordo-crew--open-states)))
                                    items)))
        (unless (ordo-crew--slot-question member items)
          ;; An item of a kind the crew dropped is never started: it is
          ;; parked on the human by `ordo-crew--park-undeclared'.
          (if-let* ((own (seq-find (lambda (item)
                                     (and (equal (plist-get item :owner) member)
                                          (member (plist-get item :state) '("PENDING" "ACTIVE"))
                                          (member (plist-get item :kind) kinds)))
                                   items)))
              (ordo-crew--resume-slot root spec member own)
            (let* ((held (ordo-crew--held-branches root member))
                   (waiting (seq-filter
                             (lambda (item)
                               (and (ordo-crew-waiting-pool-item-p item)
                                    (member (plist-get item :kind) kinds)
                                    (not (and (member (plist-get item :kind) '("review" "fix"))
                                              (member (plist-get item :branch) held)))
                                    (not (seq-find (lambda (q)
                                                     (equal (plist-get q :pool-item)
                                                            (plist-get item :id)))
                                                   questions))))
                             items))
                   ;; Work already built goes first, so it reaches the
                   ;; gate before a backlog of new work is started.
                   (next (or (seq-find (lambda (item)
                                         (member (plist-get item :kind) '("review" "fix")))
                                       waiting)
                             (car waiting))))
              (when next
                (let ((dirt (ordo-crew--slot-dirt (plist-get spec :directory))))
                  (if-let* ((why (or dirt (ordo-crew--prepare-slot spec next))))
                      (progn
                        ;; A dirty tree is the slot's own trouble, so
                        ;; another slot may take the item.
                        (ordo-crew--park-slot root spec why (and (not dirt) next))
                        nil)
                    (ordo-crew-queue-assign root (plist-get next :id) member)
                    (ordo-crew--start-slot root spec next)))))))))))

(defun ordo-crew--assign (root)
  "Give each free slot of ROOT's started pool an item and a session.
A slot is free when it has no session and no open question keeps it out
of assignment.  It first gets a session for the oldest PENDING or ACTIVE
pool item it already owns: one the human decided, or one whose session
died.  Otherwise it takes the oldest waiting `review' or `fix' item, or
when there is none the oldest waiting pool item of any kind, so work
already built is not queued behind new work: its directory is
prepared for the item's kind (see `ordo-crew--prepare-slot'), the item
becomes the slot's, and a session starts for it.  When the directory is
dirty or cannot be prepared, the item stays waiting and the slot leaves
assignment with a parked question; see `ordo-crew--park-slot'.  A
`review' or `fix' item whose branch another slot's directory still has
checked out is passed over until that directory is detached.  An item
the slot resumes has its directory prepared by `ordo-crew--resume-slot'.
Before any of this, a pool item whose kind the crew no longer declares
is parked on the human; see `ordo-crew--park-undeclared'.  The
profile's :max-awake holds, by `ordo-crew--room-p'.  Called at the watch
tick, after a queue change and when a slot's session ends.  Returns the
sessions started.  Never signals."
  (let ((root (ordo-crew--normal-root root)) started)
    (when (and (member root ordo-crew--pools) (not ordo-crew--assigning))
      (let ((ordo-crew--assigning t))
        (ordo-crew--park-undeclared root)
        (dolist (spec (ordo-crew--slot-specs root))
          (condition-case err
              (when-let* ((session (ordo-crew--assign-slot root spec)))
                (push session started))
            (error (message "ordo-crew: no work given to %s: %s"
                            (plist-get spec :name) (error-message-string err)))))))
    (when (member root ordo-crew--pools)
      (condition-case err
          (ordo-crew--note-idle root)
        (error (message "ordo-crew: idle not noted: %s" (error-message-string err)))))
    (when started (ordo-crew--session-changed root))
    (nreverse started)))

(defun ordo-crew--slot-item-open-p (session)
  "Non-nil while the item of slot SESSION is still its open work.
The item is PENDING or ACTIVE and the slot owns it.  An item it closed,
handed off or parked is not, and neither is one somebody cancelled."
  (let* ((root (ordo-crew--get session :root))
         (id (plist-get (ordo-crew--get session :spec) :item))
         (item (ignore-errors (ordo-crew-queue-get root id))))
    (and item
         (equal (plist-get item :owner) (ordo-crew--get session :member))
         (member (plist-get item :state) '("PENDING" "ACTIVE")))))

(defun ordo-crew--maybe-end-slot (session)
  "End SESSION when it is a pool slot's and its one item is no longer its work.
Also when its context passed the limit and it was asked to checkpoint
\(see `ordo-crew--context-check'): the session ends in the middle of the
item, and assignment resumes the item in a new one.  A slot's session
therefore works exactly one item and starts it with an empty context.
Not while something blocks the end; see `ordo-crew--refresh-blocker'.
Returns non-nil when it ended."
  (when-let* ((id (plist-get (ordo-crew--get session :spec) :item))
              ((ordo-crew--live-p session))
              ((or (ordo-crew--get session :refresh)
                   (not (ordo-crew--slot-item-open-p session))))
              ((not (ordo-crew--refresh-blocker session))))
    (ordo-crew--record-usage session id)
    (ordo-session-end session)
    t))

(defun ordo-crew--slot-intro (member root spec)
  "Return the first prompt for slot MEMBER of ROOT's crew, started from SPEC.
It carries the identity, the brief of the item's kind, the pool protocol
and the one item with its brief, its checkpoint and its log.  The log
holds the notes, and what ordo wrote for the worker; see
`ordo-crew--slot-note'."
  (let* ((id (plist-get spec :item))
         (item (ordo-crew-queue-get root id))
         (active (equal (plist-get item :state) "ACTIVE"))
         (field (lambda (label key)
                  (if (ordo-crew--blank-p (plist-get item key)) ""
                    (format "\n%s: %s" label (plist-get item key)))))
         ;; What a session spent and what it was allowed are not for the
         ;; next worker.
         (log (seq-remove (lambda (line)
                            (string-match-p
                             "\\`\\[[^]]+\\] \\(?:usage: \\|permission for \\)" line))
                          (plist-get item :log))))
    (concat
     (format "You are %s, a pool worker in this project's crew.  Your crew identity is %s; \
the crew_* tools act as you.  This session works one item, %s, a %s job.\n\n"
             member member id (plist-get spec :role))
     (ordo-crew--text (or (plist-get spec :brief) ""))
     "\n\n" (ordo-crew--text ordo-crew--pool-protocol)
     (format "\n\nYour item is %s: %s.  It is %s: %s"
             id (plist-get item :title) (plist-get item :state)
             (if active
                 "it is already yours, so continue it without crew_claim."
               "claim it with crew_claim before you work on it."))
     (funcall field "Ref" :ref)
     (funcall field "Branch" :branch)
     (funcall field "Base" :base)
     (ordo-crew--nudge-body id (plist-get item :brief))
     (if (ordo-crew--blank-p (plist-get item :checkpoint)) ""
       (concat "\n\nCheckpoint: " (plist-get item :checkpoint)))
     (if log
         (concat "\n\nIts log, oldest first:\n" (mapconcat (lambda (line) (concat "- " line)) log "\n"))
       ""))))

(defun ordo-crew--slot-ended (member root)
  "Slot MEMBER of ROOT's crew has no session any more.
Its directory is settled first (see `ordo-crew--settle-slot'), then
assignment gives it its next item.  Called when its session ends or
fails.  Never signals."
  (condition-case err
      (ordo-crew--settle-slot member root)
    (error (message "ordo-crew: directory of %s not checked: %s"
                    member (error-message-string err))))
  (ordo-crew--assign root))

;;; Items whose owner left the crew

(defun ordo-crew--dropped-p (root item)
  "Non-nil when ITEM's owner is nobody in ROOT's crew any more.
The owner is neither `human', `pool' nor a member or slot of any profile
for ROOT.  The gate's own items, owned by `gate', are left to the gate."
  (not (member (plist-get item :owner)
               (append '("pool" "gate") (ordo-crew-members root)))))

(defun ordo-crew--dropped-answers (root)
  "The answers to a dropped item's question: ROOT's kinds, then `cancel'."
  (append (ordo-crew-kind-names root) '("cancel")))

(defun ordo-crew--undeclared-p (root item)
  "Non-nil when ITEM is a pool item of a kind ROOT's crew no longer declares.
Only an item that waits for the pool or that a slot owns: any other
owner's item is not the pool's to start."
  (and (ordo-crew-pool-item-p item)
       (or (equal (plist-get item :owner) "pool")
           (ordo-crew--slot-p (plist-get item :owner) root))
       (not (member (plist-get item :kind) (ordo-crew-kind-names root)))))

(defun ordo-crew--park-dropped (root item)
  "Park ITEM of ROOT's queue on the human, who chooses its kind or cancels it.
ITEM is open, and either its owner left the crew or its kind is no
longer one of the crew's; see `ordo-crew--dropped-p' and
`ordo-crew--undeclared-p'.  ordo does not guess a kind.  The numbered
answers are `ordo-crew--dropped-answers', and
`ordo-crew--dropped-answered' acts on the one chosen."
  (ordo-crew-queue-park-dropped
   root (plist-get item :id)
   (format "%s Choose the kind of job it becomes for the pool, or cancel it. %s"
           (if (ordo-crew--dropped-p root item)
               (format "%s owns this item and is no longer a member of this crew, which \
now has a pool."
                       (plist-get item :owner))
             (format "This item's kind is %s, which is no longer a kind of this crew."
                     (plist-get item :kind)))
           (string-join (seq-map-indexed (lambda (answer n) (format "(%d) %s" (1+ n) answer))
                                         (ordo-crew--dropped-answers root))
                        "; "))))

(defun ordo-crew--park-items (root items)
  "Park each of ITEMS of ROOT on the human with `ordo-crew--park-dropped'.
Returns the ids parked.  Never signals."
  (let (parked)
    (dolist (item items)
      (condition-case err
          (progn (ordo-crew--park-dropped root item)
                 (push (plist-get item :id) parked))
        (error (message "ordo-crew: %s not parked on you: %s"
                        (plist-get item :id) (error-message-string err)))))
    (nreverse parked)))

(defun ordo-crew--park-dropped-items (root)
  "Park on the human each PENDING or ACTIVE item of ROOT whose owner left the crew.
A PARKED item already waits on the human, so it is left alone, which
also means a second call parks nothing again.  Its answer is handled by
`ordo-crew--dropped-answered'.  A root without a pool parks nothing: its
answers are kinds, and it has none.  Returns the ids parked.  Never
signals."
  (ordo-crew--park-items
   root (seq-filter (lambda (item)
                      (and (member (plist-get item :state) '("PENDING" "ACTIVE"))
                           (ordo-crew--dropped-p root item)))
                    (and (ordo-crew--pool root) (ordo-crew-queue-list root)))))

(defun ordo-crew--park-undeclared (root)
  "Park on the human each open pool item of ROOT whose kind the crew dropped.
A waiting item, and a PENDING or ACTIVE one a slot owns; see
`ordo-crew--undeclared-p'.  No session can be started for such an item,
because its kind names the brief, the backend and the model.  An item a
running session still works is left until that session ends.  A PARKED
item is left alone, so a second call parks nothing again.  The answer
is handled by `ordo-crew--dropped-answered'.  Returns the ids parked.
Never signals."
  (ordo-crew--park-items
   root (seq-filter (lambda (item)
                      (and (member (plist-get item :state) '("PENDING" "ACTIVE"))
                           (ordo-crew--undeclared-p root item)
                           (not (equal (ordo-crew--session-item (plist-get item :owner) root)
                                       (plist-get item :id)))))
                    (ordo-crew-queue-list root))))

(defun ordo-crew--dropped-answer (root question decision)
  "Return the answer DECISION names for a dropped item of ROOT, or nil.
The answers are `ordo-crew--dropped-answers'.  DECISION is an answer's
name, or one of the options of QUESTION as the decision prompt offers
them (`ordo-crew--options'), such as \"2 — review\".  Anything else is
no answer."
  (let ((text (string-trim (or decision "")))
        (options (ordo-crew--options (or question ""))))
    (seq-find (lambda (answer)
                (or (equal text answer)
                    (and (member text options)
                         (string-suffix-p (concat " — " answer) text))))
              (ordo-crew--dropped-answers root))))

(defun ordo-crew--dropped-answered (root id)
  "Act on the human's decision on item ID in ROOT when the pool parked it.
The item's owner left the crew, or its kind is no longer one of the
crew's.  A kind makes it a waiting pool item of that kind, and `cancel'
cancels it.  Any other answer parks the question again.  So does a
decision on a question its owner had parked: the item would otherwise
go back to an owner that no session serves, or to a kind that no
session can be started for."
  (when-let* ((item (ignore-errors (ordo-crew-queue-get root id)))
              ((member (plist-get item :state) '("PENDING" "ACTIVE")))
              (why (cond ((ordo-crew--dropped-p root item) 'owner)
                         ((ordo-crew--undeclared-p root item) 'kind))))
    (let ((answer (and (plist-get item :dropped-owner)
                       (ordo-crew--dropped-answer root (plist-get item :question)
                                                  (plist-get item :decision)))))
      (cond
       ((equal answer "cancel")
        ;; The owners of the items the cancel cascaded to are told, as the
        ;; `done' verb tells them.  ID's own owner has no session to tell.
        (pcase-dolist (`(,child . ,owner)
                       (ordo-crew-queue-done
                        root "human" id
                        (if (eq why 'owner)
                            (format "%s is no longer a member, and the human canceled the item"
                                    (plist-get item :owner))
                          (format "%s is no longer a kind of this crew, and the human \
canceled the item"
                                  (plist-get item :kind)))
                        t))
          (let ((text (format "Crew item %s was canceled by human. Stop work on it." child)))
            (cond ((ordo-crew--slot-p owner root) (ordo-crew--slot-note root child text))
                  ((member owner (remove "human" (ordo-crew-members root)))
                   (ordo-crew--notify owner root text t))))))
       (answer (ordo-crew-queue-to-pool root id answer))
       (t (ordo-crew--park-dropped root item))))))

(defun ordo-crew--pool-on-change (root id verb)
  "Run assignment in ROOT after VERB on item ID gave a slot something to start.
A created item may wait for the pool, and a decision returns an item to
the slot that parked it.  A decision on a slot's own question is acted
on first, and so is one on an item the pool parked for its owner or its
kind; see `ordo-crew--slot-answered' and `ordo-crew--dropped-answered'.

A line ordo wrote on ID for its worker (verb `pool': a decision, a
cancel, a landing) and a note somebody else added to it (verb `note')
are also given to the slot session that works ID, when one runs; see
`ordo-crew--slot-tell' and `ordo-crew--said'.  A slot's note on its own
item is not sent back to it."
  (when (and (memq verb '(pool note)) ordo-crew--said (ordo-crew--pool root))
    (pcase-let ((`(,actor . ,text) ordo-crew--said))
      (cond ((null actor) (ordo-crew--slot-tell root id text))
            ((not (ordo-crew--slot-p actor root))
             (ordo-crew--slot-tell
              root id (format "Note on your crew item %s by %s: %s" id actor text))))))
  (when (and (memq verb '(create decide)) (ordo-crew--pool root))
    (when (eq verb 'decide)
      (ordo-crew--slot-answered root id)
      (ordo-crew--dropped-answered root id))
    (ordo-crew--assign root)))

(add-hook 'ordo-crew-changed-hook #'ordo-crew--pool-on-change t)

;;;###autoload
(defun ordo-crew-start (root roles)
  "Start crew ROLES as ordo sessions in the directory ROOT; return the sessions.
A role whose brief, or a protocol, that cannot be read stops the start;
see `ordo-crew--start-refusal'.  Interactively, read ROOT and a
comma-separated list of ROLES."
  (interactive
   (list (read-directory-name "Crew for directory: " (ordo-crew--default-root))
         (completing-read-multiple "Roles: " (mapcar #'car ordo-crew-roles)
                                   nil t nil nil "owner,check")))
  (let ((root (ordo-crew--normal-root root)))
    (dolist (role roles)
      (unless (ordo-crew--role role) (user-error "Unknown crew role: %s" role)))
    ;; The whole list is checked before any of it starts, so a brief that
    ;; cannot be read leaves no half-started crew behind, and the refusal
    ;; saying nothing started is true.  `ordo-crew-start-profile' checks
    ;; its members the same way.
    (dolist (role roles)
      (when-let* ((refusal (ordo-crew--start-refusal
                            (ordo-crew-member-name role root) role
                            (plist-get (ordo-crew--role role) :brief))))
        (user-error "%s" refusal)))
    (let ((socket (and (seq-some (lambda (role) (not (ordo-crew--provider-p nil role))) roles)
                       (ordo-crew--server-socket))))
      (delq nil (mapcar (lambda (role) (ordo-crew--start-member root role :socket socket))
                        roles)))))

;;;###autoload
(defun ordo-crew-archive (root)
  "Move the crew at ROOT's long-closed items into its archive file.
See `ordo-crew-queue-archive'.  The crew list grouped by work still shows them."
  (interactive (list (ordo-crew--read-root "Archive crew: ")))
  (let ((n (ordo-crew-queue-archive root)))
    (when (called-interactively-p 'interactive)
      (message "Archived %d item%s" n (if (= n 1) "" "s")))
    n))

(defvar ordo-crew--last-archive nil
  "When `ordo-crew-watch-mode' last archived, or nil.")

(defun ordo-crew--archive-daily ()
  "Archive every running crew once a day.  Never signals."
  (when (and ordo-crew-archive-days
             (or (not ordo-crew--last-archive)
                 (> (float-time (time-subtract nil ordo-crew--last-archive)) 86400)))
    (setq ordo-crew--last-archive (current-time))
    (dolist (root (ordo-crew--running-roots))
      (condition-case err (ordo-crew-queue-archive root)
        (error (message "ordo-crew: archiving %s failed: %s" root (error-message-string err)))))))

;;; Stopping a crew

(defun ordo-crew--stop-blockers (root)
  "Why stopping ROOT's crew now would lose work, as a list of strings.
A member mid-turn, at a permission prompt or holding queued messages loses
them, as does a wake waiting with messages; an item still ACTIVE loses the
session that was doing it."
  (let (reasons)
    (dolist (session (ordo-crew--member-sessions root))
      (let ((name (ordo-crew--get session :member))
            (held (ordo-crew--held session)))
        (pcase (ordo-session-status session)
          ('needs-you (push (format "%s is at a permission prompt" name) reasons))
          ('working (push (format "%s is working" name) reasons)))
        (when (> held 0)
          (push (format "%s has %d queued message%s" name held (if (= held 1) "" "s")) reasons))))
    (dolist (entry ordo-crew--wake-queue)
      (when-let* (((equal (car entry) (ordo-crew--normal-root root)))
                  (n (length (cdddr entry)))
                  ((> n 0)))
        (push (format "%s has %d queued wake message%s" (cadr entry) n (if (= n 1) "" "s"))
              reasons)))
    (dolist (item (ordo-crew-queue-list root))
      (when (and (equal (plist-get item :state) "ACTIVE")
                 (not (equal (plist-get item :owner) "human")))
        (push (format "%s is ACTIVE for %s" (plist-get item :id) (plist-get item :owner)) reasons)))
    (nreverse reasons)))

;;;###autoload
(defun ordo-crew-stop (root &optional force)
  "End every member session of the crew at ROOT; return how many ended.
Refuses while stopping would lose work -- a member working, at a prompt or
holding messages, or an item still ACTIVE -- and says which.  FORCE, the
prefix argument, stops anyway.  Its sleeping members and waiting wakes
are forgotten, and its pool takes no more work.  The queue is
untouched: a restarted crew
picks up where its items say.  The ended sessions stay listed, and
searchable, like any past session."
  (interactive (list (ordo-crew--read-root "Stop crew: ") current-prefix-arg))
  (let ((blockers (ordo-crew--stop-blockers root))
        (sessions (ordo-crew--member-sessions root)))
    (when (and blockers (not force))
      (user-error "Not stopping the crew: %s (C-u to stop anyway)" (string-join blockers "; ")))
    ;; Forgotten first, so no nudge wakes a stopped crew and no ending
    ;; session admits a waiting wake.
    (let ((root (ordo-crew--normal-root root)))
      (setq ordo-crew--pools (remove root ordo-crew--pools)
            ordo-crew--sleepers (seq-remove (lambda (e) (equal (car e) root)) ordo-crew--sleepers)
            ordo-crew--wake-queue (seq-remove (lambda (e) (equal (car e) root))
                                              ordo-crew--wake-queue)
            ordo-crew--wake-expected (seq-remove (lambda (e) (equal (caar e) root))
                                                 ordo-crew--wake-expected)
            ordo-crew--failed-starts (seq-remove (lambda (e) (equal (caar e) root))
                                                 ordo-crew--failed-starts)))
    (mapc #'ordo-session-end sessions)
    (ordo-crew--session-changed (ordo-crew--normal-root root))
    (when (called-interactively-p 'interactive)
      (message "Stopped %d crew member%s" (length sessions) (if (= (length sessions) 1) "" "s")))
    (length sessions)))

(defun ordo-crew-running-members (root)
  "Return the names of the members running in ROOT's crew."
  (mapcar (lambda (session) (ordo-crew--get session :member))
          (ordo-crew--member-sessions root)))

;;;###autoload
(defun ordo-crew-end-member (member &optional root)
  "End MEMBER's session in ROOT's crew; return the session.
This is the crew's own way to end one member, so nothing has to reach
for `ordo-session-end' and wonder afterwards whether the crew still
thinks the member runs.  The crew forgets it, so `ordo-crew-start' can
start it again at once, and the items it still owns are offered to it
again.  ROOT is asked for only when it is not obvious."
  (interactive
   (let ((root (ordo-crew--read-root "End member of crew: ")))
     (list (completing-read "Member: " (ordo-crew-running-members root) nil t)
           root)))
  (let ((session (ordo-crew-member-session member root)))
    (unless session
      (user-error "%s is not running" member))
    (ordo-session-end session)
    (when (called-interactively-p 'interactive)
      (message "Ended %s" member))
    session))

;;;###autoload
(defun ordo-crew-restart-profile (name &optional force)
  "Stop the crew of profile NAME, then start it again.
For after a change members only see at startup: a brief, the MCP tool's
schema, or a member's directory.  Refuses as `ordo-crew-stop' does,
unless FORCE (the prefix argument)."
  (interactive
   (list (completing-read "Restart crew profile: " (mapcar #'car ordo-crew-profiles) nil t)
         current-prefix-arg))
  (let* ((profile (or (assoc name ordo-crew-profiles)
                      (user-error "No crew profile named %s" name)))
         (root (or (plist-get (cdr profile) :root)
                   (user-error "Crew profile %s has no :root" name))))
    (ordo-crew-stop root force)
    (ordo-crew-start-profile name)))

;;;###autoload
(defun ordo-crew-lead (name)
  "Start a lead session for crew profile NAME and show its chat buffer.
A lead session is your own chat with the crew's tools.  It turns what
you ask for into items for the pool, and reports what became of them.
Its first message is `crew/briefs/lead-protocol.md', followed by the
text of the profile's :lead-brief file when it has one.  It runs in the
profile's :root on the backend that project's sessions use, and reaches
the crew as the actor `lead' (`ordo-crew-lead-actor'), with the tools of
`ordo-crew-lead-tools' only.

The session is no member of the crew: it is not counted against the
pool's size or :max-awake, and the crew never nudges, wakes, refreshes
or ends it.  Several lead sessions may run for one profile.  A profile
whose root has no pool is refused, and so is a pool that cannot be used;
see `ordo-crew--pool-refusal'.  A :lead-brief file that cannot be read
is refused too.  Crew tools are attached when a session
is created, so a session that already runs cannot become a lead.
Returns the session."
  (interactive
   (list (completing-read
          "Lead for crew profile: "
          (or (mapcar #'car (seq-filter
                             (lambda (profile)
                               (when-let* ((root (plist-get (cdr profile) :root)))
                                 (ordo-crew--pool (ordo-crew--normal-root root))))
                             ordo-crew-profiles))
              (user-error "No crew profile has a pool"))
          nil t)))
  (let* ((profile (or (assoc name ordo-crew-profiles)
                      (user-error "No crew profile named %s" name)))
         (root (ordo-crew--normal-root
                (or (plist-get (cdr profile) :root)
                    (user-error "Crew profile %s has no :root" name)))))
    (unless (ordo-crew--pool root)
      (user-error "Crew profile %s has no pool, so it takes no lead session: a lead \
files work for a pool.  Add :pool to the profile, or give work to its members with \
`ordo-crew-new'" name))
    (when-let* ((refusal (ordo-crew--pool-refusal root)))
      (user-error "%s" refusal))
    (when (ordo-crew--unreadable ordo-crew--lead-protocol)
      (user-error "Lead not started: no readable protocol file at %s" ordo-crew--lead-protocol))
    (when-let* ((brief (ordo-crew--lead-brief root))
                ((not (and (file-regular-p brief) (file-readable-p brief)))))
      (user-error "Lead not started: no readable :lead-brief file at %s" brief))
    (let* ((backend (if (fboundp 'ordo-session-backend-for)
                        (ordo-session-backend-for root)
                      ordo-session-default-backend))
           (session (ordo-session-create (ordo-session-make-backend backend) root
                                         (format "lead: %s" name))))
      (puthash (ordo-session-id session) root ordo-crew--leads)
      ;; A session that never started is no lead, whether the socket or the
      ;; backend refused it.
      (condition-case err
          (progn
            ;; A native session's crew tools run in this Emacs
            ;; (ordo-native-tools.el).
            (setf (ordo-session-mcp-servers session)
                  (if (ordo-crew--provider-p backend)
                      ordo-session-mcp-servers
                    (append ordo-session-mcp-servers
                            (list (ordo-crew--mcp-server ordo-crew-lead-actor root
                                                         (ordo-crew--server-socket))))))
            (ordo-backend-start (ordo-session-backend session) session))
        (error (remhash (ordo-session-id session) ordo-crew--leads)
               (signal (car err) (cdr err))))
      (pop-to-buffer (ordo-chat-open session))
      session)))

;;;###autoload
(defun ordo-crew-start-profile (name)
  "Start every member of crew profile NAME that is not already running.
See `ordo-crew-profiles'.  The whole profile is checked first:
a missing directory, a missing or unreadable brief or protocol, or a
member name used twice starts nothing.  A :fresh-per-item member that
owns no PENDING or ACTIVE item is recorded asleep instead of started: it
would only sleep at its first turn end.  The lead starts first, and at
once.  Any other member that owns such an item starts through a wake,
so :max-awake holds (see `ordo-crew-wake').  A :pool that cannot be
used also starts nothing; see `ordo-crew--pool-refusal'.  In a root
with a pool, each PENDING or ACTIVE item whose owner is no longer a
member is parked on the human, who chooses the kind of pool item it
becomes or cancels it; see `ordo-crew--park-dropped-items'.  A pool starts
taking work: each slot gets a session for an item it owns or for the
oldest waiting pool item, and a slot with neither starts nothing; see
`ordo-crew--assign'.  Returns the sessions started."
  (interactive
   (list (completing-read "Crew profile: " (mapcar #'car ordo-crew-profiles) nil t)))
  (let* ((profile (or (assoc name ordo-crew-profiles)
                      (user-error "No crew profile named %s" name)))
         (root (ordo-crew--normal-root
                (or (plist-get (cdr profile) :root)
                    (user-error "Crew profile %s has no :root" name))))
         (specs (plist-get (cdr profile) :members)))
    (let ((seen nil))
      (dolist (spec specs)
        (let ((member (ordo-crew--spec-name spec))
              (dir (plist-get spec :directory))
              (brief (or (plist-get spec :brief)
                         (plist-get (ordo-crew--role (plist-get spec :role)) :brief))))
          (when (member member seen)
            (user-error "Crew profile %s names %s twice; give each a :name" name member))
          (push member seen)
          (when (and dir (not (file-directory-p dir)))
            (user-error "Crew member %s: no directory %s" member dir))
          (unless brief
            (user-error "Crew member %s: role %s has no brief" member (plist-get spec :role)))
          ;; A brief that looks like a file name but cannot be read would
          ;; otherwise be sent as the brief text itself.  The whole
          ;; profile is checked before any member starts.
          (when-let* ((refusal (ordo-crew--start-refusal
                                member (plist-get spec :role) brief)))
            (user-error "%s" refusal)))))
    (when-let* ((refusal (ordo-crew--pool-refusal root)))
      (user-error "%s" refusal))
    (when (ordo-crew--gated-p root)
      (require 'ordo-crew-gate)
      (ordo-crew-gate-config root))
    (let ((socket (and (seq-some (lambda (spec)
                                   (not (ordo-crew--provider-p (plist-get spec :backend)
                                                               (plist-get spec :role))))
                                 specs)
                       (ordo-crew--server-socket)))
          (either (lambda (spec key)
                    (if (plist-member spec key) (plist-get spec key)
                      (plist-get (cdr profile) key)))))
      (prog1
          (append
           (delq nil (mapcar
                     (lambda (spec)
                       (let ((member (ordo-crew-member-name (ordo-crew--spec-name spec) root))
                             (start (list :role (plist-get spec :role)
                                          :name (plist-get spec :name)
                                          :directory (plist-get spec :directory)
                                          :brief (plist-get spec :brief)
                                          :socket socket
                                          :fresh (funcall either spec :fresh-per-item)
                                          :fresh-at-context (funcall either spec :fresh-at-context)
                                          :claude-settings (plist-get spec :claude-settings)
                                          :backend (plist-get spec :backend)
                                          :model (plist-get spec :model))))
                         (cond
                          ((ordo-crew-member-session member root)
                           (ordo-crew--start-spec root start))
                          ((and (plist-get start :fresh)
                                (not (ordo-crew--owns-work-p member root)))
                           (ordo-crew--record-asleep root member start)
                           nil)
                          ;; Other work goes through a wake, so a restart
                          ;; of a busy crew keeps to :max-awake.
                          ((and (not (equal (plist-get start :role) "lead"))
                                (ordo-crew--owns-work-p member root))
                           (ordo-crew--record-asleep root member start)
                           (ordo-crew-wake member root))
                          (t (ordo-crew--start-spec root start)))))
                     ;; The lead first: it starts at once and counts.
                     (append (seq-filter (lambda (spec) (equal (plist-get spec :role) "lead")) specs)
                             (seq-remove (lambda (spec) (equal (plist-get spec :role) "lead")) specs))))
           ;; The pool last: the named members have their places under
           ;; :max-awake before a slot takes one.
           (when (ordo-crew--pool root)
             ;; First the items of members the profile has dropped: the
             ;; human chooses what the pool does with each.
             (ordo-crew--park-dropped-items root)
             (cl-pushnew root ordo-crew--pools :test #'equal)
             (ordo-crew--assign root)))
        (ordo-crew--session-changed root)))))

(defun ordo-crew--owner-candidates (root)
  "Return the members of ROOT's crew who can own an item, running ones first.
The first is the default, so pressing RET never picks a member with no
session.  A crew with a pool offers `pool' after its running members and
offers no slot: only `ordo-crew--assign' gives an item to a slot."
  (let* ((pool (ordo-crew--pool root))
         (members (seq-remove (lambda (m) (or (equal m "human")
                                              (and pool (ordo-crew-slot-name-p m))))
                              (ordo-crew-members root)))
         (running (seq-filter (lambda (m) (ordo-crew-member-session m root)) members)))
    (append running (and pool '("pool")) (seq-difference members running))))

(defconst ordo-crew--type-own "Type my own decision…"
  "The choice that opens a free-text prompt in place of a listed option.
A completion UI such as vertico submits the highlighted candidate on RET,
so text that matches no option was never reachable without it.")

(defun ordo-crew--last-list-start (question)
  "Return the start of the last \"(1)\" in QUESTION, or nil."
  (let ((pos 0) start)
    (while (string-match "(1)" question pos)
      (setq start (match-beginning 0) pos (match-end 0)))
    start))

(defun ordo-crew--decide-prompt (root item question options &optional evidence)
  "The text above the decision prompt for ITEM of ROOT's crew.
A header naming the item, then QUESTION filled to the frame's width.
When OPTIONS were read from QUESTION, its list is cut: the options are
the candidates below, and shown twice they made the question one block.
EVIDENCE, when non-nil, is evidence that is text rather than a file to
open, such as a refused claim's refusal; it goes under the question."
  (with-temp-buffer
    (insert (string-trim (if options
                             (substring question 0 (ordo-crew--last-list-start question))
                           question)))
    (when evidence (insert "\n\nEvidence: " evidence))
    (let ((fill-column (- (frame-width) 2)))
      (fill-region (point-min) (point-max)))
    (format "[%s] %s (%s)\n\n%s\n" (ordo-crew-project-name root)
            (plist-get item :title) (plist-get item :id) (buffer-string))))

(defun ordo-crew--options (question)
  "Return the numbered options written inline in QUESTION.
Options look like \"(1) first; (2) second\".  Only the LAST list counts:
it starts at the last \"(1)\" and runs while the numbers go up by one.
A \"(1)\" earlier in the text -- \"Decision (1) is recorded, so ...\" --
is prose, and reading it as an option recorded the wrong answer once."
  (let ((start (ordo-crew--last-list-start question)) (want 1) options)
    (when start
      (while (and (string-match
                   "(\\([0-9]+\\))[ \t]*\\(.+?\\)[ \t]*\\(?:;\\|\\. \\|(\\([0-9]+\\))\\|\\.?\\'\\)"
                   question start)
                  (= (string-to-number (match-string 1 question)) want))
        (push (format "%s — %s" (match-string 1 question) (match-string 2 question)) options)
        (setq want (1+ want)
              start (if (match-beginning 3) (1- (match-beginning 3)) (match-end 0)))))
    (nreverse options)))

;;;###autoload
(defun ordo-crew-new (root owner title brief &optional evidence kind)
  "Create an item in ROOT's crew for OWNER with TITLE, BRIEF and EVIDENCE.
KIND is the job kind of an item for `pool', which is asked for after the
owner.  Returns the new item's id."
  (interactive
   ;; The crew's root, asked for only when it is not obvious: picking a
   ;; directory by hand invites a member's worktree, which is a queue
   ;; nobody reads.
   (let* ((root (file-name-as-directory
                 (expand-file-name (ordo-crew--read-root "Crew: "))))
          (candidates (ordo-crew--owner-candidates root))
          (owner (completing-read (format "For (default %s): " (car candidates))
                                  candidates nil t nil nil (car candidates)))
          (kind (and (equal owner "pool")
                     (completing-read "Kind: " (ordo-crew-kind-names root) nil t)))
          (title (read-string "Title: "))
          (brief (read-string "Brief: "))
          (evidence (read-string "Evidence file (optional): ")))
     (list root owner title brief (unless (string-empty-p evidence) evidence) kind)))
  ;; An undeclared kind is refused before anything is written.
  (when (equal owner "pool") (ordo-crew-kind root kind))
  (let ((id (ordo-crew-queue-create root "human" :title title :brief brief
                                           :owner owner :evidence evidence :kind kind)))
    ;; Nobody is told about a waiting pool item: the create itself runs
    ;; `ordo-crew--assign'.
    (unless (equal owner "pool")
      (ordo-crew--notify owner root (ordo-crew--nudge-text root id)))
    (message "Created %s for %s" id owner)
    id))

;;;###autoload
(defun ordo-crew-decide ()
  "Answer a crew item that is parked on you.
Pick among every parked item in every project; see
`ordo-crew-decide-item'."
  (interactive)
  (let* ((parked (or (ordo-crew-parked) (user-error "Nothing is waiting on you")))
         (table (mapcar (lambda (pair)
                          (cons (format "[%s] %s (%s) — %s"
                                        (ordo-crew-project-name (car pair))
                                        (plist-get (cdr pair) :title) (plist-get (cdr pair) :id)
                                        (truncate-string-to-width
                                         (or (plist-get (cdr pair) :question) "") 80 nil nil "…"))
                                pair))
                        parked))
         (choice (if (cdr table)
                     (cdr (assoc (completing-read "Decide: " table nil t) table))
                   (cdar table))))
    (ordo-crew-decide-item (car choice) (plist-get (cdr choice) :id))))

(defun ordo-crew-decide-item (root id)
  "Answer crew item ID of the project at ROOT, which is parked on you.
Opens the item's evidence alongside, offers its numbered options, and
tells the owner.  An owner that is a pool slot is told by a note on the
item.  Nobody is told when the decision did not return the item to its
owner: the pool acts on an answer to its own question, and an owner that
left the crew would only be left expected to act."
  (let* ((item (ordo-crew-queue-get root id))
         (question (or (plist-get item :question) ""))
         (evidence (plist-get item :evidence))
         ;; The agent wrote the evidence path.  A remote one is never
         ;; opened: looking at it would open the connection, or start sudo.
         (file (and evidence (not (ordo-acp-fs-remote-p evidence root))
                    (expand-file-name evidence root))))
    (unless (equal (plist-get item :state) "PARKED")
      (user-error "%s is %s, not waiting on you" id (plist-get item :state)))
    ;; Evidence that is not a file is the text itself, and the prompt shows it.
    (when (and file (file-readable-p file))
      ;; The agent wrote the file as well, so its local variables and
      ;; its `eval:' forms are not applied.
      (display-buffer (let ((enable-local-variables nil) (enable-local-eval nil))
                        (find-file-noselect file))
                      '(nil (inhibit-same-window . t)))
      (setq evidence nil))
    (let* ((options (ordo-crew--options question))
           (shown (ordo-crew--decide-prompt root item question options evidence))
           ;; A question runs to ten lines; at the default quarter of the
           ;; frame the minibuffer cut it off or crowded out the options.
           (max-mini-window-height 0.5)
           (picked (completing-read (concat shown "Decision: ")
                                    (if options
                                        (append options (list ordo-crew--type-own))
                                      options)))
           (decision (string-trim
                      (if (equal picked ordo-crew--type-own)
                          (read-string (concat shown "Your decision: "))
                        picked))))
      (when (string-empty-p decision) (user-error "No decision given; nothing recorded"))
      (let* ((owner (ordo-crew-queue-decide root id decision))
             (now (ordo-crew-queue-get root id)))
        (cond
         ;; The hook already acted on it: a slot's question, or an item
         ;; the pool parked, which is closed, parked again or the pool's.
         ((not (and (equal (plist-get now :owner) owner)
                    (member (plist-get now :state) '("PENDING" "ACTIVE")))))
         ;; A slot is not told by name.  The session that works the item
         ;; reads the decision in its log.
         ((ordo-crew--slot-p owner root)
          (ordo-crew--slot-note root id (ordo-crew--decision-text root id decision)))
         (t (ordo-crew--expect owner root id)
            (ordo-crew--notify
             owner root (ordo-crew--decision-text root id decision))))
        (message "Decided %s" id)))))

;;;###autoload
(defun ordo-crew-open (root)
  "Open the crew queue file for the project at ROOT."
  (interactive (list (ordo-crew--read-root "Crew: ")))
  (find-file (ordo-crew-queue-file root)))

(defvar ordo-crew--parked-count 0
  "How many crew items wait on the human, as last counted.")

(declare-function ordo-crew-status-segment "ordo-crew-list")

(defun ordo-crew--mode-line-text ()
  "The health dot of every running crew, then how many items wait on you."
  (let ((dot (and (featurep 'ordo-crew-list) (ordo-crew-status-segment))))
    (concat (if dot (concat " " dot) "")
            (if (> ordo-crew--parked-count 0)
                (format " crew:%d" ordo-crew--parked-count)
              ""))))

(defconst ordo-crew--mode-line
  '(:eval (ordo-crew--mode-line-text))
  "The mode-line construct `ordo-crew-mode-line-mode' adds.")

(defun ordo-crew--refresh-count (&rest _)
  "Recount parked items and redraw mode lines."
  (setq ordo-crew--parked-count (length (ordo-crew-parked)))
  (force-mode-line-update t))

;;;###autoload
(define-minor-mode ordo-crew-mode-line-mode
  "Show in the mode line each crew's health dot and how many items wait on you.
The dot needs `ordo-crew-list' loaded; see `ordo-crew-health'."
  :global t
  :group 'ordo-crew
  (if ordo-crew-mode-line-mode
      (progn
        (unless (listp global-mode-string)
          (setq global-mode-string (list global-mode-string)))
        (add-to-list 'global-mode-string ordo-crew--mode-line t)
        (add-hook 'ordo-crew-changed-hook #'ordo-crew--refresh-count)
        (ordo-crew--refresh-count))
    (setq global-mode-string (delete ordo-crew--mode-line global-mode-string))
    (remove-hook 'ordo-crew-changed-hook #'ordo-crew--refresh-count)))

(setq ordo-crew-queue-workdir-function #'ordo-crew--member-directory
      ordo-crew-rpc-members-function #'ordo-crew-members
      ordo-crew-rpc-kinds-function #'ordo-crew-kind-names
      ordo-crew-rpc-own-item-function #'ordo-crew--session-item
      ordo-crew-rpc-notify-function #'ordo-crew--notify
      ordo-crew-rpc-closed-function #'ordo-crew--item-closed
      ordo-crew-rpc-heard-function #'ordo-crew--heard
      ordo-crew-rpc-expect-function #'ordo-crew--expect)

(provide 'ordo-crew)
;;; ordo-crew.el ends here
