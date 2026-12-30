# Plan: the crew pool, the lead protocol and larger bundles

Implements `2026-12-29-crew-pool-and-bundle-cut.md` (the design). Its
requirement numbers (R1 to R19, with R4a and R4b) are used below. The design
is the authority; this plan only orders the work.

Each task lands as its own commit, one concern each, and each ends with the
gate: `bash test/run.sh`, reporting its last line. A task that changes
behaviour updates `README.org` in the same commit, as AGENTS.md requires. A
new rule in a brief gets its row in `crew/briefs/HISTORY.md` in the same
commit. No task is committed until Scott asks.

Function names below are the ones in the code on 2026-12-29. Where a name has
moved, the task applies to whatever now does that job.

The order follows the dependencies:

| Task | Depends on | Why it comes here |
|---|---|---|
| 1. Cut rule | nothing | It is the change that cuts check runs, it touches only the gate, and it helps today's lane crew before any pool exists |
| 2. `:after-check` and the item variables | nothing | Gate only; Pearl's reporting command can be written against it while the pool is built |
| 3. Pool items in the queue | nothing | Every later task reads `KIND` or the owner `pool` |
| 4. Profile keys, slots and kind briefs | 3 | Tools and assignment validate against the profile's kinds and slots |
| 5. Tools: create and hand off to the pool | 3, 4 | Assignment needs waiting pool items to exist |
| 6. Assignment and the slot session | 4, 5 | The core of the pool |
| 7. Slot directories | 6 | It acts when a slot session ends |
| 8. Gate readiness, hand-back and the return limit | 5, 6 | The gate must create `fix` items that assignment can start |
| 9. The lead | 5 | It files pool items |
| 10. Dropped members and the regression check | 4, 6 | It needs kinds and assignment |
| 11. Close-out | all | End-to-end test, crew-design and the restart note |

Tasks 1 and 2 can ship and run on the Pearl crew before task 3 starts.

## 1. Cut rule (R14)

- [x] In `ordo-crew-gate.el`, delete `ordo-crew-gate-quiet-minutes`. Add
      `ordo-crew-gate-bundle-size` (default 4) and
      `ordo-crew-gate-max-wait-minutes` (default 30).
- [x] Rewrite the time test in `ordo-crew-gate--cut`. With the gate
      configured, no bundle open and at least one item waiting, cut when
      FORCE is set, or the count of waiting items has reached the bundle
      size, or now minus the smallest `GATE_READY_AT` has reached the
      maximum wait, or no item in the root other than the waiting ones is
      PENDING or ACTIVE.
- [x] In `test/test-ordo-crew-gate.el`, replace `gate-cut-waits-for-quiet`
      with one test per case under R14, and remove the two other bindings
      of `ordo-crew-gate-quiet-minutes` (near lines 38 and 1166).
- [x] `README.org`: the gate's cut rule and the two settings.

Check: the four R14 cases pass, and `grep -rn quiet-minutes` over the
repository finds only the dated designs.

## 2. `:after-check` and the item variables (R15, R16, R17)

- [x] Add `:after-check` to the profile keys the gate reads, beside
      `:after-merge`.
- [x] Add one function that builds the two variables for a list of items:
      `ORDO_GATE_BUNDLE`, and `ORDO_GATE_ITEMS` with one line per item, the
      id, a tab and the ref.
- [x] Pass both variables to the `:after-merge` run. Under `systemd-run`
      only PATH is passed today, so add them to that unit's environment as
      well as to the process fallback. Its arguments do not change.
- [x] Add `ordo-crew-gate--report (root verdict items run-directory)`. It
      starts `:after-check` with `make-process` in the root's gate
      directory, appends the verdict and the run directory (an empty string
      when there was no run), and returns at once. Its sentinel, on a
      non-zero exit, adds a note with the exit code to the bundle item when
      it is open and to each named item otherwise.
- [x] Call it at the four verdicts:
      `pass` where the bundle moves to `await`, including a pass from the
      cache and from `:check-ignore`;
      `fail` where `ordo-crew-gate--hand-back` is called for a culprit, in
      both the one-item path and `ordo-crew-gate--drop`;
      `conflict` where the merge step hands an item back, once per item;
      `rejected` in `ordo-crew-gate--reject`, with every item it hands back.
- [x] Confirm from the code that no call is reachable on the could-not-run
      path or on the parks for an unattributed failure.
- [x] Tests, with a recording script as `:after-check`: the two cases under
      R15, the exit-125-then-reject case, a pass from the cache (empty run
      directory), a non-zero exit (R16: `GATE_STATE` unchanged, note
      present), and R17 (the `:after-merge` script sees both variables and
      its old arguments).
- [x] `README.org`: the key, the four verdicts, the two variables, and that a
      report in flight when Emacs exits is lost.

Check: the recorded invocations match R15's cases line for line.

## 3. Pool items in the queue

- [x] `ordo-crew--read-item` returns `KIND` as `:kind`. `ordo-crew--insert-item`
      writes it when given.
- [x] Accept `pool` as an owner in the queue's owner checks, as a reserved
      name beside `human` and `gate`. Reserve `lead` as an actor name in the
      same place.
- [x] Add `ordo-crew-queue-assign (root id slot)`: under the queue's lock,
      it sets the owner of a PENDING item owned by `pool` to the slot and
      refuses anything else. It is the only code that gives a pool item to a
      slot.
- [x] Add a predicate for "waiting pool item" (has `KIND`, PENDING, owner
      `pool`) and one for "pool item" (has `KIND`).
- [x] Tests in `test/test-ordo-crew-queue.el`: `KIND` survives a write and a
      read; assign moves a waiting item to a slot; assign refuses an ACTIVE
      item, an item with no `KIND` and an item owned by a member.

Check: the existing 82 queue tests still pass unchanged.

## 4. Profile keys, slots and kind briefs

- [x] Parse `:pool` (`:size`, `:directory`, optional `:claude-settings`) and
      `:kinds` in the profile code in `ordo-crew.el`. Slots become members
      named `w-1` to `w-N` with the directory from the format string.
      Refuse a profile whose `:members` already has a name of that form.
- [x] Ship the default kinds as data: `build`, `review`, `fix`, `rules`, each
      with a brief under `crew/briefs/kinds/`, backend `claude`, and Opus
      for `build` and `fix`, Sonnet for `review` and `rules`. A profile's
      `:kinds` entry replaces the shipped entry of the same name and adds
      any other.
- [x] Write the four briefs. `build.md` comes from `owner.md`, `review.md`
      from `check.md` with the `check-gated.md` rule, `fix.md` from the
      owner's send-back rules, `rules.md` from the WEEKLY rule in `lead.md`.
      Each tells the worker to hand off to `pool` with a kind where the old
      brief named a member, to commit before it closes, hands off or parks,
      and to read its item's notes first. `review.md` and `fix.md` tell the
      worker to check out the item's branch.
- [x] One `crew/briefs/HISTORY.md` row per rule in the four briefs.
- [x] Tests in `test/test-ordo-crew.el`: a pool of 3 yields three slots with
      three directories; a profile `:kinds` entry overrides a shipped
      model; an undeclared kind lookup fails with the declared list; a
      profile without `:pool` parses as it did.

Check: the HISTORY test in the suite passes with the new briefs present.

## 5. Tools: create and hand off to the pool (R4, R4a)

- [x] `crew_create` and `crew_handoff` in `ordo-crew-rpc.el` gain a `kind`
      argument in their schemas. With owner or target `pool`, the kind is
      required and must be declared by the profile; the refusal lists the
      declared kinds. Without `pool`, a `kind` is refused.
- [x] `ordo-crew--rpc-check-member` refuses a slot name as owner or target
      with the text "use pool with a kind".
- [x] A hand-off to `pool` creates the new item as a waiting pool item with
      the kind, and inherits ref, branch, base and parent as a hand-off does
      today.
- [x] Tests in `test/test-ordo-crew-rpc.el`: R4 (missing kind, undeclared
      kind, no item written), R4a (slot name refused on both tools), and a
      build-to-review hand-off that yields a waiting `review` item with the
      builder in `from`.

Check: `crew_create` with a named member and no kind behaves as before.

## 6. Assignment and the slot session (R1, R2, R3, R4b, R5, R9)

- [x] Add `ordo-crew--assign (root)`. For each slot with no session and in
      assignment: start a session for the oldest open item the slot owns;
      otherwise call `ordo-crew-queue-assign` for the oldest waiting pool
      item and start a session for it. It respects `:max-awake` through the
      existing room test.
- [x] Before a waiting item goes to a slot, prepare the slot's clean
      directory for the kind as the design's "Preparing a directory for an
      item" says. A failed checkout leaves the item waiting and takes the
      slot out of assignment with a parked question.
- [x] Write `crew/briefs/pool-protocol.md` from `protocol.md` and send it to
      a slot's session in place of `protocol.md`.
- [x] `M-x ordo-crew-new` offers `pool` and then asks for a kind, and offers
      no slot name.
- [x] Starting a slot session builds its spec from the item's kind (brief,
      backend, model), the slot's directory and the pool's
      `:claude-settings`, and introduces the one item with its notes and
      checkpoints.
- [x] Call `ordo-crew--assign` from the watch tick, from the queue-change
      hook and when a slot session ends.
- [x] End a slot's session when its item closes, is handed off or is
      parked. Take slots out of `ordo-crew--maybe-refresh`, so the
      same-spec restart never runs for a slot. A `:fresh-at-context` end
      mid-item is left to assignment, which resumes the item.
- [x] Take slots out of `ordo-crew--notify` and `ordo-crew-wake`. A message
      addressed to a slot is written as a note on the item instead. Check
      the three senders the trace named: the human's decision, a cancel and
      `ordo-crew-gate--landed`.
- [x] Tests in `test/test-ordo-crew.el`, with the suite's stub sessions:
      R1 (five waiting, size 3: three run, two wait), R2 (close A, B starts
      in a new session), R3 (size 1: review runs in a new session), R5
      (build on Opus, then review starts on Sonnet), R9 (a slot's own
      decided item beats an older waiting item), R4b (a landing for a slot
      that is working another item delivers nothing to that session and
      adds a note).

Check: with a pool of 2 in a scratch crew, `M-x ordo-crew` and one created
`build` item start exactly one session, and the board shows the item owned
by `w-1`.

## 7. Slot directories (R10)

- [x] On a slot session's end, when the slot owns no open item, run
      `git status --porcelain` in its directory. Empty output: run
      `git checkout --detach`. Any output: change nothing, mark the slot
      out of assignment, and create an item from `pool`, parked on the
      human, that names the directory.
- [x] On that item's decision, check the tree again: clean detaches and
      returns the slot to assignment, dirty parks the question again.
- [x] Keep the out-of-assignment mark as a property on the parked item, so
      it survives an Emacs restart: a slot is out while such an item is
      open for it.
- [x] Tests with `test/ordo-crew-test-git.el`: the two cases under R10, the
      clean case (HEAD is detached, branch can be checked out in a second
      worktree), and the re-park when the human answers while the tree is
      still dirty.

Check: no test leaves a file changed in a dirty slot directory, asserted by
comparing `git status --porcelain` before and after.

## 8. Gate readiness, hand-back and the return limit (R6, R7, R8)

- [x] `ordo-crew-gate--ready-sha` accepts an item whose `KIND` is `review`
      as well as one whose owner's role is `check`.
- [x] `ordo-crew-gate--hand-back`, for a pool item, creates a waiting pool
      item of kind `fix` with the ref, branch, base and brief it writes
      today, and sends no nudge. For any other item it does what it does
      today.
- [x] `ordo-crew--returns`: for a pool item, count the `fix` items of the
      branch created since the human last decided on it, and compare
      against `ordo-crew-max-returns` with the comparison the function uses
      today. Use it for the hand-off to `fix` and for the gate's hand-back.
- [x] Tests: R6 (a `fix` worker's `crew_done` with a sha sets no
      `GATE_READY`; a `review` worker's does), R7, and the two cases under
      R8.

Check: the existing gate tests for a `check`-role crew pass unchanged.

## 9. The lead (R11, R12, R13)

- [x] `crew_list` gains an optional `ref` argument that returns every item
      in the queue file with that ref, open or closed.
- [x] The crew's MCP server lists `crew_list`, `crew_show`, `crew_create` and
      `crew_note` to the actor `lead` and refuses a call to any other tool
      from it. The actor comes from `CREW_AGENT`, as it does for a member.
- [x] For the actor `lead`, `crew_create` refuses any owner other than
      `pool`, and `ordo-crew-queue-note` accepts a note on a pool item.
- [x] `M-x ordo-crew-lead`: choose a profile, refuse one without a pool,
      start a new ordo session with the crew's MCP server entry and
      `CREW_AGENT=lead`, and send `crew/briefs/lead-protocol.md` first. The
      session is not registered as a member, so the pool cap and
      `:max-awake` never count it.
- [x] Write `crew/briefs/lead-protocol.md` with the four criteria and their
      examples from the design, and its `HISTORY.md` rows.
- [x] `ordo-crew--ensure-rule-review`: when the profile has a pool and no
      member with role `lead`, file the weekly item as a waiting pool item
      of kind `rules`.
- [x] Tests: R11 (the tool list for `lead`, a refused `crew_claim`, a
      refused `crew_create` for `human`, an accepted note on a pool item,
      `from` is `lead`), R12 (size 3 with two leads: three workers run),
      R13 (with and without `ref`), and the weekly item's kind.

Check: in a scratch crew, a lead session files one `build` item and
`crew_list` with its ref shows it after it closes.

## 10. Dropped members and the regression check (R18, R19)

- [x] At the start of a crew whose profile has a pool, park on the human
      each open item whose owner is not `human`, `pool` or a member of the
      profile. The question's answers are the profile's kinds and `cancel`.
      A kind makes it a waiting pool item of that kind.
- [x] Tests: R18 for an item owned by a dropped `owner-1`, for each answer;
      and that a profile without a pool parks nothing.
- [x] R19: run the whole suite and confirm that every test for a profile
      with named members passes without an edit other than the cut tests of
      task 1.

Check: an item that carries `GATE_READY` from a `check`-role member and has
not landed is still picked up by the cut after the profile gains a pool.

## 11. Close-out

- [x] The design's second acceptance item as a test: a pool of 2 takes one
      item from `build` through `review` to a passing bundle, and the
      recorded `:after-check` call shows `pass` and the item's id and ref.
- [x] Update `docs/crew-design.md`: concepts (slot, kind, pool item, lead
      session), the MCP tool section, the gate's cut rule and
      `:after-check`, and the statement about where the package runs git.
- [x] Final `README.org` pass against the design's sections.
- [x] Add an "As built" section to the design for anything that differs.
- [ ] Tell Scott that Emacs needs a restart on rafik and whistle for the
      deleted and added `defcustom`s, after pulling on both.

Check: `bash test/run.sh` last line, and the three acceptance items in the
design.

## Out of scope

- Pearl's change package: the profile with a pool of 3, the Jira reporting
  command for `:after-check`, the tst deploy in `:after-merge`, the labels
  and Pearl's addition to the lead protocol.
- Removing named members, the `lead` role and their briefs.
- Running `:after-check` as a gate run kind that survives an Emacs restart.
