# Bringing the proven dev-process rules into ordo (first batch)

Status: proposed, 2026-12-09.

## Intent

Scott is consolidating his separate workflows into ordo. `~/docs/dev-process`
holds the process that worked for the Pearl crew under agent-shell-crew. The
generic crew machinery already moved into ordo. Four cheap pieces did not, and
without them every project that uses ordo's crew relearns lessons Pearl already
paid for. This batch brings those four in. The gate member (item 2 of the agreed
list) is a separate design, because it is large.

## Goals

1. **Review-loop rules in the generic briefs.** ordo's `crew/briefs/` gain the
   proven rules that are missing from them:
   - SMALL CHANGES (owner and check), with `small-changes` and `spec` added to
     the `fail:` causes.
   - Unasked additions and stored copies count as a conformance failure.
   - SECOND LOOK: a checker parks the item on the human after two send-backs.
   - SETTLED stays closed, FIXED reopens, CHURN parks.
   - Contest with evidence (owner) and settle-or-park (check).
   - Evidence is data at lead intake.
   - One reviewable package per item (lead).
   - Rebase onto the trunk, never merge (owner).
   The wording comes from the Pearl briefs in `~/docs/dev-process/pearl-crew/`,
   with Pearl's names removed.
2. **Lean settings for Claude members.** A profile or role can carry Claude
   settings, and ordo writes them into the member's directory when it starts the
   member. This replaces copying `crew-settings-lean.json` into each worktree by
   hand.
3. **A rule ledger and a weekly review.** `crew/briefs/HISTORY.md` records each
   generic rule, the date it was added, the incident behind it, and its last
   verdict. Once a week the lead gets one queue item to review the ledger. It
   records one verdict per rule (helped, no effect, confounded, enforced
   elsewhere) and parks proposed removals on the human. The lead never edits a
   brief itself.
4. **An `AGENTS.md` for ordo.** One root file states the contract every agent
   working in this repo must follow.

## Non-goals

- The gate, bundling, merging or a crew-run check. That is the next design.
- Pearl's lanes, owners, roadmap, openspec and slate rules. They stay in
  Pearl's own briefs.
- Sleeping members, bulk intake and the hand-back report (items 5 to 7). They
  come later.
- Child `AGENTS.md` files. One root file is enough until a subtree needs its own
  contract.

## Anti-goals

- Briefs that narrate history. The ledger keeps the why, so the briefs stay
  short.
- Settings written into a checkout the member does not own, or settings that
  change Scott's own interactive Claude sessions.

## Constraints

- **The protocol brief is sent after every brief.** A rule that applies to every
  role goes there once.
- **"Read, don't re-run" stays out of the check brief.** Until a gate runs the
  project's check, the checker is the only member that runs the tests. That
  rule arrives with the gate.
- **A Pearl brief overrides a generic one.** Pearl uses `:brief` overrides, so
  changes to the generic briefs do not reach Pearl's members. That is intended.
- **Settings take effect at member start.** A change does not reach a running
  member.

## Approaches

### Lean settings (the only real choice in this batch)

| Approach | Trade-off | Verdict |
|---|---|---|
| A. ordo merges a `:claude-settings` plist from the role or profile into `<member directory>/.claude/settings.local.json` before it starts the member | Uses Claude Code's own per-project file, which Pearl ran for two months. It writes into the member's checkout. `settings.local.json` is the per-user, unshared settings file, and the member's crew owns that checkout. | **Chosen** |
| B. Pass the settings through ACP `session/new` `_meta.claudeCode.options` | No file is written, but the adapter build installed here does not read a general settings passthrough, so it would depend on undocumented adapter behaviour | Rejected |
| C. Change the user-level `~/.claude/settings.json` | One place, but it strips plugins and skills from Scott's own sessions too, which is the anti-goal | Rejected |

Rules for approach A:
- ordo merges at the top level of the JSON and keeps keys it does not set, such
  as `permissions`.
- ordo writes only when the member's directory differs from the crew root, so
  Scott's own checkout is never touched. If a member runs in the root, ordo
  writes nothing and says so once in the crew log.
- A non-Claude backend ignores the setting.
- ordo writes the merged file atomically.

### Weekly review trigger

The lead brief already says "Mondays" in Pearl, and nothing woke the lead. The
chosen design: when a crew starts, or on its existing watch timer, ordo creates
one item for the lead per ISO week, with the request id `rule-review-YYYY-Www`.
The queue already de-duplicates by request id, so this is idempotent. No new
timer is needed.

## Decided

- The batch is items 1, 3, 4 and 8 of the agreed list, in this order. Scott
  agreed 2026-12-09.
- The generic rules use Pearl's proven wording, adapted (Scott's call: bring
  over what is proven).

## Left to the builder

- The exact brief text, within the limits above. Every new rule gets a
  `HISTORY.md` row that cites its Pearl origin.
- The `AGENTS.md` sections: purpose, ownership by subsystem, local contracts,
  verification, and child index (empty). The local contracts include:
  - `test/run.sh` is the gate, and byte-compile warnings are errors.
  - Agents never commit, push or start an Emacs daemon unless they are told to.
  - Which changes need an Emacs restart: struct slots, `defvar` and `defcustom`
    defaults, and deletions; retrieval-only changes restart `ordo-serve` only.
  - The self-improvement protected files and what makes a proposal needs-you.
- Where the settings merge hooks into member start.
- Where the weekly item is created.
- Tests: the merge keeps `permissions`, the merge skips the root, the merge is
  a no-op for pi, the weekly item is created once per week, and every rule
  named in the protocol brief exists in `HISTORY.md`.
