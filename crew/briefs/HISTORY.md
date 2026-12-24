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

The `fail:` causes in check.md (2026-10-18, extended with `small-changes` and
`spec` on 2026-10-20; `small-changes` was removed on 2026-12-21, when those
findings became capped nits) make send-back causes countable. Unasked additions count
as `conformance` (2026-10-20, Pearl crew).
