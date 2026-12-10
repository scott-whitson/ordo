# Crew gate: task review record (2026-12-09)

Recovered from the review agents' transcripts after the plan workspace was deleted. Each section is one reviewer's report as written. Critical and Important findings were fixed in the fix rounds; Minor findings were deferred.

---

## task-1-review.md

### Spec Compliance

- ✅ Spec compliant. Every listed file has its hunk; all Produces names and signatures match; the 10 named tests exist and the helper move is verbatim.
- ⚠️ Cannot verify from diff: `gate-test--sync-run` calls `ordo-crew-gate--wrap` (Task 3, not yet defined). The controller should confirm Task 3 defines it with the `(argv run-dir) -> (program . args)` shape the fixture assumes.

### Strengths
- `ordo-crew-gate--ready-sha` follows the rule clause by clause. Failed git calls collapse to nil through `ordo-crew--git-out`, and `ordo-crew--git` returns an exit status, so `eql 0` is the right test.
- `ordo-crew-gate--done-reason` anchors on `done by`, so a `canceled by` line never yields a sha. Cascaded and ancestor `done` verbs fire the hook on HANDED/CANCELED items, and the `DONE` state check rejects them. (Checked in `ordo-crew-queue-done`, `ordo-crew-queue.el` ~837-864.)
- `on-change` ignores its own `gate` verb, so it cannot loop. It wraps everything in `condition-case`.
- `ordo-crew--archivable` change is a small, local `or` clause. `record-gate` reuses `ordo-crew--mutate`, `ordo-crew--clean-line` and `ordo-crew--log`.
- The start-profile gate check sits after the member checks and before any member starts. The probe in the report shows the `user-error` is raised for the gate reason.

### Issues

#### Critical (Must Fix)
None.

#### Important (Should Fix)
None.

#### Minor (Nice to Have)
- `ordo-crew-gate.el:119-122`: the `<remote>/<trunk>` ancestor branch has no test. Only the local-trunk case is covered (`gate-not-ready-when-already-on-trunk`). Add a test with a bare remote where the sha is on `origin/main` but not the local `main`. Task 2 or 3's bare-remote fixtures could host it.
- `test/test-ordo-crew-gate.el` has no test that `on-change` ignores the `gate` verb or a non-`done` verb. The brief states it, and a one-line `should-not` after calling it with `'gate` on a ready item would pin it.
- `ordo-crew.el:285`: the `declare-function` for `ordo-crew-gate-config` sits about 900 lines from its only caller (`ordo-crew-start-profile`). Move it next to the `require`/call.
- `ordo-crew.el` profile docstring: "see `ordo-crew-gate'" names a feature, not a function or variable, so `describe-variable` cannot follow it. Point at the design doc or `ordo-crew-gate-config` instead.
- `ordo-crew-gate.el:129-138`: `on-change` swallows a `user-error` from `ordo-crew-gate-config` (conflicting `:check`) into a `message`. This matches the "never signals" requirement, and start-profile already refuses that state up front, so this is only a note.
- `test/test-ordo-crew-gate.el:401-406`: `gate-test--sync-run` calls `ordo-crew-gate--wrap` twice. Bind it once with `let`.

### Assessment

**Task quality:** Approved

**Reasoning:** Readiness, the config rules, the `GATE_` read/write path and the archive rule match the brief and handle the edge cases I could trace (cancel, non-checker owner, sha off the branch, sha already on trunk, no gate). The remaining findings are test-coverage and polish items only.

---

## task-2-review.md (via shell)

cd /home/scott/projects/ordo/.superpowers/sdd/2026-12-09-plan-crew-gate; cat > task-2-review.md <<'EOF'
# Task 2 review

### Spec Compliance
- Issues found (one):
  - ordo-crew-gate.el:159-176 and 180: the human decision says a hand-back that would pass `ordo-crew-max-returns` "parks on the human". The code creates a PENDING item owned by "human" with no QUESTION. `ordo-crew-queue-decide` requires PARKED (ordo-crew-queue.el:716), and the pending-decision list at ordo-crew-queue.el:933 only lists PARKED items. The item therefore never reaches the human's decision flow. Task 5 reuses this helper for rejection, so it inherits the gap. The report's reason (queue-park needs owner = actor) does not hold: owner is "human", so `(ordo-crew-queue-park root "human" id question)` is legal after create, or the actor-"human" path can be used.
- Cannot verify from the diff: the two scenarios in the brief that have no test body shown in the brief itself are covered; everything else in the Produces list is present with the specified signatures.

### Strengths
- All Produces functions exist with the specified signatures and semantics. Hand-back item matches the brief (actor gate, owner = FROM, `Gate:` title, ref fallback, no parent, base inherited, GATE_READY removed with the `returned by the gate:` log line).
- Merge resets the tree to GATE_TRUNK and merges the recorded READY sha with `--no-ff`, so a re-run is deterministic. Test `gate-merges-the-checked-sha-not-the-branch-tip` proves the sha, not the tip, is merged.
- Gate git writes stay in the gate tree; test covers root HEAD and `status --porcelain`.
- `--git` merges stdout and stderr and sets `GIT_TERMINAL_PROMPT=0`; fetch failure falls back to the last tracked ref with a log line.

### Issues

#### Critical
None.

#### Important
1. ordo-crew-gate.el:159-181: the loop (max-returns) branch is untested, and wrong as described above (PENDING, not PARKED). Add a test that sets `ordo-crew-max-returns` low, forces a second hand-back of the same branch, and asserts the new item is PARKED, owned by human, carries a QUESTION, and that no nudge was sent. Fix by parking it on the human.

#### Minor
1. ordo-crew-gate.el:194-201: every non-zero merge exit is reported as "conflict" and the item goes back with "Rebase it onto...". A missing sha (branch pruned and gc'd), a missing git identity in the gate tree, or an unrelated-history refusal all become a bogus conflict. Cheap fix: check `git diff --name-only --diff-filter=U` or the output for "CONFLICT", else fail loudly.
2. ordo-crew-gate.el:177-179 and 205: hand-back is two writes (create, then clear READY), and GATE_ITEMS is only rewritten after the whole loop. A crash between them leaves ITEMS listing an item with no READY; the re-run passes nil to `process-file` (caught in `--git`, code -1) and hands the item back a second time, a duplicate item. The brief wants a re-run to repeat exactly. Skip items with no READY in the merge loop, or clear READY first.
3. ordo-crew-gate.el:137-147: bundle creation and its GATE_ properties are separate writes. A crash between leaves a stateless human item that `--open-bundle` ignores, so the next cut makes a second bundle. Small window; note for Task 3+.
4. ordo-crew-gate.el:205-207: the canceled empty bundle keeps GATE_STATE "merge" (the report says a test helper needs it). Harmless while `--open-bundle` checks item state, but a closed bundle claiming to be mid-merge is misleading.
5. Tests: nudge delivery (`ordo-crew--notify`), the `returned by the gate: conflict` log line, and GATE_READY_AT removal are not asserted. `gate-a-conflict` also does not assert the new item's owner.
6. Report admits RED was shown by removing the implementation after the fact; acceptable, noted.

### Assessment

**Task quality:** Needs fixes

**Reasoning:** Cut, merge, sha-pinning and root-checkout isolation are correct and tested. The max-returns hand-back does not park on the human as decided and is untested; fix that before Task 5 builds on the helper.
EOF

---

## task-3-review.md (via shell)

cat > /home/scott/projects/ordo/.superpowers/sdd/2026-12-09-plan-crew-gate/task-3-review.md <<'EOF'
# Task 3 review

### Spec Compliance
- Spec compliant, with one Important gap on the cached-failure path (below). All Produces names and signatures match the brief; the wrapper, systemd argv, unit name, run dir, exit/tail, cache and could-not-run-p are as pinned. tick advances an open bundle or cuts at NOW. No new timer, poll loop or state file beyond cache.eld. Only the Task 5 test is deferred, as allowed.
- Cannot verify from diff: the `ordo-crew-queue-park` actor "human" and `--hand-back` contract (Task 2/queue code); the placeholder await park wording is a stated Task 5 hand-over.

### Strengths
- Result reading costs one file-exists-p per tick. The wrapper writes via exit.tmp then mv, so a partial exit file is never read.
- GATE_RUNNER and GATE_KEY are cleared once the result is read, so the state is self-describing.
- The sync-runner tests exercise the real wrapper (exit 125, 127 via a missing command, FAIL) with no systemd. The missing-command test asserts nobody is blamed.
- The PARKED guard in advance is minimal and correct.

### Issues
#### Critical
None.

#### Important
- ordo-crew-gate.el check-result (run-dir binding) and step-check (cache branch): on a cache hit the bundle has no run of its own, but check-result derives run-dir from the bundle's GATE_RUN. For a first run RUN is nil, so run-dir is `runs/<id>-nil/`: a single-item cached failure hands back a brief with an empty "Last 40 lines" section and a Full log path that does not exist. After an earlier run (for example a re-run following a 125 park) it points at the previous run's unrelated output, which is misleading. Fix: for a cache hit, hand back a brief saying the result came from the cache with no log (or store and cite the original run dir in the cache), and add a test for a cached failing single item (the current cache-hit test only covers code 0).

#### Minor
- ordo-crew-gate.el ignored-p: `git diff --name-only` follows renames by default, so a file moved from a checked path into a `:check-ignore` prefix (for example src/a.el -> docs/a.el) lists only the new path and the check is skipped. Add `--no-renames`. An empty diff also counts as ignored (vacuous seq-every-p); harmless but worth a comment.
- ordo-crew-gate.el --exit: an unreadable or non-numeric exit file parses as 0, which is a pass. The atomic mv makes this unlikely; treating non-numeric as nil or 125 would be safer for a gate.
- ordo-crew-gate.el --start: a crash between the runner returning and GATE_RUNNER being recorded starts a second run on the next tick (Task 6 recovery territory). --processes entries are never removed (small leak).
- ordo-crew-gate.el cache-put: whole-file rewrite, unbounded growth, not atomic; acceptable for a derived discardable file.

### Assessment
**Task quality:** Needs fixes

**Reasoning:** The implementation follows the brief closely and is clean and well tested for the main paths. The cached-failure hand-back cites a missing or wrong log and is untested, which is a correctness gap in a path the brief defines (cache hit as result), so it should be fixed before merge.
EOF

---

## task-4-review.md

# Task 4 review: bisect

### Spec Compliance

- ✅ Spec compliant. Every transition in the brief is implemented, and the five named tests are present with the brief's assertions.
  - Pinned script `ordo-crew-gate.el:505-507` matches the brief except `git bisect reset` without `-q` (controller ruling). It resets on every exit path, including a failed `bisect start`.
  - argv `ordo-crew-gate.el:515-518`: the extra STEP mapper between the shas and CHECK maps 126/127 to 125 (skip). This is the controller-approved deviation. It satisfies the constraint that 126/127 must never count as good or bad inside bisect.
  - `--first-bad` `:520-527` reads `^<40-64 hex> is the first bad commit`.
  - `trunk` `:535-548`, `:653-655`: the cache key is `(cache-key TRUNK nil)`. A miss resets the tree to TRUNK and runs CHECK. A failure parks with the exact pinned wording (the test pins it with `\`...\'`). A pass resets the tree to HEAD and moves to `bisect`. A could-not-run result parks; it is never cached (`cache-put` `:440-451` rejects 125/126/127).
  - `bisect` `:565-591`, `:656-660`: the culprit is the item whose `GATE_READY` equals `bad^2`. A bisect with no first bad commit, or a parent that maps to no item, parks with the tail and the retry/reject options. A culprit that `--merge` (`:274-306`) merged first, detected as `bad^1 == GATE_TRUNK`, is dropped at once. Otherwise the code sets `GATE_CULPRIT` and moves to `alone`.
  - `alone` `:603-612`, `:661-670`: the tree is reset to TRUNK, the code runs `merge --no-ff` on the culprit, and the cache key is `(cache-key TRUNK (list sha))`. A failure hands the culprit back with `check failed`, drops it from `GATE_ITEMS` and moves to `merge` on the same `GATE_TRUNK` (`--merge` resets to the `TRUNK` prop, `:281`). A pass parks with the culprit plus every branch merged before it, in `GATE_ITEMS` order, which is the merge order (`:302-303`).
  - Bisect runs through `--start` (`:657-660`), so it runs in the unit or the injected runner and never synchronously. It runs only in the gate worktree; `refs/bisect` is per worktree. `--reset-tree` (`:178`) also runs `bisect reset`.
  - Every state change goes through `ordo-crew-queue-record-gate` or `--park`. The diff adds no timer and no poll loop.
- Extra, unrequested: an `alone` merge conflict parks as a combined failure (`:667-670`). The brief does not cover this case. A culprit that merges after the earlier items but not onto trunk alone depends on those items, so "they fail together" is a defensible reading. It is not a send-back; the controller should ratify it.
- ⚠️ Cannot verify from the diff: Task 5's retry must bypass the cache entries these parks leave behind. A broken-trunk park keeps state `trunk` with a cached failure. A combined park keeps state `alone` with a cached pass. The implementer flags this (report, Concern 3). The controller should carry it into the Task 5 brief.

### Strengths

- The refactor of `--step-check` into `--step`, `--begin`, `--run-cached` and `--result` gives the four running states one polling and caching path, so the cache-on-RUNNER logic is not copied per state. `check` behaviour is preserved.
- The tests check exact run counts: 5 runs for the first bundle and 4 for the second, with no trunk run. This proves the per-trunk cache directly. `gate-bisect-finds-the-failing-branch` also asserts that `BISECT_LOG` is absent, which proves the reset.
- `gate-bisect-maps-could-not-run-to-skip` discriminates. If 127 counted as bad, bisect would name a first bad commit and the `should-not` would fail.
- The implementer found the `-q` breakage in the pinned script by testing against real git, and reported it.

### Issues

#### Critical (Must Fix)

None.

#### Important (Should Fix)

None.

#### Minor (Nice to Have)

1. `ordo-crew-gate.el:575-576` with `:529-533`: the bisect question ends in `"\n\n"`, and `--retry` then adds `" (1) run it again..."`. The parked question therefore contains `"\n\n (1) run it again"`, with a stray leading space. Fix: drop the trailing `\n\n`, or trim before the concat.
2. `ordo-crew-gate.el:472-478` duplicates the `(1) run it again; (2) reject the bundle` suffix that `--retry` (`:529`) now owns. `--could-not-run` can call `--retry`.
3. `ordo-crew-gate.el:540` resets the tree to HEAD, and `--begin "bisect"` (`:657`) resets it to HEAD again straight away. This is two `bisect reset`/`reset --hard`/`clean -fd` passes per bisect. The brief mandates the first reset, but one of them is enough; the reset in `--begin` alone also covers restarts.
4. `ordo-crew-gate.el:565-581`: `--bisect-result` ignores the outer exit code. A bisect unit that could not run (wrapper 125, or an unreadable exit file) parks as "Bisect found no branch to blame" with an empty tail. It should give the could-not-run wording. No good/bad outcome is possible, so this is wording only.
5. `ordo-crew-gate.el:509-510`: a check exiting 128-255 inside bisect (for example 255, or a signal) aborts `git bisect run`, so the bundle parks as inconclusive. The bundle-level check counts the same code as a plain fail. This is consistent with `git bisect run` semantics, as the constraint says. If the human should get a culprit here instead, the step could map `>=128` to 1.
6. `ordo-crew-gate.el:583-586`: the hand-back for a culprit merged first carries the last 40 lines of the bisect output. That tail ends in bisect and `bisect reset` noise (the first-bad commit block, `Previous HEAD position...`), so the builder sees less of the check's own failure than the `alone` path gives (`--failure-tail`).
7. The tests do not cover the extra `alone` merge-conflict branch (`:667-670`).

### Checks run (no tests re-run)

- Named risk: the `bad^2` mapping depends on how items merge. I read `--merge` `:274-306`: every item merges with `--no-ff` on its `GATE_READY` sha, so `^2` is that sha and `^1` of the first merge is `GATE_TRUNK`.
- Named risk: a re-cut might move to the current trunk. `--merge` resets to the `GATE_TRUNK` prop, so the re-cut stays on the same trunk.
- Named risk: a could-not-run result cached as a trunk result. `--cache-put` `:440-451` skips 125/126/127.
- Named risk: a stale run directory on a cache hit. `--run-cached` uses `cache-dir`, and `--step` always stores `run-dir` (`:678`).

### Assessment

**Task quality:** Approved

**Reasoning:** The transitions, cache keys, park wordings and bisect isolation match the brief and the global constraints. The tests prove the log2 path, the per-trunk cache and the skip mapping with exact counts. The remaining items are wording and small duplication.

---

## task-5-review.md (via shell)

cat > /home/scott/projects/ordo/.superpowers/sdd/2026-12-09-plan-crew-gate/task-5-review.md <<'EOF'
# Task 5 review: await, decide, land and after-merge

### Spec Compliance

- ❌ Issues found:
  - Missing (controller ruling): a hand-back whose builder is `gate` does not park on the human. `ordo-crew-gate--hand-back` (ordo-crew-gate.el:244, 263-275) takes `owner` from the item's `:from`, creates the return item with `:owner "gate"` and calls `ordo-crew--notify "gate"`, which silently no-ops (ordo-crew.el:790-794, no session). Task 5 is the task that creates `gate`-built items (`ordo-crew-gate--after-item`), so this task makes the case reachable: rejecting a bundle that holds an after-merge item, or a single-item bundle of one that fails its check, leaves an unserved item owned by `gate`. The implementer flagged it as a concern but did not implement the ruling.
  - Extra, unreported: docs/design/2026-12-09-plan-crew-gate.md:298 changes the Task 4 bisect script text (`git bisect reset -q` to `git bisect reset`). It matches the code at ordo-crew-gate.el:544, so it is a correct doc sync, but it is outside Task 5 and the report does not mention it.
- Verified as compliant (with line evidence from the diff):
  - Summary file with per-item id, title and done reason, `diff --stat TRUNK HEAD`, `Check: exit N` / `cached` / `passed by :check-ignore`, 40-line tail, log path (`ordo-crew-gate--summary`). Await park wording and absolute evidence (`--check-result`, test asserts `file-name-absolute-p`).
  - `--choice`: leading 1/2 with word boundary ("12" is nil), approve/retry/landed and reject/close, case-insensitive.
  - Decide dispatch: await 1 to `land`; stranded 1 verifies via `--landed-p`, else `Not landed yet. ` re-park; after 2 closes DONE; other 2 rejects; other 1 clears RUNNER and re-runs with `ordo-crew-gate--fresh`; unclear re-parks `Not understood: <decision>. <question>`. Errors are parked with their text, and a nested failure only messages.
  - Re-park keeps the summary evidence: `ordo-crew-queue-park` writes EVIDENCE only when non-blank (ordo-crew-queue.el ~701), so the `Not understood` park still opens the summary.
  - Reject: `--hand-back` per item with why `rejected` and the decision as brief; it clears GATE_READY/READY_AT and counts returns via `ordo-crew--rpc-check-returns` (ordo-crew-gate.el:247-249, 270-272); then CANCELED as `human`, `rejected by the human`.
  - Land order: no remote to stranded; fetch; remote == HEAD to landed; remote != TRUNK sets TRUNK and goes to `merge`; push `HEAD:refs/heads/<trunk>` from the gate tree; refusal strands with `git push <remote> gate/<id>:<trunk>`; no-remote command `git merge --ff-only gate/<id>`. No checkout, reset or branch move in ROOT; `--branch` refuses to move an existing branch elsewhere.
  - Landed: GATE_LANDED on every item; `:after-merge` goes to state `after` with ARGV `:after-merge` + item ids; else DONE with a reason that has no `sha` word. Hand landing reaches the same `--landed`, so after-merge also runs after a confirmed hand landing.
  - After result: `gate/after-<id>` and a gate-owned item (base GATE_HEAD, DONE as `gate` with `sha <head>`, GATE_READY written directly) whenever the tree moved, whatever the code; failure parks with exit code, tail and `(1) run it again; (2) close the bundle`.
  - No new timer or poll loop; every state change goes through `ordo-crew-queue-record-gate`/park/done.
  - Report deviations 1-3 checked: the reject-test change follows the brief's own Reject step (READY cleared, so nothing waits); the `"M check.sh"` trim is correct; a fetch failure parking with "run it again" rather than stranding is a reasonable reading.
- ⚠️ Cannot verify from diff: the test suite result (`bash test/run.sh` exit 0, 1472 tests) rests on the implementer's report. Checked that it is legible and consistent.

### Strengths

- Landing is careful about the human's checkout: every write goes through the gate tree or `git branch` without `-f`. `gate-land-leaves-the-human-checkout-alone` proves ROOT's `main` and its dirty file are untouched.
- Crash-resume is handled: remote trunk equal to GATE_HEAD goes straight to `--landed`.
- The one-shot `ordo-crew-gate--fresh` consumed inside `--run-cached` is small, and `gate-run-it-again-does-not-reuse-the-cached-result` proves the retry makes a third run.
- Tests use throwaway bare repositories, a pre-receive hook for the refusal, and a second clone for the moved trunk. They assert observable git and queue state, with no mocks.

### Issues

#### Critical (Must Fix)

None.

#### Important (Should Fix)

1. ordo-crew-gate.el:244/263/275 (`ordo-crew-gate--hand-back`, reached from the new `--reject` and from the after-merge items this task creates): a builder of `gate` gets a return item owned by `gate` and a no-op notify. The controller ruling requires it to park on the human. Scenario: the after-merge item of bundle A joins bundle B, and the human rejects B. A `Gate: After-merge commits of A` item then sits PENDING for owner `gate` forever, and nobody is told. Fix: in `--hand-back`, treat `(equal owner "gate")` like `loop`. Give the item to `human` and park it with a question that names the after-merge origin. Add a test that rejects a bundle containing a gate-built item and asserts the return is PARKED on the human.

#### Minor (Nice to Have)

1. ordo-crew-gate.el `--begin` "after" branch: "run it again" runs `:after-merge` on top of the commits the failed run made, not on the new trunk. A non-idempotent after-merge, such as a version bump or changelog append that committed and then failed later, applies twice. This is a spec gap. Resetting to GATE_HEAD would make `gate/after-<id>` un-movable under the "refuse to move" rule. The controller should pick a side and record it.
2. ordo-crew-gate.el `--land`: a remote trunk that is a descendant of GATE_HEAD (a crash after the push, then someone pushed on top) counts as a moved trunk. It re-cuts and asks the human to approve an empty bundle. Treating `(ancestor-p head theirs)` as landed would avoid that. The brief says "equal", so this is outside the spec letter.
3. ordo-crew-gate.el `--decide` `t` branch: `ordo-crew-gate--fresh` bypasses the first `--run-cached` call of the advance, which is not always the retried step's key. Example: retrying an error-parked `land` that re-cuts bypasses the new check key. In practice that key is new, so nothing is lost, but the binding does not match "bypasses the cache for the key it retries" exactly.
4. Repeated unclear answers stack `Not understood:` and `Not landed yet.` prefixes on the question. The implementer acknowledged this.
5. Coverage gaps: no test for `stranded` plus choice 2 (reject after a refused push), none for the error park inside `--decide` (for example, a failing fetch during land), and none for the no-remote `landed <short> on <trunk>` reason.
6. docs/design/2026-12-09-plan-crew-gate.md:298: an unreported out-of-scope doc edit (see Spec). Either mention it in the report or move it to its own change.

### Assessment

**Task quality:** Needs fixes

**Reasoning:** The landing, decide and after-merge flows follow the brief closely and are well tested against real bare repositories. The controller's ruling that a `gate`-built hand-back parks on the human is not implemented, and this task is the one that makes such items exist.

Spec verdict: ❌ (1 missing ruling, 1 minor extra). Quality verdict: Needs fixes. Counts: Critical 0, Important 1, Minor 6.
EOF

---

## task-6-review.md (via shell)

cat > /home/scott/projects/ordo/.superpowers/sdd/2026-12-09-plan-crew-gate/task-6-review.md <<'EOF'
# Task 6 review

### Spec Compliance
- ✅ Spec compliant. The lost-process behaviour (park with "(1) run it again; (2) reject the bundle", never a pass) follows the controller ruling, which overrides the brief's "next run number" text. All Produces items are present: watch tick in its own condition-case (ordo-crew.el diff, `ordo-crew--watch`), `ordo-crew--gated-check-brief`, `ordo-crew--role-brief`, `(SPEC ROOT)` fingerprint and caller, `check-gated.md` with the single label `READ, DON'T RE-RUN:`, HISTORY row text exact, ledger label list extended, README and design docs.
- ⚠️ Cannot verify from diff: README/design claims about `GATE_READY_AT` (a property the code writes) are absent from the design doc property list (see Minor 3).

### Strengths
- Process-lost check (ordo-crew-gate.el:~750) is correct: the shell wrapper writes `exit` by atomic mv before the shell ends, so "no live process and no exit file" can only mean the run was killed or lost; no race with a clean finish. systemd runs are untouched.
- No new timer or poll; one `file-exists-p` per tick via `--exit`.
- Gated rule reaches only role `check` in a `:check` crew; intro, fingerprint and ledger test all cover it.
- Docs match the code: state names, GATE_* properties, `gate/<queue file name>/` layout, `cache.eld`, `ordo-crew-gate-quiet-minutes` and `ordo-crew-gate` all exist as described. README states `:check`, one approval per bundle, no movement of the human's branch, the `gate/<bundle>` fallback and the restart need. docs/crew-design.md has both exceptions plus a gate section.

### Issues
#### Critical (Must Fix)
None.
#### Important (Should Fix)
None.
#### Minor
1. test/test-ordo-crew-gate.el `gate-a-tick-over-a-hand-edited-queue-changes-nothing`: the bundle is already in `await`, so the tick writes nothing, and `revert-buffer` then discards the hand edit. The assertions (state still await, same id) pass whether or not the tick would have clobbered the buffer. Assert the buffer is still modified with the edit text present after the watch (before reverting), and ideally use a state where the tick writes. Plan-mandated shape.
2. Same file, `gate-a-process-run-lost-to-a-restart-parks`: the comment ";; A live process is left alone." is followed by `(should (= (gate-test--runs) 0))`, which tests nothing about a live process. Either add a real live-process case (puthash a live process, tick, state unchanged) or delete the comment.
3. docs/crew-design.md "The gate": property list omits `GATE_READY_AT`, which the code writes.
4. ordo-crew.el `ordo-crew--role-brief`: with an empty check brief and a gated crew the result starts with "\n\n". Harmless.

### Concern 3 (advance loop "loops forever")
Not reachable outside a stub. `--advance` loops while `--merge`/`--land` run unconditionally, but every real exit of `--merge` is a state change (to check) or a close (CANCELED); every real exit of `--land` is `--landed`, a re-cut (state to merge), a strand/park, or a signalled error (fetch, branch), which leaves the loop and is caught by the watch condition-case. `--step` returns nil whenever it waits, and `--begin` always records a RUNNER via `--start`, a state change, or a result. The test's stub of `--land` to a no-op is the only way to hold state still; stubbing `--advance` to `ignore`, as the new test does, is the right approach. Optional hardening is not warranted.

### Assessment
**Task quality:** Approved

**Reasoning:** Behaviour, brief wiring, ledger and docs match the brief and controller ruling, with no new timers and no unasked code. Only weak test assertions and doc nits remain.
EOF
