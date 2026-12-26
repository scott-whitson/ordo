# ordo-crew — design

> **Note, 2026-12-01.** The sections below that mention agent-shell, the
> Python MCP server or the `agent-shell-crew-` prefix describe the layer before
> the crew moved into ordo. Members are now ordo sessions, the prefix is
> `ordo-crew-`, and `ordo crew-mcp` serves the tools.

**Status:** 0.2.0. The queue, hand-offs, decisions and profiles (0.1.0), then
the health dot, stuck-member detection and recovery, the work grouping with stages,
re-parking, stop and restart, and archiving -- each run against a live crew of
eight sessions before release.
**Date:** 2026-09-30

A small crew of [agent-shell](https://github.com/xenodium/agent-shell) sessions
that share a work queue: one agent builds, another checks it, a lead can split
work up, and anything that needs a human decision is parked for you — with the
evidence attached — and answered from Emacs.

## Why this exists

Running several coding agents at once works until they need to coordinate. The
failure is always the same: work is handed from one session to another in chat,
the hand-off is lost when the conversation moves on, two sessions pick up the
same task, and a question for the human sits unseen in a buffer nobody is
looking at.

Existing tools cover half of this each:

- **Terminal orchestrators** (for example OpenRig) have the right coordination
  model — a durable queue where every piece of work has exactly one owner, is
  handed off transactionally, and can be parked on a human with evidence — but
  they run agents in tmux panes. From Emacs that means agents you cannot see,
  permission prompts you cannot answer, and state you learn about late.
- **meta-agent-shell** keeps agents in agent-shell buffers, which is the right
  place, but coordinates them with free-form messages and notes: no owners, no
  hand-off, no "waiting on the human" state.

ordo-crew is the queue model, native to agent-shell. It adds only the
queue and the few commands around it; visibility and permissions stay with
agent-shell and the packages that already do them well.

## What it is not

- Not an agent runner. Sessions are ordinary agent-shell sessions.
- Not a permission system. Permission prompts go through agent-shell (and any
  permission package you use) unchanged.
- Not a dashboard. The queue file is an Org file; Org is the view.
- No reminders, priorities, workflows, or cross-project items. A lead works
  within one project.

## Design rule: nothing personal in the package

Everything site-specific is a setting with a sensible default. The package
depends only on Emacs, and on `bash` and `jq` for the MCP program. No user
paths, hosts, repositories, theme or tab-bar assumptions. The author's own
configuration is a consumer like any other.

## Concepts

- **Crew member** — an agent-shell session named `ROLE@PROJECT`
  (`owner@my-app`). The name is the identity.
- **Role** — a brief (what this kind of member does) plus which agent-shell
  agent runs it. Defaults: `lead`, `owner`, `check`.
- **Item** — one piece of work with exactly one owner at a time.
- **The human** — the member named `human`. Items parked on `human` are
  decisions waiting for you.

## The queue file

One Org file per project in `ordo-crew-directory` (default:
`(locate-user-emacs-file "ordo-crew/")`), named after the project and a
short hash of its full path: `my-app-1a2b3c.org`, so two projects in folders
with the same name never share a queue. It lives outside the project, so
nothing is written into the repository.

**Only Emacs writes it**, and a write that fails part-way is discarded, never
saved. That covers a save that fails and a quit: the buffer goes back to what
is on disk and the caller gets the error. A save writes a temporary file beside
the queue and renames it over the old one, so a kill during the save leaves the
old queue whole. Counting parked items reads the files on disk, skipping lock
files and sync-conflict copies, so a hand edit in one queue never breaks the
others. Only a file with a PARKED heading is parsed. A sync-conflict copy holds
another machine's writes that no queue has, so the count of parked items warns
about each one once per session. Nothing else looks for them.
Agents act through the MCP tool, which calls into
Emacs, and Emacs is single-threaded — two agents cannot interleave a write.
Assumption: a project's crew runs on one machine at a time. (Syncing the
directory between machines is fine; running the same project's crew on two at
once is not supported.)

```org
#+TODO: PENDING ACTIVE PARKED | DONE HANDED CANCELED
* ACTIVE Validate the mapping against the live schema   :crew:
:PROPERTIES:
:CREW_ID:   c-0930-091233-3f2a
:OWNER:     owner@my-app
:FROM:      human
:PARENT:    c-0929-184301-9b1c
:EVIDENCE:  notes/mapping-options.md
:REF:       ISSUE-13
:BASE:       10ab4f3
:BASE_BRANCH: main
:END:
The brief: what to do, the limits, what counts as done.
** Log
- [2026-09-30 Wed 09:12] created by human for owner@my-app
- [2026-09-30 Wed 09:13] claimed by owner@my-app
```

Rules:

- **The state is the TODO keyword**, so `org-agenda` shows it: `PARKED` items
  are the ones waiting on a human.
- **One owner per item.** A hand-off closes the item as `HANDED` and creates a
  new item for the recipient, linked by `:PARENT:`. History stays linear.
- **A close closes the ancestors whose work is finished.** When an item closes
  as `DONE` or `CANCELED`, the walk goes up `:PARENT:` and closes each
  `PENDING` ancestor with no open item left anywhere below it, as `HANDED`,
  with one log line (`closed with its descendants by …`). Without it a chain
  whose children were made with `crew_create :parent`, rather than by a
  hand-off that closes its own parent, leaves the top claimable after its
  work is done, and an owner scanning its `PENDING` items can be handed
  finished work to redo. An ancestor with open work below it stays exactly
  where it is, at any depth: a hand-off's new item hangs under the item it
  closed, so the open work can be two links down. So does a parked one, whose
  question is still the human's to answer, and an `ACTIVE` one, which its
  owner claimed and closes itself. None has finished its work, and nothing
  above any of them can be finished while they are open, so the walk stops
  there, as it does at a parent the queue no longer holds. A closed ancestor
  is left alone and the walk goes on above it, since a closed child does not
  hold its parent open. A hand-off closes no ancestor: it closes its source
  and opens the new item in one write, and that item is open work. A
  `parent` that names no item in the queue is refused at the create, and so
  is one the creator neither owns nor created, unless the creator is the
  human: a child that closes can close its parent, so only whoever may close
  or cancel the parent may put an item under it.
- **Parking** sets `:QUESTION:` (a summary with numbered options inline, e.g.
  `Options: (1) … ; (2) …`) and `:EVIDENCE:`, a file to open or the text
  itself. The human's answer is logged and stored in `:DECISION:`, and the
  item returns to `ACTIVE`, or to `PENDING` when it was never claimed, so an
  item parked over a refused claim has to pass the claim again.
- **The log is append-only.** Every transition adds a timestamped line with who
  did it. Nothing is rewritten.
- `:REF:` is free text — a ticket or roadmap id — for cross-referencing.
- **An item records its exact base.** `:BASE:` is the commit and
  `:BASE_BRANCH:` the branch the work must start from, both read from the
  project root when the item is created. An item whose root is not a
  repository records neither and behaves as before. A hand-off child
  inherits its parent's base instead of reading HEAD afresh, so the checker
  is held to the same commit the owner was. `crew_claim` is refused when the
  tree of the claiming member's own directory (its profile `:directory`,
  else the root) is dirty, its HEAD does not descend from `:BASE:`, or
  `:BASE_BRANCH:` is gone, the directory is not a git repository, or it lacks the
  recorded base commit: each of those would start the work somewhere other
  than where its brief says. Descending is allowed, because another item's
  work landing moves HEAD forward and that is ordinary flow. The refusal names what disagreed and leaves the item
  `PENDING`, so it can be claimed once the workspace is back on that base. A
  member whose role is in `ordo-crew-clean-claim-roles` (default
  `("check")`) is exempt from the dirty case alone: a checker verifying
  somebody else's uncommitted work finds dirt by design, while a divergent
  HEAD or a missing branch still refuses it.

  **A refusal is an instruction, not a report.** A member reads the refusal as
  a tool result with nothing beside it, and a member that decides for itself
  works in the tree anyway: on 2026-12-07 that happened twice, and left each
  item `PENDING` with its work finished, for the queue to offer again. So the
  refusal tells the member to stop, not to work in the tree, and to park the
  item on the human with the question it carries. The question's options are
  inline -- `ordo-crew-queue-park` has no field for them, and the decision
  prompt reads them out of the text: *"(1) the workspace will be put back on
  the item's base, then re-claim; (2) cancel this item"* -- and the member
  puts the refusal in `:EVIDENCE:`, which the decision prompt shows. The
  answer returns the item to `PENDING`, so the re-claim meets the same
  check; only options the queue can carry out are offered. Every disagreement reads
  the same way, because what this changes is the refusal, never when a claim
  is refused.
- **A done has to descend from that base.** The owner commits its work on a
  branch and hands off that commit's sha, so the sha in the hand-off line is
  a real commit and the base has something to descend from; an item that
  produces no commit says `sha none` rather than inventing a value.
  `crew_done` takes its commit from that `sha` field, or from the branch it
  names, and refuses the close when the commit does not descend from
  `:BASE:` (`git merge-base --is-ancestor`). A sha the repository does not
  have is refused for the same reason. This is what turns the hand-off's
  `sha` from a claim into a promise; nothing is closed when it fails.

## The MCP tool

`bin/ordo crew-mcp`: a shell loop over `emacsclient`, speaking MCP over
stdio. Each crew session starts its own instance, attached through
agent-shell's per-session `:mcp-servers`, with its environment computed when
the session starts:

**A server that cannot start is left out, not handed over.** A member is
offered the retrieval server (`ordo-session-mcp-servers`, the `ordo mcp`
process) as well as this one. On a host with no ordo daemon that server
fails on the member's first turn, which reads as the member being stuck
with nothing to do. So each server is checked before the session is
opened: its command must be on `PATH`, and an `ORDO_SOCKET` entry names an
Emacs daemon whose socket must be there (`server-socket-dir`). What is
left out is said once per Emacs, not once per session, so a crew of six
says it once. A host that has the daemon keeps the server.

- `CREW_AGENT` — this member's identity (`owner@my-app`)
- `CREW_PROJECT` — the project root
- `CREW_EMACS_SOCKET` — the Emacs server socket to reach; unset or empty means
  emacsclient's default
- `CREW_EMACSCLIENT` — the client command, default `emacsclient`

Tools:

| Tool | Effect |
|---|---|
| `crew_mine`, `crew_list` | My open items / all open items in this project (`PENDING`, `ACTIVE`, `PARKED`), as summaries without `brief`, `log` or `evidence` |
| `crew_show(id)` | One item, open or closed: id, title, state, owner, from, parent, evidence, ref, status, branch, checkpoint, question, decision, brief, log |
| `crew_create(title, brief, owner, evidence?, ref?, status?, branch?, parent?, request_id?, allow_duplicate_ref?, urgent?)` | New item for any member, or `human` |
| `crew_claim(id)` | `PENDING → ACTIVE` |
| `crew_note(id, text)` | Append a log line |
| `crew_handoff(id, to, summary, brief, status?, branch?, request_id?)` | Close mine as `HANDED`; open a new item for `to` |
| `crew_checkpoint(id, text)` | Replace the item's one-line `:CHECKPOINT:`; logged |
| `crew_stage(id, stage, evidence, status?)` | Record that the item's work reached a stage; the owner or the human, in any state |
| `crew_park(id, question, evidence?, status?)` | `→ PARKED` on `human` |
| `crew_done(id, reason, canceled?, status?, branch?)` | `→ DONE` (owner), or `CANCELED` (owner, creator or human), cascading to open children |

**Request ids.** `crew_create` and `crew_handoff` carry a `request_id`; the
MCP program supplies a UUID when the agent gives none. The same id from the
same actor returns the first call's item, with no second nudge. On an
`emacsclient` timeout the program retries those two verbs, and the reads,
once with the same id: a call that landed but answered late (seen
2026-10-07) is found, not repeated. Other verbs are not retried.
`CREW_RPC_TIMEOUT` (seconds, default 30) sets the wait.

**One open item per ref.** `crew_create` with a `ref` that an open item
(PENDING, ACTIVE or PARKED) already carries is refused, naming that item and
its owner: a request id catches a retried call, not a second item for the
same work, and package 29 was claimed twice on 2026-09-28. A child of that
item (`parent`, a lead splitting it) and `allow_duplicate_ref` are allowed;
a hand-off closes its source before it opens the new item.

**The hand-off line.** The crew's protocol (`crew/briefs/protocol.md`, sent after
every member's brief; `ordo-crew-protocol`) makes agent-to-agent text
one line of fields: `ITEM <id> | <STATE> | branch … | sha … | tests … |
next: …`. The protocol brief states the same rule for a refused claim, and
`crew_handoff` to another member refuses a summary that is not in
that shape (`ordo-crew-handoff-format`; nil turns it off) and the
refusal shows the shape, so the agent sends it again in it. A checker in a
crew with a gate also gets `crew/briefs/check-gated.md`, appended to its
brief. A rule the tool
holds costs no prompt and survives a model that drifts; seven briefs once
carried their own copies of the protocol, and the copies drifted apart. A
summary for the human is prose and is never checked.

**A loop goes to the human.** `crew_handoff` refuses to give a member a
branch it has already held more than `ordo-crew-max-returns` (4)
times since the human last decided on that branch, and tells the sender to
park the item instead (from CopilotKit's OpenBot, which caps bot hand-off
chains with `BOT_HANDOFF_MAX_DEPTH`). In pearl's queue and archive 8 of 459
branches went back to their owner 5 or more times, `crew/215` 11 times.
Replayed against the live queue on 2026-11-02, a limit of 4 tripped on one
branch. A decision on any item on the branch starts the count again; log
times are to the minute, so items from the decision's own minute are not
counted and the count errs low. Hand-offs to the human, work without a
branch and the archive are not counted.

**Cancelling owned work.** The creator of an item (its `:FROM:`) and the
human may cancel it, not only its owner, so a lead can withdraw work it
slated. A cancel walks `:PARENT:` links and cancels every open item below,
deepest first, each logged "canceled with parent"; every owner who lost
work is told. Closed items are never touched.

**Into Emacs.** Each call becomes one `emacsclient` invocation of a single fixed
function, `ordo-crew-mcp-dispatch`, whose arguments are the JSON-RPC line and
the member and project from the MCP process environment, each passed as one
escaped string literal. Emacs parses the line, checks the tool against a
fixed table, and dispatches.

**Enforced in Emacs:**

- The actor is always `CREW_AGENT` from the MCP process environment, never a
  field in the request.
- Only an item's owner may claim, hand off, park or close it. `crew_handoff`
  works only from `ACTIVE`, and an owner closes an item as `DONE` only from
  `PENDING` or `ACTIVE`, so an owner cannot hand off or close a `PARKED` item:
  the human's answer returns it first. The creator or the human may cancel an
  item in any open state, `PARKED` included.
- `to` must be a member of this project's crew, or `human`.
- Every call is logged in the item.

**Limit, stated plainly:** this prevents mistakes, not a hostile agent. An
agent with shell access can call `emacsclient` itself — as it already can with
agent-shell today.

**Errors.** An error raised inside Emacs (unknown item, not the owner, bad
arguments) returns as an MCP tool error with a plain message, so the agent can
see why and correct itself. An unreachable Emacs, or one that does not answer
within `CREW_RPC_TIMEOUT`, returns a JSON-RPC protocol error, code -32603
"Could not reach Emacs: ...", and the session continues. A `CREW_RPC_TIMEOUT`
that is not a positive number is an error at startup.

## Sessions

`ordo-crew-roles` maps each role to a plist: `:brief` (a file or a string),
`:backend` (a name in `ordo-session-backends`, default
`ordo-session-default-backend`; the shipped roles set `"claude"`), and
optionally `:model` and `:claude-settings`. Any ACP agent that accepts MCP
servers works.

**`ordo-crew-start`** — pick a directory (a project root, or a worktree
you made) and roles. For each role it calls `agent-shell-start` with a config
from the role's maker, setting `:buffer-name` to `ROLE@PROJECT` and adding the
crew MCP server to `:mcp-servers`; then sends the role's brief as the first
prompt. Every member is a **new** session (`agent-shell-session-strategy` is
bound to `new`), never a resumed one. Nudges that arrive while a session is
starting wait until its brief has been sent. The package does not manage git:
bring your own worktree. The one exception is the gate (see "The gate"), which
writes only its own worktree, the remote trunk and `gate/*` branches.

Two things are checked before a member starts, because both used to fail
silently. **A brief or protocol written as an absolute file name that
cannot be read refuses the start** — `ordo-crew--text` hands back what it
could not read, so the member would be given the path where its
instructions should be, and either stop and guess or work with none. The
message names the member, its role and the path, and nothing is started. A
brief that is plain text is not a path and starts as it always did.
**"Already running" means a live session, not a registry entry** — the
check is `ordo-crew--live-p` through `ordo-crew-member-session`, so a
member whose session ended starts again with no restart of Emacs, and the
items it still owns are offered to it again by the intro. A session that
failed leaves its crew entry behind, and the dead sweep
(`ordo-crew--take-dead-pending`) forgets it when that member is next
started, whether or not another member of the crew is live.

**`ordo-crew-end-member`** ends one member's session and forgets it, so
nothing has to reach for `ordo-session-end` and wonder afterwards whether
the crew still thinks the member runs. `ordo-crew-stop` ends them all.

**Restart.** `ordo-crew-restart-profile` stops the crew of a profile and starts
it again, for a change members see only at startup: a brief, the MCP tool's
schema or a member's directory. It refuses as `ordo-crew-stop` does, unless
forced with the prefix argument. The crew has no code to restart or fork a
single session and adopt it again.

Project rules (build, test, conventions) come from the repository's own
`AGENTS.md`/`CLAUDE.md`, not from crew. The shipped briefs are generic.

## Nudges

When an item is created for, or handed to, a member, Emacs sends that session
the item: *"New crew item c-… for you: TITLE."*, then its brief and its
checkpoint, so the member starts without a `crew_show` call (about one per
item before, measured 2026-10-16). A brief longer than
`ordo-crew-nudge-max-chars` (4000) is cut there with "Call crew_show
with id c-… for the rest." A decision nudge carries the question it answers.

- **Busy session:** held by the crew until the turn ends, then everything
  held goes as ONE prompt ("3 crew messages arrived while you worked: …").
  Nothing is typed into a running turn. Not agent-shell's busy queue, which
  makes each nudge a turn of its own: a gate that claims every ready item at
  once spent the rest of a bundle's nudges on turns that found nothing, each
  re-reading its context. A member due a fresh session is refreshed first
  and the held nudges move across, so new work starts in a fresh context.
  The watch tick delivers nudges an idle member still holds, in case a turn
  end never reached the buffer.
- **Idle session:** the text goes at once through `ordo-session-send`,
  whatever the input holds. Nothing queues for a non-empty input. A draft
  blocks only a fresh-context refresh.
- **No such session:** the item waits `PENDING`; `ordo-crew-start` tells
  each member what it already owns when it starts.

## Profiles: one crew across several worktrees

*Added 2026-09-30, for running parallel lanes on one project.*

A crew is one project root and one queue, but its members need not share a
working directory. The motivating case: three lanes, each an owner and a
checker in its own git worktree, plus a lead and a gate, all coordinating
through one queue. Three separate crews would mean three queues that cannot
see each other.

**A profile** is a named list of member specs:

```elisp
(setq ordo-crew-profiles
      '(("my-app"
         :root "~/src/my-app/"
         :members ((:role "lead"  :directory "~/src/my-app-lead/")
                   (:role "owner" :name "owner-1" :directory "~/src/my-app-lane-1/")
                   (:role "check" :name "check-1" :directory "~/src/my-app-lane-1/")
                   (:role "gate"  :directory "~/src/my-app-gate/" :brief "~/briefs/gate.md")))))
```

- `:root` is the crew's project root: it names the queue file and the
  `@PROJECT` part of every member name. Members' sessions run in their own
  `:directory`, but act on this one queue (`CREW_PROJECT` is the root).
- `:name` defaults to `:role`, so a lane member is `owner-1@my-app`.
- `:brief` overrides the role's brief for this member only, so a profile can
  carry project-specific instructions without the package knowing the project.
  A role not in `ordo-crew-roles` is allowed when the member has its own
  `:brief` (the example's `gate`).
- `:members` entries take `:role`, `:name`, `:directory`, `:brief`,
  `:claude-settings`, `:backend` and `:model`. The last three override the
  role's own, so a member can run another agent or model and keep the role the
  gate and the weekly review look for.
  `:fresh-per-item` (see "A fresh context per item"), `:fresh-at-context`,
  `:max-awake` (see "Sleeping members") and `:stages` (see "Grouped by work") may
  sit on the profile. The gate keys `:check` (an argv list),
  `:check-ignore` (path prefixes whose changes need no check), `:after-merge`
  (an argv run after a landing) and `:remote` (default `"origin"`) are
  described under "The gate".
- **Membership** of a profiled crew is `human` plus the members of every
  profile with that root (a one-lane dry-run profile is usually a subset of
  the full one); hand-offs and new items may target any of them.

**`ordo-crew-start-profile`** (`M-x`) starts every member of a profile that is
not already running. `ordo-crew-start` is unchanged: a crew without a
profile behaves exactly as before, every member in the root.

The package still does not manage git, except for the gate (see "The gate").
Creating the worktrees, and anything
that should be true of them (database ports, local permission rules), is the
user's own setup. The one exception is Claude Code settings: a role or member
`:claude-settings` plist is merged into a member's
`.claude/settings.local.json` when it starts outside the crew root, keeping
the keys it does not set. Before this, lean settings were applied by hand to
every worktree. ordo never writes inside the crew root, links followed.

## Grouped by work: where each piece of work stands

The crew list shows who is doing what *now*. Once the queue is empty it shows
nothing, which is exactly when a human asks "so what got done?". `w` in the
list regroups it to answer that: one row per piece of work, how far it has got,
and one sentence on whether it worked.

**A piece of work is a ref.** Items already carry an optional `REF`, kept
across hand-offs; every item sharing a ref is one row. An item with no ref is
its own row. The package gives refs no meaning: a ticket number, a package
number, a branch name, anything.

**Each item may record its state in one sentence.** `crew_create`,
`crew_handoff`, `crew_park` and `crew_done` take an optional `status`: one
sentence saying what state the work is in and whether it succeeded ("Built and
gated, merged to main; not deployed, live check not reached."). It is stored as
the item's `STATUS` property. The package never writes one itself -- it runs no
model -- so a row with no status shows the reason or summary of its latest
event instead. The human can rewrite any row's sentence there (`e`).

**Each item may record its branch.** `crew_create`, `crew_handoff` and
`crew_done` take an optional `branch` (`crew_park` does not), stored as `BRANCH` and carried across hand-offs. With a branch, the work grouping asks
git whether it has reached the crew's trunk (`:trunk` in a profile, otherwise
`ordo-crew-trunk`, default `main`).

**Stages.** A crew may declare further stages after the merge, through
`ordo-crew-stages` or a profile's `:stages`. Each stage is a plist with a
`:name`, an `:owner` (a member name or `human`, default `human`) and an
optional `:check`. Without `:check`, a stage is reached when a member or the
human records it with evidence (`crew_stage`, or `s` in the work grouping). A `:check`
is a shell command run in the crew root that prints a commit, or a function of
the root that returns one; the work has reached the stage when its commit is an
ancestor of that one. Checks run in the background, never in a status bar
render, and `ordo-crew-check-minutes` (5) sets how long an answer is trusted.
The work grouping shows each stage as a column. The health dot reads `attention` when
merged work waits at a stage the human owns, and grey only when nothing does.
Stages show; they never act: a view with a deploy button is where a project's
risk would creep into a shared package.

## A fresh context per item

Every model call re-reads its whole session, so a member that has done
twenty items carries all twenty into the twenty-first. On 2026-10-07 the
pearl crew re-read 1.47 billion tokens, at 258k to 814k per call; what the
agents wrote was 0.3% of it.

`:fresh-per-item t`, on a profile or one member (the member's wins), gives a
member a new session after each item it closes or hands off. When the RPC
closes an item it marks the member due; at the member's next `turn-complete`
the crew kills the session and starts it again from the same spec, so the
new one gets its brief plus, from the intro, the items it still owns with
their checkpoints. Nudges the old buffer held move across. It waits while
the member is busy, at a permission prompt, holding a draft or holding
messages queued in agent-shell, and tries again at the next turn end.

Checkpoints make that safe: a member writes `crew_checkpoint` at each task
boundary, so a restart (or a usage-limit cut-off) resumes from the last
phase instead of re-reading a transcript. Off by default; a lead that keeps
context across items should leave it off.

## A fresh session at a context threshold

`:fresh-per-item` bounds a member between items, not within one: owners
once closed at a median of 119k tokens of context, with a tail past 500k.
`:fresh-at-context N`, on a profile or one member (the member's wins), asks
a member whose context (`ordo-session-usage-summary` `:used`) is over N
tokens at a turn end, while it owns an ACTIVE item, to call
`crew_checkpoint` on each item and end its turn. The ask goes once per
session and marks the member due. At its next turn end the refresh above
runs with the same blockers, so the new session gets its items and
checkpoints from the intro. Before the old session ends, its spend since
the last close is recorded on its ACTIVE item, as a close records it. A
refresh starts the member from its own spec, so a member with only the
threshold does not become fresh per item. The ask comes at a turn end
only: a steer mid-turn would interrupt an edit.

## Sleeping members

Each Claude session holds about 250 MB, and checkers sit idle most of
the time. A `:fresh-per-item` member sleeps at a turn end when nothing
blocks a refresh, it owns no PENDING or ACTIVE item, it holds no messages
and its crew tools have answered. Its session ends and the crew records it
asleep, in memory, keyed by root. A PARKED item does not keep it awake: the
decision comes as a nudge. `ordo-crew--notify` wakes a sleeper from its
spec, and the text arrives after the brief. The watch tick wakes a sleeper
that owns a PENDING or ACTIVE item, which covers an item written by hand
and a wake whose start failed. `ordo-crew-start-profile` records an idle
fresh member asleep instead of starting it, and `ordo-crew-stop` forgets
the root's sleepers and waiting wakes. A member whose crew tools never
answered stays awake, so its stuck warning is still seen.

A fresh member whose session fails is recorded asleep again, so a nudge
or the tick starts it; the nudges it held go to its next session. After
two sessions in a row fail before finishing a turn, only RET in the crew
list starts it again: each start costs a brief's worth of tokens. Its
nudges wait in the wake queue, and health reads stalled with the count. A
sleeping lead still gets its weekly rule review, and the tick wakes it for
the item.

`:max-awake N`, on a profile, caps how many of the crew's members run. A
wake that would pass N, or that finds older wakes waiting, joins a
first-in, first-out queue with its text. A member that sleeps, stops, ends
or fails admits the head, and so does the watch tick. A refresh does not,
because the slot is the refreshed member's. A head whose start fails keeps
its place and holds back the rest. The lead and a member the human wakes
with RET in the crew list start at once and count towards N.
`ordo-crew-start-profile` starts the lead first and starts every other
member that owns work through a wake, so a restart keeps to the cap.
Health names a wake that has waited past `ordo-crew-stall-minutes`, and
`ordo-crew-stop` refuses while a waiting wake holds messages. A refresh
whose brief can no longer be read keeps the old session, still due.
The crew list shows `asleep`, health does not count a sleeper as an owner
that is not running, and a crew whose members are all asleep keeps its
dot.

## Urgent messages: steering

A nudge normally waits for the member's turn to end. On 2026-10-07 a rule
change reached two members only after they had built what it forbade. A
cancel notice ("Crew item X was canceled ... Stop work on it.") and a
`crew_create` with `urgent: true` are **steered** into the running turn
instead (`agent-shell-prompt-steer`), when the agent supports steering, the
session is busy and ready, and it is not waiting on a permission answer.
Anything else, or a steer that errors, falls back to the ordinary queue.
Kept to messages where stopping is the point: an agent that declines a
steer has its turn interrupted.

## What each item cost

agent-shell keeps each session's running cost (`:usage :cost-amount`).
When a member closes or hands off an item, the crew records on that item
what the session spent since the member's previous close: `:COST:` (added
to, so a reopened chain sums) and a log line "usage: 1.23, context 46k".
The work grouping's Cost column sums a piece of work's items. With a fresh context
per item the figure is the item's own; without it, it is the spend between
two closes.

Beside it go `:BRIEF_VERSION:` (eight hex digits of the sha1 of the brief
and protocol text the member started with) and `:MODEL:` (the session's
model id), so a brief edit or a cheaper model can be judged by what the
items it touched cost and how often they came back, instead of by date.
Reporting is left to the project's own scripts.

## Trying a change: the pass rule comes first

A setting, a brief rule or a new behaviour is tried on a crew before it is
kept. Write the trial's pass rule before it starts, in the plan that
introduces it: the measure (an item's `:COST:`, the context logged at close,
items handed back by a checker, red gates), the bar, what it is compared
against (the same crew before the change, or a member left without it over
the same days), and what happens on a fail (turn it off). Then record the
result in that plan, pass or fail. A failed trial stays written down, so it
is not tried again by someone who never saw it.

A rule written after an incident is a change like any other. Without a
measure it is never re-checked, and briefs only grow.

## Health, stuck members and recovery

One dot answers "is the crew all right?" without opening anything: red
stalled, amber waiting on the human, blue waiting inside a usage limit,
green working, grey idle, worst state across running crews first. It costs a
stat per crew per redraw: the queue is reread only when its file changes,
and stage checks never run in the redraw.

**Stuck is its own state** because the failure is invisible from inside
agent-shell. Measured 2026-09-30: a gate's turn ended at 22:10, the end never
reached its buffer, and the buffer read "busy" until 07:49 -- with two of the
human's decisions queued behind it and the dot green. A member is stuck when
it is busy and silent past `ordo-crew-stall-minutes`, or idle after a usage
limit that has since reset, or its crew tools never answered, or it left an
item it was told about untouched (see below). A queue that an interrupt
paused is not a stuck branch: `ordo-crew--deliver-stranded` sends it. The watcher warns once per episode, in the echo
area as well as `*Warnings*`. Recovery (opt-in) is the two steps that fixed
it by hand -- interrupt, then resume the queue -- and only when messages are
waiting, never at a permission prompt, since an interrupt rejects the prompt.
Messages the crew holds count as waiting. An interrupted member is also
told its last action may not have finished, so it checks git status and its
checkpoint rather than taking a cut-off commit or test run as done.

**Two more kinds of stuck need the human, not recovery** (from a review of
HKUDS/AutoSwarm, 2026-10-30, whose rule is "native submission does not
prove that a model has answered"):

- *Its crew tools never answered.* A member whose MCP server failed to load
  looks exactly like one with nothing to do. Any crew request counts as
  hearing from it, including the `tools/list` the agent sends first; a
  member that ends a turn without one is stuck. Sessions adopted before
  this existed count as heard.
- *It left work it was told about untouched.* New work and decisions are
  expected: the item counts the member's turns from the first prompt
  submitted after the nudge (a nudge held behind a busy turn has not been
  seen yet), and any crew request naming the item clears it. Past
  `ordo-crew-ack-turns`, while the member is idle and has no other
  item `ACTIVE` -- an owner working A over several turns may leave B -- it
  is stuck. Cancel notices are not expected; closed items are forgotten.

**Stalled has more causes than a stuck member.** The dot also reads red when
an open item's owner is not running, when an item's checkpoint matches
`ordo-crew-run-claim-regexp` and no run is alive, and when open work exists
with no member working and nothing waiting on the human.

**Waiting inside a usage limit is its own member state** (`limited`).
A member whose last answer or notice is the agent's usage-limit error,
with a reset still to come, is neither `stuck` nor `ready`: nothing is
wrong and nothing needs the human, only the clock. The error names its
reset time of day ("resets 12pm"), so the crew reads it and shows the
member as `limited until 12:00` instead of `ready`. The health state sits
between `attention` and `working` -- a parked question needs the human, a
limit needs only the clock -- so open work owned by a member inside its
window no longer reads `stalled`. What separates it from `stuck`: `stuck`
is a member that needs recovery or the human, `limited` one waiting on a
clock that clears itself. When the reset passes the member is stuck again
(nothing restarts a cut-off turn) and the recovery above applies. The
state is derived from the member's last answer, so the next thing the
member says clears it with no clock arithmetic of ours; the crew computes
the reset only to show it.

**Each answered permission is logged** on the member's `ACTIVE` item touched
last, as `permission for <member>: <tool> -> <option>` (from CopilotKit's
OpenDuet, where every action passes a gateway that writes an audit record).
The item's log then shows what its owner was allowed to do, which is the
evidence for pre-allowing a tool per role. On by default, unlike most
settings, because it is a log line and changes nothing a member does.

## The gate

A crew whose profile has `:check` turns checked work into landed work after
one human approval per bundle. The decisions are in
`docs/design/2026-12-09-crew-gate.md`. This is the one place the package runs
git on its own. It writes the gate's worktree under `ordo-crew-gate-directory`, the
remote trunk, and branches named `gate/*`. In the human's repository it also
updates `refs/remotes/<remote>/*` when it fetches and the worktree records
under `.git/worktrees/`. It never moves a branch or a file in the human's
checkout.

An item is ready for the gate when it is `DONE`, its owner's profile role is
`check`, its done reason has a `sha` that names a commit on the item's `BRANCH`
property, and that commit is not yet on the trunk or on `<remote>/<trunk>`.
Only the `branch` argument sets `BRANCH`, so an item whose `branch` was never
given is never ready, without a message. A conflict, a failed check or a
rejection hands the item back to its builder. It goes to the human instead
when the branch has gone back more than `ordo-crew-max-returns` times or the
builder is `gate`. A failed bundle with one item is handed back without
bisecting.

A bundle is a queue item from `gate`, owned by the human, with its state kept
in `GATE_*` properties. `GATE_STATE` is one of `merge`, `check`, `trunk`,
`bisect`, `alone`, `await`, `land`, `stranded` or `after`. The other
properties are `GATE_TRUNK` (the base sha), `GATE_ITEMS` (the item ids),
`GATE_HEAD` (the merged head), `GATE_RUN` and `GATE_RUNNER` (the run number
and `systemd` or `process`), `GATE_KEY` (the cache key of the run in flight),
`GATE_CULPRIT` (the item bisect named) and `GATE_RETRY` (a decision that
stopped on an error, which "(1)" repeats). A closed item carries `GATE_READY`
(the sha the checker approved), `GATE_READY_AT` (when it became ready, which
orders a bundle and times the quiet period) and `GATE_LANDED`.

Files live in `<queue file name>/` under `ordo-crew-gate-directory`, which is
`ordo/gate/` in `$XDG_STATE_HOME` (`~/.local/state` when that is unset). The
queue file stays in `ordo-crew-directory`. The gate directory is kept apart
because `ordo-crew-directory` may be synced between machines, and a worktree
holds a whole checkout with its untracked files. `tree/` is the worktree,
`runs/<bundle>-<run>/` holds the `output`, `exit`, `boot_id` and `summary.txt`
files of one run, and each entry of `cache.eld` is (key exit-code run-dir),
where the key is a check command, a trunk sha and a set of branch shas. The
cache can be deleted at any time.

Until 2026-12-25 the gate directory was `gate/<queue file name>/` under
`ordo-crew-directory`. A directory that exists there stays in use, so a run in
flight keeps its files. `M-x ordo-crew-gate-migrate` moves it: the worktree
with `git worktree move`, so untracked files come along, then `runs/`; it
deletes `cache.eld`, whose entries name the old run directories. It refuses
while a bundle is open. An item handed back earlier may carry "Full log:
<old path>" in its brief; after the move that path is gone and the log is
under the new `runs/`. A move that stopped part way is finished by running the
command again. When the two places are on different filesystems
`git worktree move` fails and nothing moves; then, with no bundle open, run
`git worktree remove --force <old>/tree` in the repository and delete the old
directory, and the gate makes a new worktree at its next run, without the
untracked files.

`ordo-crew-watch-mode` calls `ordo-crew-gate-tick` for each running crew with a
gate. A tick reads the queue and changes it only through the queue writers, so
a hand-edited, unsaved queue buffer is not overwritten. After a restart the
next tick resumes the bundle from its recorded state. A `systemd` run with no
`exit` file is lost when it started under another boot, or when
`systemctl --user is-active`, asked on every tick, says its unit no longer
runs. The Emacs that started the unit asks too: the check is the kernel's
first choice when memory runs out, and a unit stopped that way writes no
`exit`. `systemd-run` returns once the unit runs, so the first ask already
finds it, and `exit` is read again after the ask in case the run finished in
between. `ordo-crew-gate-max-seconds` is the unit's `RuntimeMaxSec`; one limit
covers a bisect run too, which runs the check several times. systemd collects
a stopped unit at once and keeps no reason, and the time since the start is
read at the ask, not at the stop. So the question claims no cause: it says how
long ago the run started, and names the limit as one possible cause, alongside
out of memory, a kill or a stop, only when that time has reached it. A
`process` run with no live process and no `exit` file was lost with Emacs. A
lost run parks on the human with what is known and "(1) run it again; (2)
reject the bundle", or "(2) close the bundle" for an after-merge run, whose
bundle has landed; it never counts as a pass, is not cached and blames no
branch. The crew loads the gate on any `done`
or `decide` in a gated queue, so items are marked ready and decisions act
whether or not a member runs; a decision that no tick acted on yet, because
Emacs stopped, is acted on by the next tick. A bundle left in `await` or `stranded` without
its park, because Emacs stopped in between, is parked again with the same
question. A bundle in `merge` repeats
the merge. A bundle in `land` resumes landing, which fetches first and does
not push a head the remote already has.

## The weekly rule review

`ordo-crew--ensure-rule-review` gives a running lead the item "Weekly rule
review YYYY-Www", created by the actor `ordo` with the request id
`rule-review-<ISO week>`. Its brief names `crew/briefs/HISTORY.md`. The crew
creates it when a lead starts and on every watch tick, and it creates nothing
when no lead is running, so the lead brief's WEEKLY rule holds only while a
lead runs. The watch tick runs only under `ordo-crew-watch-mode`.

## Archiving

`ordo-crew-archive-days` (7) moves a closed item to `<queue>-archive.org` once
its last log line is older than that. An item stays while an open item shares
its ref (or its id, when it has no ref), and a `GATE_READY` item stays until it
has `GATE_LANDED`. `ordo-crew-watch-mode` archives once a day. The work grouping
reads the archive too.

## Human commands

| Command | Does |
|---|---|
| `ordo-crew-gate` | Advance the open gate bundle, or cut one at once, ignoring the quiet period; says "Nothing is waiting for the gate" when nothing is ready |
| `ordo-crew-new` | Create an item for a member: title, brief, optional evidence |
| `ordo-crew-decide` | Answer a `PARKED` item: evidence opened alongside, the item's numbered options offered as completions, free text allowed |
| `ordo-crew-open` | Open the project's queue file |

## Integration points

The package draws nothing by default. It exposes:

- `ordo-crew-parked` — the items waiting on a human, across projects
- `ordo-crew-changed-hook` — run after every queue change

and ships one optional display, `ordo-crew-mode-line-mode` (off by
default), showing `crew:N` in the mode line when N items wait. Users with their
own status display use the function and hook instead. `PARKED` items appear in
`org-agenda` once `ordo-crew-directory` is in `org-agenda-files`.

## Settings

| Setting | Default |
|---|---|
| `ordo-crew-directory` | `(locate-user-emacs-file "ordo-crew/")` |
| `ordo-crew-roles` | `lead`, `owner`, `check` with shipped briefs, Claude Code |
| `ordo-crew-run-regexp`, `ordo-crew-run-claim-regexp` | `nil`; a project's long run and the checkpoint that claims one |
| `ordo-crew-protocol` | the package's `crew/briefs/protocol.md`, sent after every brief |
| `ordo-crew-handoff-format` | the protocol's line of fields; nil turns the check off |
| `ordo-crew-max-returns` | `4`; times a branch may return to one member before the human decides; nil never checks |
| `ordo-crew-ack-turns` | `2`; turns a member may leave told-about work untouched; nil never checks |
| `ordo-crew-log-permissions` | `t`; log each answered permission on the member's working item |
| `ordo-crew-archive-days` | `7`; days a closed item stays in the queue; nil never archives |
| `ordo-crew-stall-minutes` | `10`; minutes a busy member may be silent before it is stuck |
| `ordo-crew-auto-recover` | `nil`; the watcher recovers a stuck member with messages waiting |
| `ordo-crew-trunk` | `"main"`; the branch the work merges into, unless the profile sets `:trunk` |
| `ordo-crew-stages`, `ordo-crew-check-minutes` | `nil`; stages after the merge, unless the profile sets `:stages` / `5`; minutes a stage check's answer is trusted |
| `ordo-crew-clean-claim-roles` | `("check")`; roles whose claim is not refused for a dirty tree |
| `ordo-crew-gate-quiet-minutes` | `10`; minutes the crew must be quiet before the gate cuts a bundle |
| `ordo-crew-gate-max-seconds` | `3600`; seconds a gate run may last before systemd stops it, `nil` for no limit |
| `ordo-crew-gate-directory` | `ordo/gate/` in `$XDG_STATE_HOME`; the gate's worktrees and runs |

## Packaging

GPLv3, like agent-shell. Standard package header with `Package-Requires`;
byte-compile-clean, as MELPA review expects. The gate is `bash test/run.sh`,
which byte-compiles the package and runs every test. README with install, a
five-minute walkthrough, and the settings.

## Tests

| Layer | How |
|---|---|
| Queue | ERT on temporary files: create, claim, hand off, park, decide, done. The log only grows; only the owner may act; a hand-off creates a linked item; parking requires a question; unknown ids error clearly |
| RPC | Only known tools; actor from the environment never the request; malformed JSON returns a clean error, not a backtrace |
| MCP program | ERT in `test/test-ordo-crew-mcp.el`: handshake, tool list, each tool's call-through, unreachable Emacs → protocol error |
| Sessions and nudges | ERT with the session layer stubbed: buffer naming, MCP attachment with the right identity, brief sent; busy session held until its turn ends |
| No agent-shell | `test/test-ordo-no-agent-shell.el` checks that no root `ordo*.el` requires agent-shell, acp or shell-maker |
| Acceptance | One real task end to end: create → claim → hand off → park → decide → done |

## Alternatives considered

- **Keep a terminal orchestrator, mirror it into Emacs.** Rejected: the agents
  stay outside Emacs, and state arrives second-hand and late.
- **Patch a terminal orchestrator to run agents as agent-shell buffers** (a
  relay in each tmux pane). Rejected: tmux remains underneath, plus a daemon,
  for a coordination model small enough to write natively.
- **Plain CLI commands instead of MCP.** Rejected: agents follow instructions
  rather than calling typed tools, and a mistyped command fails silently.
- **An MCP server inside Emacs over HTTP.** Rejected: a network listener on
  Emacs's main thread — and on some setups Emacs is the window manager.
- **Queue files inside each repository.** Rejected: tooling that writes into the
  project is the thing users most object to in orchestrators.
- **One global queue file.** Rejected: every agent on every machine writing one
  file is where sync conflicts come from.
- **A durable harness (pi-durable, 2026-10-07).** Its commit-before-show
  transcript, per-task checkpoints and storage-backed resume are a different
  layer: agent-shell owns the conversation here. Taken from it instead: reset
  to a handoff note (fresh context per item), checkpoints, `requestId`
  de-duplication and bottom-up cancel of owned work.
