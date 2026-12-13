# Native loop, part 5: subagents

Status: proposed, 2026-12-13. Revised three times after fresh-reader reviews;
what each found is listed at the end.

The port's plan lists five things a native session still lacks. This is the
fourth: subagents, replacing `pi-subagents`. Web access was part 3
(`2026-12-13-native-loop-part-3-web.md`).

## Intent

A native session can hand a task to a second session, wait for its answer, and
have the whole thing be legible to the operator while it runs. The model gets
a tool; the operator gets a child session they can watch, read and stop.

## Goals

- A `delegate` tool a native session can call, which starts a child session
  for a task and answers with the child's result.
- The child does its work in its own worktree, so it does not work in the tree
  its parent is working in.
- The operator can see the child while it runs, open it, and stop it.
- Cancelling the parent's turn stops the child.
- A child cannot delegate again.

## Non-goals

- **The crew.** The child is a plain native session, not a crew member. See
  "Why not the crew" below: starting it through the crew gives it the crew's
  tools and intro, and a `:fresh` member's session is ended at its first turn
  end, which is exactly when the tool is waiting for a turn end.
- **Intercom.** A child cannot message its parent while it runs. That is part
  6. Nothing here forecloses it: the child is an ordo session, so a message
  from it is a message the queue can carry later.
- **Merging the child's work.** The worktree is detached, so it has no
branch. It is left in place for the operator to take the work from, and
nothing merges it.

## Constraints

- One writer per worktree. Two children, or a child and its parent, in one
  checkout corrupt each other.
- The child must be a **provider** session — the native loop. A crew role
  defaults to `:backend "claude"`, and only a provider session has tool
  definitions at all, so "the child's tool list minus `delegate`" means
  nothing for a Claude child.
- `ordo-native.el` is a forbidden target for the loop's own proposals, so the
  cancel seam below is an operator change, or its new symbols join
  `ordo-loop-forbidden-symbols`.
- A new permission case and a new dispatch arm are what parts 2 and 3 each
  made a forbidden-symbol constraint, and
  `ant-every-permission-definition-is-a-forbidden-symbol` enforces it by
  reading every definition between ";;;; The permission rule" and
  ";;;; Entries". Any helper this part adds in those sections must be listed.

## Decided

| Decision | Call |
|---|---|
| A plain session in a worktree, not a crew member | Scott, 2026-12-13: whatever is most effective for handing work off, so the design may depart from the plan's "and the crew". |
| The tool creates the worktree | my call, recorded here. The alternative is the crew's behaviour, the profile's directory or the parent's tree, and with no profile that is the parent's tree. |
| The tool opens the child's buffer | my call, recorded here. The alternative is leaving the operator to find it in the pane. |
| No cap on children | my call, recorded here. A turn runs tool calls in order, so one delegation is in flight per turn; a cap would also need a release rule. |
| The child inherits the parent's mode | my call, recorded here. The alternative is the backend default, which is `ask`, and an Auto parent's writing pass would stop at the child's first write. |

## Approaches

| Approach | Verdict |
|---|---|
| Start a crew member and wait for its session to end | **Rejected.** A `:fresh` member owns no item and has its session ended at its first turn end, which is when the tool needs the turn end, and `ordo-crew--start-member` registers the child in `ordo-crew--members`, so it is sent the crew's intro before the task. |
| Return immediately and let the note carry the result | **Rejected for now.** The note rides the next *request* of the same turn, so a result arriving after the turn would need a later prompt to collect it. Part 6 can add it for a child that outlives its parent's turn. |
| Block the tool call, waiting on the child's turn end | **Chosen.** A tool call is what a model expects to answer it, and the parent's turn is the natural place to wait. |
| Let the child inherit a directory, as the crew does | **Rejected.** With no profile that is the parent's own tree. |
| Create the worktree in the tool | **Chosen.** `git worktree add --detach`, as `ordo-self-new` does. |

## The shape

One new tool, `delegate`, and no new subsystem.

    delegate :task "..."          start a child for this task, and wait
    delegate :wait "NAME"         keep waiting for a child already running

Both arguments are optional in the schema. A call that gives neither is
refused in the tool's own body as an error result, because
`ordo-native-tools--check-args` requires every name in a definition's
`required` list to be a string, so a required `task` would make
`delegate :wait NAME` invalid and a required `wait` would break `:task`.

### What it starts

The worktree first: `git worktree add --detach` at the parent's HEAD, under
`ordo-loop-scratch-directory` (`/tmp/ordo-loop/`). It must not go under
`ordo-self-worktree-directory`: `ordo-self--on-event` gates any idle session
whose project is under that directory on every turn end, so a child placed
there would run the self-improvement gate after every turn.

Then the session, in four steps, because `ordo-session-create` is only the
first of them:

1. `ordo-session-create` with the parent's backend, the worktree as its
   project, and a name unique per child (`delegate-1`, `delegate-2`, …). It is
   `(backend project title)`: it registers the session and does no more, and
   it does not take a model or a mode.
2. The model, set on the session's struct slot, before the start.
3. `ordo-backend-start`, without which the child never opens, never runs and
   never reaches `idle`.
4. The mode, applied **after** the start with `ordo-native-tools--set-mode`,
   because `ordo-native-tools-begin` resets it to the backend's default while
   opening.

The child gets `ordo-session-mcp-servers`, the default list, which is what a
plain session gets.

The name must **not** be NAME@PROJECT: `ordo-sessions--crew-p` reads the
title, and that shape files a session under the Crews heading, which is
folded by default. A plain name lists the child as an ordinary session, which
is what makes it visible.

### What "finished" means

The child's **turn end**: the session goes `idle` after the task was sent, the
same signal `ordo-crew--turn-ended` reads. The answer is the last `agent`
entry of that turn.

**A failed request is not `failed`.** `failed` is a start failure — no
provider, no model list. A model request that fails calls
`ordo-native--failed`, which ends the turn with a `notice` entry and
`(ordo-session-turn-ended s "error")` and then `idle`. So the tool reads the
turn's stop reason as well as the turn end: a turn that ended in error answers
with that failure, not with the partial or empty text as a success. The test
must drive this path, which is the one a real child hits.

**A cancelled turn is not a success either.** An operator who stops a child
ends its turn with the stop reason `"cancelled"`, so the tool names that
reason alongside `"error"`. Without it a stopped child reads as a successful
empty reply.

### The wait ceiling

`ordo-native-delegate-timeout` (default 600 seconds) is how long one
`delegate` call waits. A child still working when it runs out is **not**
killed: the tool answers that it is still running and names it, and the parent
may call `delegate :wait NAME` again as often as it likes. Killing a long pass
at the moment it is nearly done is the wrong default, and the operator can see
it and stop it.

### Visibility

- **The child is an ordinary session**, so the pane lists it and its buffer is
  a buffer like any other.
- **The tool opens the child's buffer when it starts it**, so the run is in
  front of the operator rather than merely findable.
- **The parent's entry names the child.** Not for free: the entry is built
  from `ordo-native-tools-entry` before the call runs and that function has no
  `delegate` case, so the title falls through to the tool name. The tool
  updates its own entry's title with the child's name when it starts it, with
  `ordo-session-update-entry`. The entry's id is known to
  `ordo-native--run-call` and is not passed to the tool, so the tool finds its
  own entry — the session's newest `tool` entry — or the id is threaded
  through the dispatch.

The queue is not a visibility path: nothing creates an item for the child.

### What the child is offered

`ordo-native-tools-definitions` is already per-session — it appends the crew
tools and the session's MCP tools — and that is the seam. A child's session
carries a marker saying it was started by a delegation, and the definitions
function returns everything except `delegate` for such a session. Asserting
that a child cannot delegate without a mechanism is how the first draft went
wrong; this is the mechanism.

### Confinement, stated honestly

The worktree sets the child's project directory. It does **not** confine the
child: `shell` in Auto runs without asking, MCP tools follow the same rule,
and the child inherits the parent's mode. `ordo-self`'s own worktree says the
same of itself. What this buys is that the child does not *work* in the
parent's tree, which is what the isolation is for.

### Cancelling, and releasing

The loop's cancel path deletes **one** process,
`(ordo-native--state s :tool-process)`, and the only seam dispatch offers takes
a process. A delegation has none, so this part needs a new seam: the session's
live delegations, ended from `ordo-native--abort`, each with
`ordo-session-end`.

When the answer is read, the tool **ends the child's session** and **leaves
its worktree**. Ending the session is what keeps a long session from filling
the pane with finished children, and the worktree is where the child's work
is: it is detached, so there is no branch to keep instead, and
`git worktree remove` refuses a worktree the child has written to without
`--force`, which would be a command that deletes work.

A child that is still running is left alone; the ceiling's answer says so and
the operator can stop it.

## My calls, which Scott can reopen

- **The tool creates the worktree**, at the parent's HEAD, under the scratch
  directory.
- **The tool opens the child's buffer.**
- **No cap on children**, and one is not needed while a turn runs its tool
  calls in order.
- **The child inherits the parent's mode.**
- **The child's session is ended when the answer is read, and its worktree
  is left in place** for the operator to take the work from.

## Left to the builder

- The exact ceiling, and the worktree path scheme.
- How the child is briefed: the task string alone, or with the parent's
  project and current diff.
- Whether `:task` can name a model other than the parent's.
- The name of the new cancel seam, and whether it joins
  `ordo-loop-forbidden-symbols`.
- Whether the child's marker lives in the session's state or in its plist.

## Tests

Against the fake backend the native suite already uses, so no network and no
model:

- `delegate :task` starts a child and returns its answer.
- The child works in a worktree, and the parent's tree is unchanged.
- The child is an ordinary session in the pane, not a crew member.
- The child's buffer is open when it starts, and the parent's entry names it.
- A child's tool list has no `delegate` in it, and its parent's does.
- The ceiling answers "still running" and names the child; a second call with
  `:wait` returns its answer.
- A turn that ended in error answers with the failure rather than the partial
  text.
- Cancelling the parent stops the child.
- The child's session is ended and its worktree left in place when the answer
  is read.
- A turn stopped by the operator answers with that, not with an empty reply.
- The nine-tool test and the two docstrings that count the tools are updated,
  and the renamed definition function joins `ordo-loop-forbidden-symbols`
  with the rest of its section.
- A call with neither `:task` nor `:wait` is an error result.
- The permission rule asks in Ask and Edit and not in Auto.
- Every definition this part adds in the permission section is in
  `ordo-loop-forbidden-symbols`.

## What the reviews found

**First review, 15 findings.** The ones that changed the design: nothing in
ordo creates a member worktree, so a crew child would have written in the
parent's tree; "finished" was undefined; a failed child was unhandled; the
child would have been hidden under a folded heading; the backend and the mode
were unstated; the cap was unreachable and had no release; no queue item
exists; the cancel claim was false; the two argument shapes do not fit the
argument checker; the tool call does not name the child for free; the note
rides the next request of the same turn; and `ordo-loop-forbidden-symbols` was
not mentioned.

**Second review, 8 open.** Two were still wrong: the child *is* registered in
`ordo-crew--members` and is sent the crew's intro before the task, and the
`Decided` section was missing. Four were new: the failure the design watched
is a start failure, not the failure a native child produces; `:fresh` means
`:fresh-per-item`, so a child owning no item has its session ended at its
first turn end, contradicting the design twice; the child's tool list was
asserted and never derived; and "cannot write the parent's tree" overstated
what a worktree does.

**Third review, 6 open.** All eight carried findings were closed, and the six
new ones were the pivot's own claims: `ordo-session-create` is
`(backend project title)` and takes no model or mode, so the model is set on
the slot before the start, the mode is applied after it, and
`ordo-backend-start` — which the draft had omitted entirely, so the child
would never have run — is named; the release rule contradicted the non-goal,
since a detached worktree has no branch to leave and `git worktree remove`
refuses one the child has written to; a ninth base tool breaks the eight-tool
test; the entry id never reaches the tool, so it finds its own entry; a
cancelled turn reads as an empty success; and "the scratch directory" was
undefined, where a worktree under `ordo-self-worktree-directory` would make
the child run the self-improvement gate after every turn.

All three reviews' advice pointed the same way, which is the design's largest
change: the child is not a crew member. That removed the intro, the crew
tools, the sleep at turn end and the ended-at-turn-end race in one step, and
it lists the child as an ordinary session rather than under a folded heading,
which is better for the visibility this part exists to provide.
