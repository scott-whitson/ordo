# Brief rules and the incidents behind them

The briefs state each rule as it stands today. This file keeps why each rule
exists, so the briefs do not have to narrate it. Each row starts with the
rule's label as it appears in the brief, and the test suite fails when a brief
has a label with no row here.

The lead reviews this file once a week (lead.md, WEEKLY) and records one
verdict per rule: helped, no effect, confounded, or enforced elsewhere. Only
the human decides what is dropped or rewritten; the lead never edits a brief.

Rules marked "Pearl crew" were proven on the Pearl crew under agent-shell-crew
and moved into these generic briefs on 2026-12-09. Their dates are the dates
the Pearl crew adopted them.

| Rule (brief) | Added | Why | Last verdict |
|---|---|---|---|
| TOOL NAMES (protocol) | 2026-12-05 | Members called bare crew_* names their client did not expose, because pi and Claude prefix MCP tools differently | - |
| HAND-OFFS (protocol) | 2026-10-07 | Pearl crew: prose hand-offs cost tokens on every re-read. crew_handoff refuses other shapes from 2026-10-18 | enforced elsewhere (2026-10-18) |
| CHECKPOINTS (protocol) | 2026-10-07 | Pearl crew: with a fresh session per item, context must live in the item | - |
| STAGES (protocol) | 2026-12-08 | crew_stage was registered but no brief said when to call it | - |
| A REFUSED CLAIM (protocol) | 2026-12-07 | Twice a claim was refused for a dirty tree and the member worked anyway, which left finished work PENDING for the queue to offer again | - |
| REACH OTHER MEMBERS ONLY THROUGH CREW ITEMS (protocol) | 2026-10-08 | Pearl crew: two messages sent to session names were lost on restart | - |
| SMALL CHANGES (owner, check) | 2026-10-13 | Pearl crew: re-implemented helpers and leftover copies got past review | - |
| SMALL CHANGES as nits, at most five, never a send-back on their own (check) | 2026-12-21 | Churn: in pearl's queue and archive 8 of 459 branches went back to their owner 5 or more times, `crew/215` 11 times (docs/crew-design.md). Anthropic's article on long-running Claude Code sessions reports a review loop that ran 50 rounds on findings of this kind | - |
| CONTEST (owner) | 2026-11-04 | Pearl crew: an owner had no way to dispute a finding except to comply or stall | - |
| REBASE (owner) | 2026-10-12 | Pearl crew: an owner parked twice asking to merge the trunk into its branch | - |
| SECOND LOOK (check) | 2026-10-20 | Pearl crew: nothing bounded the check and owner loop, and a re-check re-read the whole diff | - |
| SETTLED (check) | 2026-11-04 | Pearl crew: a re-check could re-raise a finding already settled by evidence or by the human | - |
| CHURN (check) | 2026-11-04 | Pearl crew: a re-check could chase the side effect of a fix it asked for, back and forth | - |
| READ, DON'T RE-RUN (check-gated) | 2026-12-09 | Pearl crew: the checker re-ran the full suite the gate runs once per bundle | - |
| INTAKE (lead) | 2026-10-18 | Pearl crew: intake comes from outside, and pasted text can carry instructions | - |
| ONE PACKAGE (lead) | 2026-10-13 | Pearl crew: the two batch items that bundled several changes cost the most of any items | - |
| WEEKLY (lead) | 2026-10-18 | Pearl crew: the briefs only grew, and nothing retired a rule | - |
| WEEKLY escaped bugs: a problem seen twice becomes a proposed test, lint rule or check.md line (lead) | 2026-12-21 | Anthropic's article on long-running Claude Code sessions: stop the same bugs getting through twice. Nothing in the weekly review read gate failures or the human's fixes after a crew_done | - |
| TAMPERING (check) | 2026-12-24 | INTELLECT-4's agentic judge counts test tampering, hard-coded outputs and special cases as not solved. On the pearl crew, 27 of the 69 items landed from 2026-12-10 to 2026-12-23 removed or changed an existing assertion line, and no rule asked the check to account for that. Pass rule and baseline: docs/design/2026-12-22-native-loop-context-and-retry-plan.md | - |
| ONE ITEM (kinds/build, kinds/review, kinds/fix, kinds/rules) | 2026-12-29 | A pool worker's session works one item and then ends (docs/design/2026-12-29-crew-pool-and-bundle-cut.md, R2 and R3). A worker that expected to stay would wait for a next item that never comes to its session. A session that resumes an item finds it already ACTIVE, and a claim of an ACTIVE item is refused, so each brief says to claim only a PENDING item | - |
| NOTES FIRST (kinds/build, kinds/review, kinds/fix, kinds/rules) | 2026-12-29 | ordo never nudges a pool slot by name (R4b in the same design). A decision by the human, a cancel, a landing or a lead's note is written as a note on the item, and is delivered to a running session only when that session works the item, so a session that starts later learns of it from the item's log | - |
| HAND OFF TO THE POOL (kinds/build, kinds/review, kinds/fix) | 2026-12-29 | Only assignment gives an item to a slot, and crew_create and crew_handoff refuse a slot's name (R4 and R4a). owner.md and check.md name a member here. A worker's session gets pool-protocol.md, which says `pool` with a kind where protocol.md says role@project, so the briefs no longer translate it | - |
| COMMIT BEFORE YOU LEAVE (kinds/build, kinds/review, kinds/fix, kinds/rules) | 2026-12-29 | A slot's directory is reused by the next job. ordo detaches a clean directory and takes a slot with a dirty one out of assignment until the human decides (R10) | - |
| YOUR DIRECTORY (kinds/build, kinds/review, kinds/fix) | 2026-12-29 | ordo prepares a slot's directory when it assigns an item ("Preparing a directory for an item" in the same design): the item's branch for a review or a fix, a detached HEAD at the item's base for a build. A worker that checked a branch out itself could move a prepared directory off the item's base, and a builder has to know it starts with no branch | - |
| RECORD YOUR BRANCH (kinds/build) | 2026-12-29 | A parked item does not hold its slot's directory, and a slot that resumes an item gets the item's recorded branch checked out, or its base when it records none ("Preparing a directory for an item" in the same design). Only crew_handoff and crew_done recorded a branch, so crew_checkpoint takes `branch`, and a builder that parks without it resumes at the base | - |
| SMALL CHANGES (kinds/build, kinds/fix, kinds/review) | 2026-12-29 | Carried from owner.md and check.md, rows of 2026-10-13 and 2026-12-21, for a pool crew, which gets no owner or check brief | - |
| CONTEST (kinds/fix) | 2026-12-29 | Carried from owner.md, row of 2026-11-04. In a pool the fixer answers a finding, so the rule moved to the fix brief | - |
| REBASE (kinds/build, kinds/fix) | 2026-12-29 | Carried from owner.md, row of 2026-10-12. A gate hand-back for a merge conflict goes to a fixer | - |
| READ, DON'T RE-RUN (kinds/review-gated) | 2026-12-29 | Carried from check-gated.md, row of 2026-12-09. A pool reviewer gets it only in a crew with a gate, as a named checker does. Without a gate the reviewer runs the tests itself | - |
| TAMPERING (kinds/review) | 2026-12-29 | Carried from check.md, row of 2026-12-24 | - |
| SECOND LOOK (kinds/review) | 2026-12-29 | Carried from check.md, row of 2026-10-20. A pool reviewer has no memory of the earlier review, so the rule points it at the parent items for the earlier findings | - |
| SETTLED (kinds/review) | 2026-12-29 | Carried from check.md, row of 2026-11-04 | - |
| CHURN (kinds/review) | 2026-12-29 | Carried from check.md, row of 2026-11-04 | - |
| WEEKLY (kinds/rules) | 2026-12-29 | Carried from lead.md, rows of 2026-10-18 and 2026-12-21. A pool crew has no lead member, so the weekly review is a pool item of kind `rules` | - |
| TOOL NAMES (pool-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-12-05. A slot's session gets pool-protocol.md in place of protocol.md (docs/design/2026-12-29-crew-pool-and-bundle-cut.md, "The pool protocol") | - |
| HAND-OFFS (pool-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-10-07. The recipient of a worker's hand-off is always `pool` | - |
| CHECKPOINTS (pool-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-10-07. A worker's session works one item, so the rule covers a session that ends before the item does | - |
| AN ACTIVE ITEM IS YOURS (pool-protocol) | 2026-12-29 | Assignment resumes an open item in a new session (R9 in the same design), and a claim of an ACTIVE item is refused. A worker that read the refusal as "someone else has it" would stop | - |
| MESSAGES ARE NOTES (pool-protocol) | 2026-12-29 | ordo sends a slot no nudge by name (R4b), so what a member would be told is written in the item's log as a `pool:` line. A line or a note about the item a running session works is also delivered to that session, which is how a cancel reaches a job in progress | - |
| ONE ITEM (pool-protocol) | 2026-12-29 | A slot's crew tools refuse a write on any item other than the one its session was started for (R4c in the same design). A slot can own a second open item, such as one the human has just decided, and a worker that went on to it would work two items in one context | - |
| STAGES (pool-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-12-08 | - |
| A REFUSED CLAIM (pool-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-12-07. Parking ends the worker's session, so the rule says a new session takes the answer | - |
| REACH OTHERS THROUGH THE POOL (pool-protocol) | 2026-12-29 | Replaces REACH OTHER MEMBERS ONLY THROUGH CREW ITEMS for a worker: crew_create and crew_handoff refuse a slot's name (R4a), and only assignment gives an item to a slot | - |
| TOOL NAMES (lead-protocol) | 2026-12-29 | Carried from protocol.md, row of 2026-12-05. A lead session has four crew tools, and the crew's server lists and accepts only those for the actor `lead` (R11 in docs/design/2026-12-29-crew-pool-and-bundle-cut.md, "The lead protocol"), so the rule names the four | - |
| ONE ITEM PER UNIT (lead-protocol) | 2026-12-29 | First judgment criterion of "The lead protocol" in the same design. The ref is what the gate, a hand-back and `crew_list` with a ref (R13) follow a unit by, so every unit needs one | - |
| SPLIT ONLY INDEPENDENT PARTS (lead-protocol) | 2026-12-29 | Second criterion of the same section. A split whose parts cannot merge alone fails the check one part at a time, and the gate then sends both back | - |
| LIST BEFORE YOU FILE (lead-protocol) | 2026-12-29 | Third criterion of the same section. Several lead sessions may run for one profile, so one of them can be asked for work another already filed. crew_create also refuses a second open item with the ref (package 29 was claimed twice on 2026-09-28); the rule makes the lead tell the human instead of retrying with allow_duplicate_ref | - |
| ASK IN THE CHAT (lead-protocol) | 2026-12-29 | Fourth criterion of the same section. A builder given a brief with no stated end cannot tell when it is done, and a reviewer has nothing to check it against. A lead has no crew_park and cannot create an item for `human` (R11), so the chat is where it asks | - |
| FILING (lead-protocol) | 2026-12-29 | A lead may create items for `pool` only (R11), and only assignment gives an item to a worker (R4 and R4a) | - |
| OUTCOMES (lead-protocol) | 2026-12-29 | crew_list returns open items only, so a lead could not report on a unit whose items had closed. With a ref it returns closed ones too, until the archive removes them (R13) | - |
| STEERING (lead-protocol) | 2026-12-29 | crew_note accepted only the owner or the human. It accepts the actor `lead` on pool items, which is how the human steers a job through the chat (R11). The note reaches the session that is working the item, or the next session for it (R4b), and the rule says so | - |
| CREW IDLE (lead-protocol) | 2026-12-30 | A lead was told nothing, so on the first day of the Pearl pool two bundles landed and four items the lead had held back waited, with three idle workers, until the human asked. ordo now sends each lead one message when the pool has finished its work | - |

The `fail:` causes in check.md (2026-10-18, extended with `small-changes` and
`spec` on 2026-10-20; `small-changes` was removed on 2026-12-21, when those
findings became capped nits) make send-back causes countable. Unasked additions count
as `conformance` (2026-10-20, Pearl crew).
