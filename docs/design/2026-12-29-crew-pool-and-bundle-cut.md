# The crew pool: generic workers, a lead protocol and larger bundles

Status: proposed, 2026-12-29.

## Intent

The Pearl crew produces checked work faster than the gate can test it. The
full check takes about 8 minutes (411 seconds on 2026-12-28). On that day the
gate cut 6 bundles, each of 1 or 2 branches, and ran the full check for each
one. The gate cuts a bundle once the crew has been quiet for 10 minutes, and a
crew with three lanes is quiet after almost every item.

The crew is also laid out as fixed roles: a lead, and an owner and a checker
per lane. A member can only do the work its role names, so a checker idles
while builds wait. Scott talks to one session, and that session relays to the
lead, which is a second conversation about the same thing.

This design makes three changes to ordo:

1. A profile can declare a **pool** of interchangeable worker slots. Any
   worker takes any kind of job.
2. The session Scott is talking to can act as the **lead** by following a lead
   protocol. A pool crew has no lead member.
3. The gate cuts a bundle on **size or age**, so several items share one
   check, and it runs a project command when a check reaches a verdict so the
   project can report the result per item.

Jira stays outside ordo. A Jira issue key travels in the item's existing `ref`
field, and the project's own commands write to Jira.

## Scope

1. `ordo-crew*.el`, `crew/briefs/`, `docs/crew-design.md`, the README and the
   crew tests.
2. Both backends. A pool worker is an ordinary crew session.
3. Named members and the `lead` role keep working in a profile without
   `:pool`. The cut rule changes for every crew that has a gate, with or
   without a pool.

## Non-goals

- A Jira client in ordo. ordo never reads or writes a ticket system.
- Pearl's profile change, Pearl's Jira reporting command and Pearl's tst
  deploy. They are Pearl's own change package, outlined under "What a project
  adds".
- A model that runs or judges the bundle check. The check stays a command.
- Changing the check's bisect, cache, approval, landing or push behavior.
- Integrating mantle with the queue. Mantle is the development agent in
  `~/projects/work/mantle` that keeps its own ledger. A mantle session that
  Scott chats with can be marked as a lead like any other session.
- Removing named members or the `lead` role from the code. That is a later
  deletion, once no profile uses them.
- Detecting that two jobs will touch the same files. A merge conflict in the
  bundle is handed back, as it is today.
- Rewriting the dated designs of 2026-12-09 and 2026-12-20. AGENTS.md forbids
  it. Where this design differs from them, this design is the later record.

## The design

### The pool

A profile gains two keys.

| Key | Meaning |
|---|---|
| `:pool` | A plist: `:size` (the number of worker slots), `:directory` (a format string taking the slot number, one worktree per slot) and optionally `:claude-settings` |
| `:kinds` | A list of job kinds. Each kind has a name, a `:brief` file, a `:backend` and a `:model` |

The slots are members named `w-1` to `w-N`. ordo ships four kinds with briefs
under `crew/briefs/kinds/`: `build`, `review`, `fix` and `rules`. A profile
can replace a shipped kind's brief, backend or model, each key on its own,
and can add kinds of its own, which is how a pool takes work that is neither a build nor a review. A
kind carries its own backend and model because Pearl runs builds on Opus and
checks on Sonnet today, and one model for every job would raise the cost of
reviews or lower the quality of builds.

A **pool item** is an item that carries a `KIND` property naming one of the
profile's kinds. It is **waiting** while it is PENDING and its owner is
`pool`. Assignment changes its owner to a slot, and it remains a pool item.

**Assignment is done by code.** When a slot has no session, ordo starts one
for it in this order:

1. an open (PENDING or ACTIVE) pool item the slot already owns, which covers
   an item that returned from a decision by the human and an item whose
   session died;
2. otherwise the oldest waiting pool item, whose owner ordo sets to the slot.

The session starts in the slot's directory with the kind's backend, model and
brief. It ends when its item closes, is handed off or is parked, by the
existing fresh-per-item and sleep code. A session therefore works exactly one
item and starts it with an empty context. This is a property of the pool and
has no setting.

Slots are outside the existing nudge, wake and refresh paths. ordo never
wakes a slot by name and never delivers a message to a slot because of its
name. A message that today goes to a member (a decision by the human, a
cancel, a landing, a note from a lead) is written as a note on the item, and
a worker reads its item's notes when its session starts. When a slot session
is running and the message is about the item that session is working, ordo
also delivers it to that session, which is how a cancel or a lead's note
reaches a job in progress. A session never receives a message about another
item.

A slot session's crew tools act on its own item only. A call that would
claim, close, hand off, park, checkpoint or note any other item is refused,
even when the slot owns that item, so a session cannot go on to a second
item. The fresh-per-item restart, which starts the same member again with
the same backend and model, does not run for a slot. The slot's session ends
and assignment starts the next one. A `:fresh-at-context` restart in the
middle of an item is a session end like any other, and rule 1 resumes the
item.

The pool size is the cap on running workers. `:max-awake`, when a profile also
sets it lower, still applies to the root as a whole.

**Slot directories.** When a slot's session ends and the slot still owns an
open item, ordo leaves the directory alone, since rule 1 resumes that item
there. When the slot owns no open item, ordo looks at the directory. A tree
is dirty when `git status --porcelain` prints anything, which includes
untracked files. If the tree is clean, ordo runs `git checkout --detach`
there, so the branch is free for another slot. If the tree is dirty, ordo
changes nothing in it, takes the slot out of assignment and creates an item
from `pool`, parked on the human, that names the directory. When the human
answers it, ordo checks the tree again. A clean tree returns the slot to
assignment, and a dirty one parks the question again. Until now the package
ran git in the gate and in the queue's base checks. Detaching a slot
directory is new, and crew-design says so. The kind briefs tell a worker to
commit before it closes, hands off or parks.

**Preparing a directory for an item.** A claim is refused when the worker's
HEAD does not descend from the item's base, and a slot directory is left at
the previous job's commit. So when assignment gives a waiting item to a slot,
ordo first puts the slot's clean directory where the kind needs it: for
`review` and `fix`, the item's branch checked out, which is free because
every idle slot is detached; for `build` and any other kind, a detached HEAD
at the item's base. A reviewer can therefore commit a test that proves a
finding onto the branch. When that git command fails, the item stays waiting and the slot leaves
assignment with a parked question, as for a dirty tree. A slot that resumes
an open item it already owns starts at once when its directory is on the
item's recorded branch. Otherwise, when the tree is clean, ordo prepares it:
the item's branch when it has one, else its base. A dirty tree that is not on
the item's branch takes the slot out of assignment with a parked question.
A parked item does not hold its slot's directory, so the slot can take other
work while the human decides, and the builder's brief tells it to record its
branch on the item before it parks.

A branch counts as held when any other slot directory has it checked out,
whether or not that slot has a session. An item whose branch is held stays
waiting without a question.

ordo refuses to start a pool whose slot directory is not a git worktree of
its own, separate from the crew's root, and a pool with a kind named like a
member role.

A pool item whose kind the profile no longer declares is parked on the human
with the profile's kinds and `cancel` as answers, as R18 does for an item
whose owner was dropped.

**The pool protocol.** `crew/briefs/protocol.md` tells a member to reach
others by `role@project`. A slot's session gets
`crew/briefs/pool-protocol.md` in its place, which says to hand work to
`pool` with a kind, and that an item which is already ACTIVE when the
session starts is the session's own to continue without a claim.

**A pool with and without a gate.** The `review` brief follows the rule for
named checkers: in a crew with a gate the reviewer also gets the rule to read
the change and leave the whole check to the gate, and in a crew without one
the reviewer runs the tests itself.

**One pool per root.** The pool, its slots and its kinds belong to the root.
ordo refuses to start a profile when any profile for the same root has a
member whose name has the form of a slot name, or a kind whose brief cannot
be read.

**Filing by hand.** `M-x ordo-crew-new` offers `pool` as an owner and then
asks for a kind. It does not offer slot names.

### Moving work between kinds

`crew_create` and `crew_handoff` accept `pool` as the owner or the target,
with a required `kind` argument. A kind that the profile does not declare is
refused, and the refusal lists the declared kinds. A slot name such as `w-2`
is refused as an owner or a target, and the refusal says to use `pool` with a
kind. Only assignment gives an item to a slot.

The flow for one piece of work:

1. A lead files a `build` item on the pool.
2. The builder hands off to the pool with kind `review`.
3. The reviewer closes the item DONE with a `sha`, or hands it to the pool
   with kind `fix`.
4. The fixer hands it to the pool with kind `review` again.

Review happens before the bundle check. The gate only ever checks reviewed
work. A review always runs in a session that did not build or fix the branch,
because every session works one item.

A gate hand-back (a failed check, a named culprit, a merge conflict or a
bundle the human rejected) for a pool item creates a waiting pool item of kind
`fix`, with the ref, branch, base and brief text the gate writes today. The
gate sends no nudge for it, since no session is waiting to hear.

A hand-off to `fix` over the limit is refused, and the worker parks the item
with `crew_park`, which is today's mechanism. The gate's own hand-back over
the limit parks directly.

`ordo-crew-max-returns` counts items by owner today, and a pool item's owner
changes with every assignment. For pool items the thing counted becomes the
`fix` items of the branch. The rest of today's rule is kept: the count covers
only items created since the human last decided on the branch, and the
comparison against the setting is the one the code makes today. A hand-off or
hand-back over the limit parks the item on the human, and the human's decision
starts the count again.

### Readiness

An item is ready for the gate when it is DONE with a `sha` on its branch that
is not yet on trunk, and either its `KIND` is `review` or its owner's profile
role is `check`. The second half is today's rule and keeps crews without a
pool working.

### The lead protocol

`M-x ordo-crew-lead` starts a new ordo session for a chosen profile that has
a pool, and is refused for a profile without one. The session is created with
the crew's MCP server entry, as a member's session is, with the actor `lead`,
and its first message is `crew/briefs/lead-protocol.md`. Crew tools are
attached when a session is created or loaded, so a session that is already
running cannot become a lead. The session is then a lead. It is Scott's own chat, it is not a member, and it
does not count against the pool size. Several sessions can be leads for one
profile at the same time. Every lead session writes to the queue as the actor
`lead`, a reserved name like `gate`.

A lead session's crew tools are `crew_list`, `crew_show`, `crew_create` and
`crew_note`. The crew's MCP server lists only those four to the actor `lead`
and refuses a call to any other, so a lead cannot claim, close, park or hand
off an item. `crew_note` today allows only the owner or the human, and it
gains the actor `lead` for pool items, which is how Scott steers a job through
his chat. A lead can create items owned by
`pool` only. When a lead needs a decision, it asks Scott in the chat.

`crew_list` gains an optional `ref` argument. With it, the tool returns every
item with that ref, open or closed, so a lead can report what happened to a
unit of work after its items closed. It reads the queue file only, so an item
that the archive has removed after `ordo-crew-archive-days` is not returned.

The lead protocol tells the session how to turn a request into jobs. The
judgment it asks for has these criteria:

- **File one `build` item per unit of work.** A unit is one ticket, or one
  request from Scott that has no ticket. Every unit gets a ref: the ticket
  key, or a short name the lead chooses for work without a ticket.
- **Split a unit into two items only when** each part changes a different area
  of the code and each part could merge and pass the check without the other.
  Example of a split: a ticket that adds an API endpoint and separately fixes
  an unrelated report query. Example of no split: a ticket that adds a column
  and the screen that shows it, since the screen fails without the column.
  The parts of a split share the ref, and the lead passes
  `allow_duplicate_ref` for the second part and names the other part in both
  briefs.
- **Before filing, call `crew_list` with the ref.** When the ref already has
  an open item and the new item is not the second part of a split, the lead
  tells Scott and does not file it.
- **Ask Scott in the chat** about any request the lead cannot turn into a
  brief that states what done looks like. Example: "make order entry faster"
  with no measure or target gets a question. "Order entry save takes 4
  seconds, bring it under 1" is filed.

A pool crew has no lead member. The weekly rule review item, which today goes
to the member with role `lead`, is filed as a waiting pool item of kind
`rules` when the profile has a pool and no lead member. The `rules` brief
carries the WEEKLY rule that `lead.md` carries today.

### When the gate cuts a bundle

`ordo-crew-gate-quiet-minutes` is deleted. The gate cuts a bundle when it is
configured, no bundle is open for the root, at least one item is ready, and
any one of these holds:

| Condition | Setting | Default |
|---|---|---|
| The number of ready items has reached the bundle size | `ordo-crew-gate-bundle-size` | 4 |
| The oldest ready item has been ready for the maximum wait | `ordo-crew-gate-max-wait-minutes` | 30 |
| No item in the root is PENDING or ACTIVE | none | |
| The human ran `M-x ordo-crew-gate` | none | |

The third condition is the stalled crew: nothing is being worked and nothing
is waiting to be worked, so a longer wait would add no item to the bundle.
Age is measured from the smallest
`GATE_READY_AT` among the ready items. The conditions are evaluated on the
existing watch tick. Items that become ready while a bundle is open wait for
the next bundle, as they do today.

### Reporting a verdict: `:after-check`

A profile gains one key.

| Key | Meaning |
|---|---|
| `:after-check` | A command, as a list of program and arguments, that ordo starts each time the gate reaches a verdict about items |

ordo appends two arguments: the verdict and the directory of the check run
that produced it. The second argument is an empty string when no run produced
the verdict: a `pass` or `fail` answered from the cache, a pass from
`:check-ignore`, and every `conflict` and `rejected`. ordo never passes a
path that does not exist. The verdict is one of:

- `pass`: the bundle passed and is waiting for approval. The items are all the
  bundle's items.
- `fail`: one item was handed back as the culprit. The items are that one
  item.
- `conflict`: one item was handed back because it did not merge. The items are
  that one item.
- `rejected`: the human rejected the bundle, from the approval question or
  from any park that offers reject (a check that could not run, a failure
  with no branch to blame, items that fail only together, a lost run). The
  items are all the items the reject hands back.

The command's environment carries `ORDO_GATE_BUNDLE` (the bundle id) and
`ORDO_GATE_ITEMS`, one item per line, each line the item id, a tab and the
ref. `:after-merge` gets the same two variables, and its arguments do not
change. A ref is free text and can contain spaces. The gate already writes an item's id as the ref of a hand-back when the
original had none, so the project's command decides which refs are its ticket
keys and ignores the others.

The same item can get `pass` more than once, when trunk moved after approval
and the gate checked the bundle again. The project's command must tolerate
that.

The command is not run for a check that could not run (exit 125, 126 or 127)
or for a failure the gate could not attribute to one item. Those park on the
human today and still do. The human's answer leads to a verdict: a retry ends
in `pass`, `fail` or `conflict`, and a reject gives `rejected`.

The command reports and has no part in the bundle's states. ordo starts it as
an asynchronous process in the root's gate directory and does not wait for it.
When it exits non-zero, ordo adds a note with the exit code to the bundle item
if it is open, and otherwise to each item named in `ORDO_GATE_ITEMS`. A report
that is running when Emacs exits is lost. The verdict itself is in the queue
either way.

### What a project adds

This section outlines Pearl's side so the interface above can be judged. Pearl
builds it as its own OpenSpec change package.

- Pearl's profile replaces its lanes and lead with `:pool` of size 3 and sets
  `:after-check`.
- Pearl's `:after-check` command comments the verdict on each Jira issue named
  in `ORDO_GATE_ITEMS` and sets the label `test-failed` on a culprit. Pearl's
  `:after-merge` command deploys the landed trunk to tst and sets the label
  `tst-queued`. The four Jira statuses do not change.
- Scott's one approval per green bundle lands it, and the deploy to tst
  follows from `:after-merge` with no second approval.
- Pearl's lead protocol addition tells a lead to read `PRL` issues through its
  own Jira tools and to label an issue `test-queued` when it files the item.

## Requirements

**R1.** A profile with `:pool` of size N has exactly N worker slots named
`w-1` to `w-N`, and ordo never runs more than N pool worker sessions for that
root at once.
*Case:* with size 3, `:max-awake` unset and five waiting pool items, three
sessions run and two items stay waiting.

**R2.** A pool worker session works exactly one item. The mechanism is that
ordo starts a session only for a slot that has none, for one item, and the
session ends when that item closes, is handed off or is parked.
*Case:* a slot closes item A while item B is waiting. The session that worked
A ends, and B starts in a new session.

**R3.** A `review` item is never worked by a session that built or fixed its
branch. The mechanism is R2.
*Case:* in a pool of size 1, `w-1` builds and hands off to review. The build
session ends, and the review starts in a new `w-1` session.

**R4.** `crew_create` and `crew_handoff` to `pool` require a `kind` that the
profile declares. An undeclared or missing kind is refused with the list of
declared kinds, and no item is written.

**R4a.** `crew_create` and `crew_handoff` refuse a slot name as owner or
target and write no item.

**R4b.** ordo starts no slot session except through assignment. A decision,
a cancel, a landing or a lead's note for a pool item adds a note to the item,
and is delivered to a running slot session only when that session is working
that item.
*Case:* the gate lands a bundle whose review item came from `w-1`, while
`w-1` works another item. That session receives no message.
*Case:* a lead notes item A while `w-2` works A. The `w-2` session receives
the note.

**R4c.** A slot session's crew tools refuse a write on any item other than
the session's own.
*Case:* `w-2` works A and also owns C, which the human has just decided. A
`crew_claim` or `crew_done` on C from that session is refused, and C starts
in a new session when A's ends.

**R5.** A session starts with the brief, backend and model of its item's
kind.
*Case:* a profile sets `review` to Sonnet and `build` to Opus. A slot that ran
a build on Opus and is next assigned a review starts that session on Sonnet.

**R6.** An item is ready for the gate under the rule in "Readiness". An item
closed DONE by a `build` or `fix` worker is not ready.
*Case:* a `fix` worker calls `crew_done` with a sha. The item gets no
`GATE_READY` property.

**R7.** A gate hand-back for a pool item creates a waiting pool item of kind
`fix` with the ref, branch and base the gate writes today, and sends no nudge.

**R8.** For pool items, the return limit counts the `fix` items of the
branch.
*Case:* a branch reaches the limit through three different slots. The next
hand-off to `fix` parks on the human, where today's count by owner would have
let it through.
*Case:* the human decides the parked item. The next hand-off to `fix` is
created.

**R9.** A free slot resumes an open item it owns before it takes a waiting
item.
*Case:* `w-2` parked item C and its session ended. The human decides C while
D is waiting and older. `w-2` starts C, and D goes to another free slot or
waits.

**R10.** When a slot's session ends and the slot owns no open item, a clean
slot directory is left on a detached HEAD, and a dirty one is left untouched,
takes the slot out of assignment and parks a question on the human. When the
slot still owns an open item, ordo does not touch the directory and the slot
stays in assignment.
*Case:* a build session dies with uncommitted files while its item is ACTIVE
and its directory is on the branch recorded on the item. No file changes, and
`w-1` starts a new session for the same item.
*Case:* the same death before the builder recorded a branch. No file changes,
and the slot leaves assignment with a parked question.
*Case:* a worker closes its item and leaves an untracked file. No file
changes, `w-1` gets no new item, and the human has a parked question naming
the directory.

**R11.** A lead session has only `crew_list`, `crew_show`, `crew_create` and
`crew_note`, its `crew_create` is refused for any owner other than `pool`, its
`crew_note` is accepted on pool items, and its items record `lead` as `from`.
The mechanism is the tool list the crew's MCP server gives the actor `lead`,
its refusal of any other call from that actor, and the owner check in
`crew_create`.

**R12.** A lead session is never counted as a pool worker.
*Case:* with size 3 and two lead sessions open, three worker sessions still
run.

**R13.** `crew_list` with a `ref` returns the open and closed items with that
ref. Without it, the tool returns what it returns today.

**R14.** The gate cuts a bundle exactly under the conditions in "When the gate
cuts a bundle", for every crew with a gate.
*Case:* three items are ready, the oldest for 12 minutes, and another item is
ACTIVE. No bundle is cut.
*Case:* a fourth item becomes ready. A bundle of four is cut on the next tick.
*Case:* one item has been ready for 30 minutes while another is ACTIVE. A
bundle of one is cut.
*Case:* two items are ready, the oldest for 3 minutes, and no item is PENDING
or ACTIVE. A bundle of two is cut.

**R15.** `:after-check` is started once per verdict with the arguments and
environment in "Reporting a verdict", and is not started for a check that
could not run or for an unattributed failure.
*Case:* a bundle of four fails, the bisect names one item, and the remaining
three pass on the re-check. The command runs twice: once with `fail` and the
one culprit, once with `pass` and the three.
*Case:* the human rejects a passed bundle of two. The command runs with
`rejected` and both items.
*Case:* a check exits 125 and the human rejects the bundle. The command runs
once, with `rejected`.

**R16.** A non-zero exit from `:after-check` changes no `GATE_STATE` and adds
a note with the exit code to the open bundle item, or to each named item when
the bundle has closed.

**R17.** `:after-merge` receives `ORDO_GATE_BUNDLE` and `ORDO_GATE_ITEMS` and
the same arguments as today.

**R18.** At the start of a crew whose profile has a pool, an open item whose owner is neither `human`, `pool`
nor a member of the profile is parked on the human with a question whose
answers are the profile's kinds and `cancel`. Choosing a kind makes it a
waiting pool item of that kind.

**R19.** A profile without `:pool`, `:kinds` and `:after-check` behaves as it
does today in every respect except the cut rule in R14.

## Existing records

- **Queue items owned by named members.** Unaffected by the ordo change. A
  profile that keeps its members keeps their items. When a profile drops a
  member that still owns an open item, R18 parks that item on the human, who
  chooses its kind. ordo does not guess a kind.
- **Items already marked ready.** An item that carries `GATE_READY` and has
  not landed stays ready. The cut selects on that property, which the old
  readiness rule wrote, so no item waiting at the upgrade is lost or checked
  twice.
- **An open bundle at the upgrade.** Unaffected. The bundle's states and
  properties do not change, and the new cut rule applies only to the next
  bundle.
- **The gate's cache and run directories.** Unaffected. Cache keys are the
  check command, the trunk sha and the branch shas, and none of them change.
- **`ordo-crew-gate-quiet-minutes`.** Deleted. A saved customization of it is
  ignored without an error. A changed `defcustom` needs the human to restart
  Emacs, as AGENTS.md says. A crew with a gate and no pool, which today cuts
  after 10 quiet minutes, cuts under the new rule from then on.
- **Profile files.** No migration. The new keys are optional. An existing
  `:after-merge` command keeps its arguments and gains two environment
  variables.
- **Briefs.** `crew/briefs/lead.md`, `owner.md`, `check.md` and
  `check-gated.md` stay for crews with named members. Each rule in the new
  kind briefs and in `lead-protocol.md` gets a row in
  `crew/briefs/HISTORY.md`.
- **The lead-and-subagents trial of 2026-12-20.** Its log has no entries.
  This design supersedes the trial, and the trial is shelved. Its design and
  log files are not edited.

## Acceptance

- `bash test/run.sh` passes, with new tests for each case under R1 to R18, R4a and R4b included, in
  the gate, queue, crew and rpc suites. `gate-cut-waits-for-quiet` is replaced
  by tests of the four cut conditions, and the two other bindings of
  `ordo-crew-gate-quiet-minutes` in `test/test-ordo-crew-gate.el` are
  removed.
- A test profile with a pool of 2 takes one item from `build` through
  `review` to a passing bundle, and the recorded `:after-check` invocation
  shows `pass` and the item's `id=ref`.
- `docs/crew-design.md` and the README describe the pool, the lead protocol,
  the slot-directory rule, the cut rule and `:after-check`.

This design does not claim that check time falls by half. The figure to
compare after a week of a pool crew is the number of full checks per landed
item, taken from the gate's run directories. On 2026-12-28 it was 6 checks for
6 bundles of 1 or 2 items.

## Assumptions

Scott can reopen any of these.

- This design supersedes the trial of 2026-12-20, which is shelved (Scott,
  2026-12-29). Its design and log are left as they are.
- The stalled-crew cut exists (Scott, 2026-12-29). Without it, a single ready
  item waits the full 30 minutes while every worker is idle. With it, work
  that arrives one item at a time is checked one item at a time.
- "Progress blocked for 30 minutes" means the oldest ready item has waited 30
  minutes.
- The bundle size default is 4. It is a setting.
- The new cut rule applies to every crew with a gate, so the gate has one cut
  rule (Scott, 2026-12-29).
- "Never on the worker's own work" means never in the session that built or
  fixed the branch. A slot name can review a branch that an earlier session
  under the same name built, since the two sessions share no context.
- Review happens before the bundle check (Scott, 2026-12-29).
- A lead learns outcomes by calling `crew_list` with a ref. ordo sends a lead
  no nudges.
- The shipped kinds default to the `claude` backend, with Opus for `build`
  and `fix` and Sonnet for `review` and `rules`, following Pearl's practice
  today. A crew on another backend sets its own.
- A lead is a session started with `M-x ordo-crew-lead`. A chat that is
  already running cannot become one.
- `:after-check` is an Emacs process, and a report in flight when Emacs exits
  is lost. The upgrade, if reports go missing, is to run it as a gate run
  kind with its own state.
- Named members and a pool can exist in one profile.

## As built

Added 2026-12-29, when the work was finished. Each line says where the code
differs from the text above or adds to it.

- Assignment runs only for a root whose profile `ordo-crew-start-profile`
  started in this Emacs (`ordo-crew--pools`). `ordo-crew-stop` stops it until
  the profile is started again.
- The gate ticks for a started pool that has no session, so the stalled-crew
  cut still happens when every slot is idle.
- A slot whose session failed twice before it finished a turn gets no new
  session until the human wakes it from the crew list.
- A slot's parked question carries `POOL_SLOT`, so the slot stays out of
  assignment across a restart of Emacs. When a directory could not be prepared
  for a waiting item, the question also carries `POOL_ITEM`, and no other slot
  is given that item while the question is open.
- A `review` or `fix` item with no recorded branch, and any other item with no
  recorded base, cannot be prepared for and parks the same question. A
  `git status` that fails counts as a dirty tree.
- `crew_checkpoint` takes an optional `branch`, which is how a builder records
  its branch on the item before it parks or its session dies.
- A message to a running slot session about its own item is steered into the
  running turn, because the session ends with the turn in which its item
  closes.
- A slot session that leaves its item untouched for `ordo-crew-ack-turns`
  turns shows as stuck in the crew list.
- A pool item of an undeclared kind that a running session still works is
  parked when that session ends.
- R18 parks only PENDING and ACTIVE items. An item the dropped owner had
  already parked keeps its own question, and the kind is asked once the human
  answers that one. The parked item keeps the owner's name in `DROPPED_OWNER`.
- The answer to the dropped-owner and undeclared-kind questions is one of the
  options as the decision prompt offers it, or a kind's name or `cancel`
  alone. Any other answer parks the question again. `cancel` tells the owners
  of the open items below the canceled one. Nobody wakes the old owner.
- Items owned by `gate` are outside R18. The gate handles its own items.
- The weekly `rules` item is filed by the watch tick, so it needs
  `ordo-crew-watch-mode`. Starting the profile does not file it.
- `ordo-crew-stop` does not end lead sessions.
- Which sessions are leads is kept in memory. A lead session is a lead only in
  the Emacs that started it, and after a restart the human starts a new one
  with `M-x ordo-crew-lead`.
- `ordo-crew-lead` is also refused for a pool that cannot be used, by the same
  check that `ordo-crew-start-profile` runs.
- A kind cannot be named `lead`. A member with the role `lead` is allowed in a
  root with a pool, since it acts as `lead@project`.
- The item that the gate parks on the human when a hand-back is over the
  return limit carries no kind, so it is not a pool item.
