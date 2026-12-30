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
gate, but two different :check values are refused."
  :type '(alist :key-type string :value-type plist)
  :group 'ordo-crew)

(defun ordo-crew--profiles-for-root (root)
  "Return every profile (NAME . PLIST) whose root is ROOT."
  (let ((root (ordo-crew--normal-root root)))
    (seq-filter (lambda (profile)
                  (when-let* ((r (plist-get (cdr profile) :root)))
                    (equal (ordo-crew--normal-root r) root)))
                ordo-crew-profiles)))

(defun ordo-crew--gated-p (root)
  "Non-nil when any profile for ROOT has a non-nil :check."
  (seq-some (lambda (profile) (plist-get (cdr profile) :check))
            (ordo-crew--profiles-for-root root)))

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

(defun ordo-crew-session-identity (session)
  "Return (MEMBER . ROOT) for SESSION's crew member, or nil.
They are what `ordo crew-mcp' gets as CREW_AGENT and CREW_PROJECT; a
native member's crew tools act as them (see ordo-native-tools.el)."
  (when-let* ((member (ordo-crew--get session :member)))
    (cons member (ordo-crew--get session :root))))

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
from `ordo-crew-roles'."
  (cons "human"
        (if-let* ((profiles (ordo-crew--profiles-for-root root)))
            (delete-dups
             (mapcar (lambda (spec) (ordo-crew-member-name (ordo-crew--spec-name spec) root))
                     (mapcan (lambda (profile) (copy-sequence (plist-get (cdr profile) :members)))
                             profiles)))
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
                          (plist-get (cdr profile) :members)))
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

(defun ordo-crew--unreadable (text)
  "Return TEXT when it is a file name that cannot be read, else nil.
Plain text is not an absolute file name, so a brief written out in the
config is left alone."
  (when (and (stringp text)
             (file-name-absolute-p text)
             (not (file-readable-p (expand-file-name text))))
    text))

(defun ordo-crew--start-refusal (member role brief)
  "Return why MEMBER with ROLE cannot start on BRIEF, or nil when it can.
A brief or protocol written as an absolute file name that cannot be
read would reach the member as the path itself, because
`ordo-crew--text' hands back what it could not read: the member would
have a file name where its instructions should be, and would either
stop and guess or work with none.  So the start is refused, and nothing
is started.  A brief that is plain text is not a path, and starts as it
always did."
  (cl-loop for (what . text) in (list (cons "brief" brief)
                                      (cons "protocol" ordo-crew-protocol))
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
    (ordo-session-send session (ordo-crew--intro (plist-get spec :role)
                                               (ordo-crew--get session :member)
                                               (ordo-crew--get session :root)
                                               (plist-get spec :brief)))))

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
It sleeps when it has nothing to do (see `ordo-crew--maybe-sleep'), is
refreshed when due, or is asked to checkpoint when its context is past
its limit (see `ordo-crew--context-check'); otherwise its held nudges are
delivered.  A refresh carries the held nudges into the new session, so
new work starts in a fresh context rather than at the end of the old one."
  (ordo-crew--count-turn session)
  (unless (or (ordo-crew--maybe-sleep session)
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
A sleeping member's expectation waits for the session its wake starts."
  (if-let* ((session (ordo-crew-member-session member root)))
      (ordo-crew--put session :expected
                     (cons (cons id nil) (assoc-delete-all id (ordo-crew--get session :expected))))
    (when (ordo-crew--asleep member root)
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

(defun ordo-crew--ensure-rule-review (root &optional time)
  "Give ROOT's lead its rule-review item for the ISO week of TIME (default now).
Returns the item's id, or nil when no lead member of ROOT's crew is
running or asleep.  The request id is the week, so a second call in the
same week finds the item it made instead of creating another; see
`ordo-crew-queue-find-request'."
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
delivers nudges held by an idle member whose turn end was missed."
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
        (error (message "ordo-crew: waking %s: %s" root (error-message-string err)))))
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
`ordo-crew-wake'.  URGENT is as for `ordo-crew--deliver'."
  (if-let* ((session (ordo-crew-member-session member root)))
      (ordo-crew--deliver session text urgent)
    (ordo-crew-wake member root (list text))))

;;; Session events

(defun ordo-crew--session-changed (root)
  "Run `ordo-crew-session-changed-hook' with ROOT.  Never signals."
  (condition-case nil
      (run-hook-with-args 'ordo-crew-session-changed-hook root)
    (error nil)))

(defvar ordo-crew--restarting nil
  "Non-nil while a member's session ends only to start again at once.
Its place under :max-awake is its own, so no waiting wake is admitted.")

(defun ordo-crew--on-event (session event entry)
  "Hook function: follow member SESSION through EVENT with ENTRY.
The first `idle' ends startup and sends the intro; each later one ends a
turn.  An urgent nudge held at a permission prompt is steered in once
the turn runs again.  Every entry added or changed is activity, a user
entry is input submitted, and an answered permission is logged."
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
                        (ordo-crew--admit root)))
             (ordo-crew--session-changed root))
            ('ended
             (remhash (ordo-session-id session) ordo-crew--members)
             (setf (alist-get (ordo-session-id session) ordo-crew--limit-nudged
                              nil 'remove #'equal)
                   nil)
             (unless ordo-crew--restarting (ordo-crew--admit root))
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
    (when (and (plist-get spec :fresh)
               (not (ordo-crew-member-session member root)))
      (when (zerop (or (ordo-crew--get session :turns) 0))
        (cl-incf (alist-get (cons root member) ordo-crew--failed-starts 0 nil #'equal)))
      (ordo-crew--record-asleep root member spec)
      (ordo-crew--session-changed root))))

(defun ordo-crew--running-roots ()
  "Return the roots of every crew with a running member, most recent first.
A crew whose members are all asleep still runs."
  (delete-dups (append (mapcar (lambda (session) (ordo-crew--get session :root))
                               (ordo-crew--member-sessions))
                       (mapcar #'car ordo-crew--sleepers))))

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
                                        fresh-at-context claude-settings backend model)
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
`ordo-crew--write-claude-settings'.  Nudges a failed session of the member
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
                            member role (or brief (plist-get (ordo-crew--role role) :brief)))))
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
                                   :backend backend-arg :model model)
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
                             "\n" (if ordo-crew-protocol
                                      (ordo-crew--text ordo-crew-protocol)
                                    "")))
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
due and the next turn end tries again.
Returns the new session, or nil."
  (when-let* (((ordo-crew--get session :refresh))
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
               (or (plist-get spec :brief) (plist-get (ordo-crew--role role) :brief)))))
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
until NOW is `human', which also clears the count.  Returns the new
session, or nil."
  (let* ((root (ordo-crew--normal-root root))
         (entry (ordo-crew--asleep member root))
         (queued (ordo-crew--queued member root))
         (texts (append (cdddr queued) texts))
         (key (cons root member)))
    (when (eq now 'human)
      (setf (alist-get key ordo-crew--failed-starts nil t #'equal) nil))
    (cond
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
are forgotten.  The queue is untouched: a restarted crew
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
      (setq ordo-crew--sleepers (seq-remove (lambda (e) (equal (car e) root)) ordo-crew--sleepers)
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
(defun ordo-crew-start-profile (name)
  "Start every member of crew profile NAME that is not already running.
See `ordo-crew-profiles'.  The whole profile is checked first:
a missing directory, a missing or unreadable brief or protocol, or a
member name used twice starts nothing.  A :fresh-per-item member that
owns no PENDING or ACTIVE item is recorded asleep instead of started: it
would only sleep at its first turn end.  The lead starts first, and at
once.  Any other member that owns such an item starts through a wake,
so :max-awake holds (see `ordo-crew-wake').  Returns the sessions
started."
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
        (ordo-crew--session-changed root)))))

(defun ordo-crew--owner-candidates (root)
  "Return the members of ROOT's crew who can own an item, running ones first.
The first is the default, so pressing RET never picks a member with no
session."
  (let* ((members (remove "human" (ordo-crew-members root)))
         (running (seq-filter (lambda (m) (ordo-crew-member-session m root)) members)))
    (append running (seq-difference members running))))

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
(defun ordo-crew-new (root owner title brief &optional evidence)
  "Create an item in ROOT's crew for OWNER with TITLE, BRIEF and EVIDENCE.
Returns the new item's id."
  (interactive
   ;; The crew's root, asked for only when it is not obvious: picking a
   ;; directory by hand invites a member's worktree, which is a queue
   ;; nobody reads.
   (let* ((root (file-name-as-directory
                 (expand-file-name (ordo-crew--read-root "Crew: "))))
          (candidates (ordo-crew--owner-candidates root))
          (owner (completing-read (format "For (default %s): " (car candidates))
                                  candidates nil t nil nil (car candidates)))
          (title (read-string "Title: "))
          (brief (read-string "Brief: "))
          (evidence (read-string "Evidence file (optional): ")))
     (list root owner title brief (unless (string-empty-p evidence) evidence))))
  (let ((id (ordo-crew-queue-create root "human" :title title :brief brief
                                           :owner owner :evidence evidence)))
    (ordo-crew--notify owner root (ordo-crew--nudge-text root id))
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
tells the owner."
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
      (let ((owner (ordo-crew-queue-decide root id decision)))
        (ordo-crew--expect owner root id)
        (ordo-crew--notify
         owner root (ordo-crew--decision-text root id decision))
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
      ordo-crew-rpc-notify-function #'ordo-crew--notify
      ordo-crew-rpc-closed-function #'ordo-crew--item-closed
      ordo-crew-rpc-heard-function #'ordo-crew--heard
      ordo-crew-rpc-expect-function #'ordo-crew--expect)

(provide 'ordo-crew)
;;; ordo-crew.el ends here
