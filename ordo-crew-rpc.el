;;; ordo-crew-rpc.el --- The entry point for the crew MCP program -*- lexical-binding: t; -*-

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

;; `ordo-crew-mcp-dispatch' is the crew's MCP server: `ordo crew-mcp'
;; hands it each JSON-RPC line a member's agent sends, with the member
;; and project from its own environment, never from the message.

;;; Code:

(require 'json)
(require 'seq)
(require 'ordo-crew-queue)

(defvar ordo-crew-rpc-notify-function nil
  "Function called with MEMBER, ROOT and TEXT to tell a member about work.
Nil means nobody is told; items still wait in the queue.")

(defvar ordo-crew-rpc-members-function nil
  "Function called with ROOT that returns the names allowed as owners.
Nil accepts any name.")

(defvar ordo-crew-rpc-kinds-function nil
  "Function called with ROOT that returns the names of its pool's kinds.
It returns nil for a crew with no pool.  Nil means no crew has a pool.")

(defvar ordo-crew-rpc-own-item-function nil
  "Function called with ACTOR and ROOT that returns the item ACTOR is held to.
It returns the item's id for a pool slot's running session, and nil for
anybody else.  Nil means no session is held to one item.  See
`ordo-crew--rpc-check-own-item'.")

(defvar ordo-crew-rpc-closed-function nil
  "Function called with ACTOR, ROOT and ID after ACTOR closes or hands off ID.
Nil does nothing.  The session side records what the item cost and gives
the member a fresh context; see `ordo-crew--item-closed'.")

(defvar ordo-crew-rpc-heard-function nil
  "Function called with ACTOR, ROOT and ID on every request from ACTOR.
ID is the item the request names, or nil.  Hearing at all shows ACTOR's
crew tools work; naming an item shows ACTOR acted on it.  Nil does
nothing.  See `ordo-crew--heard'.")

(defvar ordo-crew-rpc-expect-function nil
  "Function called with MEMBER, ROOT and ID before MEMBER is told about ID.
Called first, so the nudge's own submission is seen as its start.  Nil
does nothing.  See `ordo-crew--expect'.")

(defun ordo-crew--rpc-call (function &rest args)
  "Call FUNCTION with ARGS when it is non-nil.  Never signals."
  (when function
    (condition-case nil (apply function args) (error nil))))


(defvar ordo-crew-nudge-max-chars 4000
  "How much of an item's brief a nudge carries.
A longer brief is cut there, and the nudge says to call crew_show for the
rest.  Carrying the brief spares the member a crew_show call per item.")

(defvar ordo-crew-handoff-format
  "\\`ITEM [^ |\n]+ | [A-Z]+ |[^\n]*\\'"
  "Regexp a hand-off summary to another member must match, or nil.
The protocol's line of fields (see `ordo-crew-protocol').  A
summary for the human is never checked: the human reads prose.")

(defun ordo-crew--rpc-check-summary (to summary)
  "Fail when SUMMARY, handed to TO, is not in `ordo-crew-handoff-format'.
The refusal shows the shape, so the agent can send it again in it."
  (when (and ordo-crew-handoff-format (stringp summary) (not (equal to "human"))
             (not (string-match-p ordo-crew-handoff-format (string-trim summary))))
    (ordo-crew--fail
     "Hand-off refused: a summary for another member is ONE line of fields, \
ITEM <id> | <DONE|HANDED|PARKED> | branch <b> | sha <s> | tests <n>p/<n>f | next: <who/what> \
\(add \"| why: ...\" if needed; put detail in `brief').  Yours began: %S.  Nothing was handed \
off; send it again in that shape"
     (truncate-string-to-width (car (split-string summary "\n")) 60 nil nil "..."))))

(defvar ordo-crew-max-returns 4
  "Times one branch may come back to the same member before the human decides.
A hand-off that would give a member a branch it has already held more
than this many times since the human last decided on it is refused, and
the member is told to park instead.  Nil never checks.  OpenBot caps bot
hand-off chains the same way; in pearl's queue 8 of 459 branches went
back to their owner 5 or more times, one 11 times (2026-11-02).  Only
the queue counts, not the archive, and only work with a branch.")


(defun ordo-crew--returns (root to branch &optional kind)
  "How often TO has held BRANCH in ROOT's queue since the human decided on it.
Each item TO owned on BRANCH counts once, by when it was created; a
decision on any item on BRANCH starts the count again from the next
minute.  With KIND, count the items of that kind on BRANCH instead and
ignore TO: a pool item's owner changes with every assignment."
  (let* ((items (seq-filter (lambda (item) (equal (plist-get item :branch) branch))
                            (ordo-crew-queue-list root)))
         (decided (car (sort (delq nil (mapcan
                                        (lambda (item)
                                          (mapcar (lambda (line)
                                                    (and (string-match-p "\\] decided by human: " line)
                                                         (ordo-crew--line-time line)))
                                                  (plist-get item :log)))
                                        items))
                             (lambda (a b) (time-less-p b a))))))
    (seq-count (lambda (item)
                 (and (if kind
                          (equal (plist-get item :kind) kind)
                        (equal (plist-get item :owner) to))
                      (let ((created (ordo-crew--line-time
                                      (or (car (plist-get item :log)) ""))))
                        (or (null decided)
                            ;; Log times are to the minute: an item from the
                            ;; decision's own minute is not counted, so the
                            ;; count errs low and never refuses wrongly.
                            (and created (time-less-p decided created))))))
               items)))

(defun ordo-crew--rpc-check-returns (root id to branch &optional kind)
  "Fail when handing ID in ROOT to TO would pass `ordo-crew-max-returns'.
BRANCH is the hand-off's branch, or nil for the item's own.  A hand-off
to the human is never checked: that is where a loop should go.  KIND is
the hand-off's kind when TO is `pool'.  For the pool the `fix' items of
the branch are counted, so only a hand-off with kind `fix' is checked."
  (when (and ordo-crew-max-returns (not (equal to "human"))
             (or (not (equal to "pool")) (equal kind "fix")))
    (let ((branch (if (ordo-crew--blank-p branch)
                      (plist-get (ordo-crew-queue-get root id) :branch)
                    branch)))
      (unless (ordo-crew--blank-p branch)
        (let* ((pool (equal to "pool"))
               (held (ordo-crew--returns root to branch (and pool kind))))
          (when (> held ordo-crew-max-returns)
            (ordo-crew--fail
             "Hand-off refused: %s has already had branch %s %d times since the human last \
decided on it (limit %d), so this work is going round in a loop.  Nothing was handed off.  \
Park item %s on the human with crew_park instead: say what keeps failing, and end the \
question with its options"
             (if pool "a fix worker" to) branch held ordo-crew-max-returns id)))))))

(defun ordo-crew--nudge-body (id body)
  "Return BODY for item ID, cut at `ordo-crew-nudge-max-chars'.
Empty when BODY is nil or blank."
  (let ((body (string-trim (or body ""))))
    (cond ((string-empty-p body) "")
          ((> (length body) ordo-crew-nudge-max-chars)
           (format "\n\n%s\n[cut at %d characters] Call crew_show with id %s for the rest."
                   (substring body 0 ordo-crew-nudge-max-chars)
                   ordo-crew-nudge-max-chars id))
          (t (concat "\n\n" body)))))

(defun ordo-crew--nudge-text (root id)
  "Return the nudge for new item ID in ROOT: its title, brief and checkpoint."
  (let* ((item (ordo-crew-queue-get root id))
         (checkpoint (plist-get item :checkpoint)))
    (concat (format "New crew item %s for you: %s." id (plist-get item :title))
            (ordo-crew--nudge-body
             id (concat (plist-get item :brief)
                        (when checkpoint (concat "\n\nCheckpoint: " checkpoint)))))))

(defun ordo-crew--decision-text (root id decision)
  "Return the nudge for DECISION on item ID in ROOT, with its question.
An item the decision returned to PENDING says so: it was never claimed,
and has to be before it is worked."
  (let ((item (ordo-crew-queue-get root id)))
    (concat (format "Decision on crew item %s: %s." id decision)
            (if (equal (plist-get item :state) "PENDING")
                "  The item is PENDING again: claim it with crew_claim before you work on it."
              "")
            (ordo-crew--nudge-body
             id (when-let* ((q (plist-get item :question)))
                  (concat "It answers: " q))))))

(defun ordo-crew--item-json (item)
  "Return ITEM, a plist, as an alist for `json-encode'."
  `((id . ,(plist-get item :id))
    (title . ,(plist-get item :title))
    (state . ,(plist-get item :state))
    (owner . ,(plist-get item :owner))
    (from . ,(plist-get item :from))
    (kind . ,(plist-get item :kind))
    (parent . ,(plist-get item :parent))
    (evidence . ,(plist-get item :evidence))
    (ref . ,(plist-get item :ref))
    (status . ,(plist-get item :status))
    (branch . ,(plist-get item :branch))
    (checkpoint . ,(plist-get item :checkpoint))
    (question . ,(plist-get item :question))
    (decision . ,(plist-get item :decision))
    (brief . ,(plist-get item :brief))
    (log . ,(vconcat (plist-get item :log)))))

(defun ordo-crew--summaries (items)
  "Return ITEMS as a vector of summaries, without brief or log.
Every item ever, with its log, ran to megabytes and broke the reply
\(2026-10-12); `show' still returns the whole item."
  (vconcat
   (mapcar (lambda (item)
             (seq-remove (lambda (pair) (memq (car pair) '(brief log evidence)))
                         (ordo-crew--item-json item)))
           items)))

(defun ordo-crew--open-summaries (items)
  "Return the open ITEMS as a vector of summaries; see `ordo-crew--summaries'."
  (ordo-crew--summaries
   (seq-filter (lambda (item)
                 (member (plist-get item :state) ordo-crew--open-states))
               items)))

(defun ordo-crew--ref-summaries (root ref)
  "Return every item in ROOT's queue file that carries REF, open or closed.
The summaries are those of `ordo-crew--summaries'.  An item the archive
has moved out of the queue file is not returned."
  (ordo-crew--summaries
   (seq-filter (lambda (item) (equal (plist-get item :ref) ref))
               (ordo-crew-queue-list root))))

(defun ordo-crew--rpc-arg (args key &optional required)
  "Return KEY from ARGS, failing when REQUIRED and blank."
  (let ((value (alist-get key args)))
    (when (and required (ordo-crew--blank-p value))
      (ordo-crew--fail "Missing argument: %s" key))
    value))

(defun ordo-crew--rpc-check-member (root name &optional kind)
  "Fail unless NAME may be given an item of KIND in ROOT.
NAME is the owner of a create or the recipient of a hand-off, and KIND
is the call's `kind' argument.  `pool' needs a kind that the crew
declares, and the refusal lists the declared kinds.  A kind is refused
for any other name.  In a crew with a pool a slot's name is refused,
because only `ordo-crew-queue-assign' gives an item to a slot.  Any
other name must be a member of the crew.  The caller writes nothing
after a failure."
  (let ((kinds (and ordo-crew-rpc-kinds-function
                    (funcall ordo-crew-rpc-kinds-function root))))
    (cond
     ((and kinds (ordo-crew-slot-name-p name))
      (ordo-crew--fail
       "%s is a pool worker, and only ordo gives an item to a worker: use pool with a kind \
\(kinds: %s).  Nothing was written"
       name (string-join kinds ", ")))
     ((equal name "pool")
      (cond
       ((null kinds)
        (ordo-crew--fail "This crew has no pool, so pool cannot be given an item.  \
Nothing was written"))
       ((not (member kind kinds))
        (ordo-crew--fail
         "An item for pool needs a `kind` that this crew declares (kinds: %s); %s.  \
Nothing was written"
         (string-join kinds ", ")
         (if (ordo-crew--blank-p kind) "this call gave none"
           (format "%s is not one of them" kind))))))
     ((not (ordo-crew--blank-p kind))
      (ordo-crew--fail
       "`kind` is only for an item given to pool, and this one is for %s.  Leave `kind` \
out, or use pool with a kind.  Nothing was written"
       name))
     (ordo-crew-rpc-members-function
      (let ((members (funcall ordo-crew-rpc-members-function root)))
        (unless (member name members)
          (ordo-crew--fail "%s is not a member of this crew (members: %s)"
                           name
                           (string-join
                            (if kinds
                                (append (seq-remove #'ordo-crew-slot-name-p members)
                                        '("pool"))
                              members)
                            ", "))))))))

(defun ordo-crew--rpc-check-lead-owner (actor owner)
  "Fail when ACTOR is a lead session and OWNER is not `pool'.
A lead files work for the pool only.  It asks the human in its chat, so
it has no use for an item owned by `human', and a named member takes
work from the crew's other members.  Called after
`ordo-crew--rpc-check-member', whose refusal of a slot's name says more."
  (when (and (equal actor ordo-crew-lead-actor) (not (equal owner "pool")))
    (ordo-crew--fail
     "A lead session creates items for `pool` only, with a `kind`, and this one is for \
%s.  Ask the human in the chat when you need a decision.  Nothing was written"
     owner)))

(defun ordo-crew--rpc-check-ref (root ref parent allow)
  "Fail when an open item in ROOT already carries REF.
Not when REF is blank, ALLOW is non-nil, or that item is PARENT: a lead
splitting its own item.  A retried call is caught by its request id; this
catches a second item for the same work, as package 29 was claimed twice
on 2026-09-28."
  (unless (or allow (ordo-crew--blank-p ref))
    (when-let* ((open (seq-find (lambda (item)
                                  (and (equal (plist-get item :ref) ref)
                                       (member (plist-get item :state) ordo-crew--open-states)
                                       (not (equal (plist-get item :id) parent))))
                                (ordo-crew-queue-list root))))
      (ordo-crew--fail
       "Item %s (%s, owned by %s) already carries ref %s; no second item was made. \
Hand off or add to that one, or pass allow_duplicate_ref if this really is separate work"
       (plist-get open :id) (plist-get open :state) (plist-get open :owner) ref))))

(defun ordo-crew--rpc-check-own-item (actor root verb id)
  "Fail when ACTOR's session works one item and VERB would write on another, ID.
A pool slot's session works the item it was started for.  A claim, a
done, a hand-off, a park, a checkpoint or a note on any other item is
refused, even when the slot owns that item, so a session cannot go on
to a second item.  Reads are never refused.  The caller writes nothing
after a failure."
  (when-let* (((member verb '("claim" "done" "handoff" "park" "checkpoint" "note")))
              (own (ordo-crew--rpc-call ordo-crew-rpc-own-item-function actor root))
              ((not (equal id own))))
    (ordo-crew--fail
     "crew_%s on %s is refused: this session works item %s and no other.  An item \
you own starts in a new session when this one ends.  Nothing was written"
     verb (if (ordo-crew--blank-p id) "no item" id) own)))

(defun ordo-crew--rpc-slot-p (root name)
  "Non-nil when NAME is a pool slot of ROOT's crew.
It has a slot's name and the crew has a pool."
  (and (ordo-crew-slot-name-p name)
       ordo-crew-rpc-kinds-function
       (funcall ordo-crew-rpc-kinds-function root)
       t))

(defun ordo-crew--rpc-notify (member root text &optional urgent id)
  "Tell MEMBER of ROOT's crew TEXT, unless MEMBER is the human, the pool or a slot.
No session is named `pool', so a waiting pool item has nobody to tell.
A slot is never told by name: what its worker has to know is written on
the item, and the session that works the item is given it from there;
see `ordo-crew--slot-tell'.  URGENT non-nil asks for the text to be steered
into a running turn.  ID, when non-nil, is the item MEMBER is expected
to act on; see `ordo-crew-rpc-expect-function'."
  (when (and ordo-crew-rpc-notify-function
             (not (member member '("human" "pool")))
             (not (ordo-crew--rpc-slot-p root member)))
    (when id
      (ordo-crew--rpc-call ordo-crew-rpc-expect-function member root id))
    (condition-case nil
        (if urgent
            (funcall ordo-crew-rpc-notify-function member root text t)
          (funcall ordo-crew-rpc-notify-function member root text))
      (error nil))))

(defun ordo-crew--rpc-dispatch (actor root verb args)
  "Run VERB with ARGS in ROOT's queue on behalf of ACTOR.
A write by a pool slot's session on an item other than its own is
refused first; see `ordo-crew--rpc-check-own-item'."
  (let ((arg (lambda (key &optional required) (ordo-crew--rpc-arg args key required))))
    (ordo-crew--rpc-check-own-item actor root verb (funcall arg 'id))
    (pcase verb
      ("mine"(ordo-crew--open-summaries (ordo-crew-queue-list root actor)))
      ("list" (let ((ref (funcall arg 'ref)))
                (if (ordo-crew--blank-p ref)
                    (ordo-crew--open-summaries (ordo-crew-queue-list root))
                  (ordo-crew--ref-summaries root ref))))
      ("show" (ordo-crew--item-json (ordo-crew-queue-get root (funcall arg 'id t))))
      ("create"
       (let ((owner (funcall arg 'owner t)) (title (funcall arg 'title t))
             (request (funcall arg 'request_id)) (kind (funcall arg 'kind)))
         (if-let* ((old (ordo-crew-queue-find-request root actor request)))
             `((id . ,old) (duplicate . t))
           (ordo-crew--rpc-check-member root owner kind)
           (ordo-crew--rpc-check-lead-owner actor owner)
           (ordo-crew--rpc-check-ref root (funcall arg 'ref) (funcall arg 'parent)
                                            (eq (funcall arg 'allow_duplicate_ref) t))
           (let ((id (ordo-crew-queue-create root actor :title title :owner owner
                                                    :brief (funcall arg 'brief)
                                                    :evidence (funcall arg 'evidence)
                                                    :ref (funcall arg 'ref)
                                                    :parent (funcall arg 'parent)
                                                    :status (funcall arg 'status)
                                                    :branch (funcall arg 'branch)
                                                    :request request
                                                    :kind kind)))
             (ordo-crew--rpc-notify owner root (ordo-crew--nudge-text root id)
                                           (eq (funcall arg 'urgent) t) id)
             `((id . ,id))))))
      ("claim" (ordo-crew-queue-claim root actor (funcall arg 'id t)) '((done . t)))
      ("note" (ordo-crew-queue-note root actor (funcall arg 'id t) (funcall arg 'text t))
              '((done . t)))
      ("handoff"
       (let ((to (funcall arg 'to t)) (request (funcall arg 'request_id))
             (kind (funcall arg 'kind)))
         (if-let* ((old (ordo-crew-queue-find-request root actor request)))
             `((id . ,old) (duplicate . t))
           (ordo-crew--rpc-check-member root to kind)
           (ordo-crew--rpc-check-summary to (funcall arg 'summary t))
           (ordo-crew--rpc-check-returns root (funcall arg 'id t) to (funcall arg 'branch) kind)
           (let* ((new (ordo-crew-queue-handoff root actor (funcall arg 'id t) to
                                                       (funcall arg 'summary t) (funcall arg 'brief)
                                                       (funcall arg 'status) (funcall arg 'branch)
                                                       request kind)))
             (ordo-crew--rpc-notify to root (ordo-crew--nudge-text root new) nil new)
             (ordo-crew--rpc-call ordo-crew-rpc-closed-function actor root (funcall arg 'id t))
             `((id . ,new))))))
      ("checkpoint" (ordo-crew-queue-checkpoint root actor (funcall arg 'id t)
                                                       (funcall arg 'text t)
                                                       (funcall arg 'branch))
                    '((done . t)))
      ("stage" (ordo-crew-queue-stage root actor (funcall arg 'id t) (funcall arg 'stage t)
                                             (funcall arg 'evidence t) (funcall arg 'status))
               '((done . t)))
      ("park" (ordo-crew-queue-park root actor (funcall arg 'id t) (funcall arg 'question t)
                                           (funcall arg 'evidence) (funcall arg 'status))
              '((done . t)))
      ("done"
       (let* ((id (funcall arg 'id t))
              (owner (plist-get (ordo-crew-queue-get root id) :owner))
              (cascaded (ordo-crew-queue-done root actor id (funcall arg 'reason)
                                                     (eq (funcall arg 'canceled) t)
                                                     (funcall arg 'status) (funcall arg 'branch))))
         ;; Whoever loses work they own is told: the owner, when someone else
         ;; cancelled it, and every owner of an item the cancel cascaded to.
         (dolist (lost (cons (cons id owner) cascaded))
           (unless (equal (cdr lost) actor)
             (let ((text (format "Crew item %s was canceled by %s. Stop work on it."
                                 (car lost) actor)))
               ;; A slot is not told by name.  The cancel is written on its
               ;; item, and reaches the session that works that item.
               (if (ordo-crew--rpc-slot-p root (cdr lost))
                   (ordo-crew-queue-record-pool root (car lost) nil text)
                 (ordo-crew--rpc-notify (cdr lost) root text t)))))
         (when (equal owner actor)
           (ordo-crew--rpc-call ordo-crew-rpc-closed-function actor root id))
         `((done . t) (canceled_children . ,(vconcat (mapcar #'car cascaded))))))
      (_ (ordo-crew--fail "Unknown verb: %s" verb)))))

;;; The MCP server behind `ordo crew-mcp'

(defun ordo-crew--mcp-tool (name description &optional properties required)
  "An MCP tool NAME with DESCRIPTION, PROPERTIES (a plist) and REQUIRED names."
  (list :name name :description description
        :inputSchema (list :type "object" :properties properties
                           :required (vconcat required) :additionalProperties :false)))

(defconst ordo-crew--mcp-tools
  (let ((s '(:type "string"))
        ;; A status is ONE sentence on where the work stands and whether
        ;; it worked; the crew list grouped by work shows it.
        (status '(:type "string" :description "One sentence: what state the work is in and \
whether it succeeded, e.g. 'Built and gated, merged to main; live check not reached.'"))
        (branch '(:type "string" :description "The git branch this work is on, if any."))
        (request '(:type "string" :description "Optional id for this call; repeating it \
returns the existing item instead of creating another."))
        (kind '(:type "string" :description "The kind of job, such as `build`, `review` or \
`fix`. Required when the item goes to `pool`, and refused otherwise. A kind the crew does \
not declare is refused, and the refusal lists the declared kinds.")))
    (list
     (ordo-crew--mcp-tool "crew_mine" "List your OPEN crew items (pending, active, parked), \
without brief or log; crew_show gives the whole item.")
     (ordo-crew--mcp-tool "crew_list" "List every OPEN crew item in this project, without \
brief or log; crew_show gives the whole item. With `ref`, list every item that carries that \
ref instead, open or closed, each with its state."
                         '(:ref (:type "string" :description "Optional ref of a unit of \
work, such as a ticket key. Closed items are listed too, until the archive removes them.")))
     (ordo-crew--mcp-tool "crew_show" "Show one crew item: brief, properties and log."
                         `(:id ,s) '("id"))
     (ordo-crew--mcp-tool
      "crew_create" "Create a crew item for a crew member, or for `human`. In a crew with \
a pool, create it for `pool` with a `kind`; a worker's name such as w-2 is refused."
      `(:title ,s :brief ,s :owner ,s :kind ,kind :evidence ,s :ref ,s :status ,status
               :branch ,branch
               :parent (:type "string" :description "Optional id of the item this work \
belongs to, which must be one you own or created; cancelling that item cancels this one too.")
               :request_id ,request
               :allow_duplicate_ref (:type "boolean" :description "Create it even though an \
open item already carries this ref.")
               :urgent (:type "boolean" :description "Steer the nudge into the owner's \
running turn instead of queueing it. Only for work that must change what they are doing \
now: a declined steer interrupts their turn."))
      '("title" "brief" "owner"))
     (ordo-crew--mcp-tool "crew_claim" "Claim an item you own: PENDING to ACTIVE. A \
refused claim means STOP: do not work in the tree, park the item on the human with the \
question the refusal gives you, and wait for the answer. The answer returns the item to \
PENDING, so claim it again then."
                         `(:id ,s) '("id"))
     (ordo-crew--mcp-tool "crew_note" "Append a line to an item's log."
                         `(:id ,s :text ,s) '("id" "text"))
     (ordo-crew--mcp-tool "crew_handoff" "Close your item as HANDED and open a new item for \
`to`. In a crew with a pool, hand off to `pool` with a `kind`; a worker's name such as w-2 \
is refused."
                         `(:id ,s :to ,s :kind ,kind :summary ,s :brief ,s :status ,status
                               :branch ,branch :request_id ,request)
                         '("id" "to" "summary"))
     (ordo-crew--mcp-tool "crew_checkpoint" "Record where your item stands, as one line: the \
phase reached and what is next. Replaces the last checkpoint. If your session restarts, you \
resume from it, so set one at each task boundary. Pass `branch` once your work has a \
branch, so the item records it."
                         `(:id ,s :text ,s :branch ,branch) '("id" "text"))
     (ordo-crew--mcp-tool "crew_stage" "Record that your item's work has reached a stage the \
crew tracks after it closes, such as `deployed` or `live-checked`, with the evidence. Works \
on a closed item."
                         `(:id ,s :stage ,s :evidence ,s :status ,status)
                         '("id" "stage" "evidence"))
     (ordo-crew--mcp-tool "crew_park" "Park your item on the human with a question. End the \
question with its options, written `(1) ...; (2) ...`, and keep other numbers in parentheses \
out of it. Point `evidence` at a file the human should read, or give the text itself when \
there is no file, as with a refused claim's refusal. Call it again on an item that \
is already parked to REPLACE a question the situation has made stale."
                         `(:id ,s :question ,s :evidence ,s :status ,status)
                         '("id" "question"))
     (ordo-crew--mcp-tool "crew_done" "Close your item as DONE, or CANCELED when `canceled` is \
true. The item's creator and the human may also cancel it. Cancelling also cancels every \
open item below it (by parent), and their owners are told. `reason` is the protocol's line \
of fields; a done is refused when the commit its `sha` field names, or else `branch`, does \
not descend from the item's base."
                         `(:id ,s :reason ,s :canceled (:type "boolean") :status ,status
                               :branch ,branch)
                         '("id" "reason"))))
  "The crew's MCP tools, as `json-serialize' plists.")

(defconst ordo-crew-lead-tools '("crew_list" "crew_show" "crew_create" "crew_note")
  "The crew tools a lead session has; see `ordo-crew-lead'.
A lead files work for the pool and reads the queue.  It cannot claim,
close, park or hand off an item.")

(defun ordo-crew--mcp-tools-for (actor)
  "Return the tools of `ordo-crew--mcp-tools' that ACTOR is offered.
The actor `ordo-crew-lead-actor' gets `ordo-crew-lead-tools', and any
other actor gets every tool.  The native backend builds its tool
definitions from this list as well (ordo-native-tools.el)."
  (if (equal actor ordo-crew-lead-actor)
      (seq-filter (lambda (tool) (member (plist-get tool :name) ordo-crew-lead-tools))
                  ordo-crew--mcp-tools)
    ordo-crew--mcp-tools))

(defun ordo-crew--mcp-check-lead (actor name)
  "Fail when ACTOR is a lead session and tool NAME is not one of its tools.
A lead may call only `ordo-crew-lead-tools'.  Its create is checked by
`ordo-crew--rpc-check-lead-owner' and its note by `ordo-crew-queue-note'.
The caller writes nothing after a failure."
  (when (and (equal actor ordo-crew-lead-actor)
             (not (member name ordo-crew-lead-tools)))
    (ordo-crew--fail
     "%s is refused: a lead session has only %s.  A lead cannot claim, close, park or \
hand off an item.  Nothing was written"
     name (string-join ordo-crew-lead-tools ", "))))

(defun ordo-crew--mcp-args (name arguments)
  "ARGUMENTS for tool NAME, with keys its schema lacks dropped.
The shell fills a create or hand-off's request_id before the first send."
  (let* ((schema (plist-get (seq-find (lambda (tool) (equal (plist-get tool :name) name))
                                      ordo-crew--mcp-tools)
                            :inputSchema))
         (allowed (seq-map (lambda (key) (intern (substring (symbol-name key) 1)))
                           (seq-filter #'keywordp (plist-get schema :properties))))
         (args (seq-filter (lambda (pair) (memq (car-safe pair) allowed)) arguments)))
    args))

(defun ordo-crew--mcp-call (actor root params)
  "Run tool call PARAMS for ACTOR in ROOT; return the MCP result plist.
A failure is an `isError' result, which the agent reads, not a protocol error."
  (let* ((name (alist-get 'name params))
         (outcome
          (condition-case err
              (progn
                (unless (and (stringp name) (string-prefix-p "crew_" name)
                             (seq-find (lambda (tool) (equal (plist-get tool :name) name))
                                       ordo-crew--mcp-tools))
                  (ordo-crew--fail "Unknown tool: %s" name))
                (unless (and (stringp actor) (not (string-empty-p actor)))
                  (ordo-crew--fail "No crew member: CREW_AGENT is not set"))
                (unless (and (stringp root) (file-directory-p root))
                  (ordo-crew--fail "No valid project: CREW_PROJECT is %S" root))
                (let* ((args (ordo-crew--mcp-args name (alist-get 'arguments params)))
                       (id (alist-get 'id args)))
                  (ordo-crew--mcp-check-lead actor name)
                  (ordo-crew--rpc-call ordo-crew-rpc-heard-function actor root
                                      (and (stringp id) (not (string-empty-p id)) id))
                  (cons nil (json-encode (ordo-crew--rpc-dispatch
                                          actor root (substring name 5) args)))))
            (ordo-crew-error (cons t (cadr err)))
            (error (cons t (error-message-string err))))))
    (list :content (vector (list :type "text" :text (cdr outcome)))
          :isError (if (car outcome) t :false))))

;;;###autoload
(defun ordo-crew-mcp-dispatch (line actor project)
  "Answer the JSON-RPC message LINE from crew member ACTOR of PROJECT.
Return the response as a JSON string, or nil for a notification.
`ordo crew-mcp' calls this once per line, with ACTOR and PROJECT from
its environment, never from the message."
  (let ((message (condition-case nil
                     (json-parse-string line :object-type 'alist
                                        :null-object nil :false-object nil)
                   (error 'unparsed)))
        id)
    (cl-flet ((reply (key value)
                (json-serialize (list :jsonrpc "2.0" :id (or id :null) key value)))
              (fail (code text) (list :code code :message text)))
      (cond
       ((eq message 'unparsed) (reply :error (fail -32700 "Parse error")))
       ((not (and (consp message) (seq-every-p #'consp message)))
        (reply :error (fail -32600 "A JSON-RPC message must be an object")))
       ((not (assq 'id message)) nil)
       (t
        (setq id (alist-get 'id message))
        (let ((params (alist-get 'params message)))
          (condition-case err
              (pcase (alist-get 'method message)
                ("initialize"
                 (reply :result
                        (list :protocolVersion (or (alist-get 'protocolVersion params)
                                                   "2025-06-18")
                              :capabilities '(:tools #s(hash-table))
                              :serverInfo '(:name "ordo-crew" :version "0.1.0"))))
                ("ping" (reply :result #s(hash-table)))
                ("tools/list"
                 ;; Shows the member's crew tools loaded before it calls one.
                 (when (and (stringp actor) (not (string-empty-p actor))
                            (stringp project) (file-directory-p project))
                   (ordo-crew--rpc-call ordo-crew-rpc-heard-function actor project nil))
                 (reply :result (list :tools (vconcat (ordo-crew--mcp-tools-for actor)))))
                ("tools/call" (reply :result (ordo-crew--mcp-call actor project params)))
                (method (reply :error (fail -32601 (format "Method not found: %s" method)))))
            (error (reply :error (fail -32603 (error-message-string err)))))))))))

(provide 'ordo-crew-rpc)
;;; ordo-crew-rpc.el ends here
