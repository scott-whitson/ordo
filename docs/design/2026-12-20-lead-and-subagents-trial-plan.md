# Plan: the lead-and-subagents trial

Implements `2026-12-20-lead-and-subagents-trial.md`. Every step runs on
whistle. No step changes ordo's code, the crew's briefs or the crew's
settings files. Paths below use these names:

- `NOTES` is `~/docs/org/work/agents/pearl-platform`
- `REPO` is `~/projects/work/pearl-platform`
- `CREW` is `~/.local/share/pearl-crew`

Steps 1 to 4 can be done at any time. Steps 5 to 7 need a package and Scott.

## 1. Trial directories and log

- [x] Create `NOTES/trial/briefs/` and `NOTES/trial/progress/`.
- [x] Create `NOTES/trial/log.md` with one heading per record the design
      lists (items 1 to 9) and a final `Verdict` heading left empty.

Check: `ls NOTES/trial` shows `briefs`, `progress` and `log.md`.

## 2. The four briefs

Each brief is written from the crew file named, with the inbox, peers and
refresh rules removed. No brief copies a rule it cannot use.

- [x] `briefs/lead.md`, from `NOTES/briefs/lead.md` (169 lines). It carries:
      the trial's scope (one package, named in the first prompt); how to make
      a worker worktree and branch; the three job prompts, each naming the
      role brief and the progress file; the limits (two jobs, one check job);
      the send-back count and its causes, with `check` as one of them; the
      permission test; landing; steering by stop and re-dispatch; recovery
      after the session dies; what to append to `log.md` and when; and the
      rule to leave `openspec/roadmap.md` alone outside a worker's branch.
- [x] `briefs/worker.md`, from `NOTES/briefs/owner.md` (66 lines). It carries:
      read `tasks.md` and own only the listed task numbers; first step
      `git reset --hard` and `git clean -fd` when the prompt says the job
      replaces another; commit after each task with a message that begins
      `<package> task <n>:`; every direct test command runs with `-n 0` under
      `flock "$(git rev-parse --git-common-dir)/gate.lock"`; the three kinds
      of progress line; no merge and no push; the `DONE` final line.
- [x] `briefs/reviewer.md`, from the Review loop section of Scott's global
      rules, since the crew has no reviewer brief. It carries: read the
      intent and the whole diff; do not re-run the worker's tests; one cause
      per send-back; the `SHIP` and `SEND BACK` final lines.
- [x] `briefs/check.md`, from `NOTES/briefs/check.md` (74 lines). It carries:
      note the integration branch's sha; merge the shipped branch in the trial
      lead's worktree; run `scripts/check.sh`; on failure put the branch back
      (`git merge --abort` for a conflict, `git reset --hard <sha>`
      otherwise) before reporting; the landing variant that fetches and merges
      `origin/main` first; the `CHECKED` and `CHECK FAILED` final lines.

Check: every final-line format, the lock command and the commit prefix in the
briefs match the design character for character
(`grep -F` each string from the design against `trial/briefs/`).

## 3. The trial lead's worktree

- [x] `git -C REPO fetch origin`, then
      `git -C REPO worktree add CREW/pearl-platform-trial -b trial/lead origin/main`.
- [x] In that worktree run `scripts/worktree-init.sh`, then
      `nix shell nixpkgs#uv --command uv sync --extra dev`.

Do this step while no crew test run is in progress (see "Memory" below).

Check: `git -C REPO worktree list` shows the new worktree, and
`.venv/bin/pytest --version` runs inside it.

## 4. The settings file

- [x] Write `CREW/pearl-platform-trial/.claude/settings.local.json` as a copy
      of `CREW/pearl-platform-lane-1/.claude/settings.local.json` with
      `Bash(git merge:*)` removed from `permissions.deny` and
      `Bash(nix shell nixpkgs#uv --command git push:*)` added. `allow` stays
      empty. The other keys (`autoMemoryEnabled`, `disableClaudeAiConnectors`,
      `syncClaudeAiSkills`, `disableBundledSkills`, `enabledPlugins`,
      `skillOverrides`) are copied unchanged.

Check: `jq -S .permissions.deny` on the new file prints the eight lines the
design lists, and `diff` against lane-1's file shows only those two lines.

## 4b. The stop check and the edit denials (added 2026-12-21)

- [x] Write `NOTES/trial/worker-stop-check.sh`, the `SubagentStop` hook the
      design describes under "The worker's stop check". It protects against a
      worker reporting `DONE` on a branch that fails lint or its own tests.
- [x] Add the hook to `CREW/pearl-platform-trial/.claude/settings.local.json`
      under `hooks.SubagentStop`, with a 1200-second timeout so that a wait
      for the gate lock behind a full gate does not time it out.
- [x] Add the design's `Edit` deny rules to the same file. They protect
      against a worker passing a check by editing the check. Step 4's check
      now prints those eleven lines as well as the eight, and its `diff` shows
      the `hooks` key.
- [ ] Start, or restart, the trial lead session. Claude Code reads hooks at
      session start, so a lead that was already running will not run the
      new `SubagentStop` hook.
- [ ] Run the hook by hand while no test run holds the gate lock, with a
      `DONE` line for a clean worker branch on stdin:

          printf '%s' '{"cwd":"/home/scott/.local/share/pearl-crew/pearl-platform-trial","last_assistant_message":"ITEM t | DONE | branch <b> | sha <s> | tests 1p/0f | next: gate"}' \
            | NOTES/trial/worker-stop-check.sh; echo "exit $?"

      Expect `exit 0`. Then add a failing assertion to a test file on that
      branch, commit it, run the same command and expect `exit 2`, the
      failure on stderr and `Checks failed` on stdout. Reset the branch and
      remove `<git-dir>/trial-stop-check.count` afterwards.
- [ ] Confirm one `Edit` deny rule fires: ask the trial lead's session to
      edit `scripts/check.sh` in its worktree and see it refused. The rules
      use a `*` inside a path component, which is not yet tested here.

## 4c. Verifier, one review round, evidence in the report (added 2026-12-21)

- [x] `briefs/reviewer.md`: a "Verifying findings" section for a job whose
      prompt carries `Findings to verify:`, the `VERIFIED` final line, and a
      second look that never sends back to a worker.
- [x] `briefs/lead.md`: the verifier's prompt, only confirmed findings to the
      fix job, one review round with open findings in the landing hand-off,
      six final lines, and a `DONE` without fast-check output sent back once.
- [x] `briefs/worker.md`: the tail of the last fast-check run above the
      `DONE` line.
- [ ] Check: on the first `SEND BACK`, the log shows a verifier job and its
      confirmed and refuted counts before any fix job.

## 5. Choose the package (Scott)

- [ ] Scott tells the crew's lead that the next package it would split across
      two lanes belongs to the trial. The crew's lead marks it taken in its
      queue.
- [ ] Record the package and why it counts as two lanes' worth as item 1 of
      `log.md`.

## 6. Start the trial lead and run the permission test

- [ ] Scott starts an ordinary ordo session on the Claude backend in
      `CREW/pearl-platform-trial/`, not through `ordo-crew`, with
      `briefs/lead.md` and the package's change directory as its first prompt.
- [ ] The trial lead dispatches one background job that makes an empty commit
      on a scratch branch in its worktree and deletes the branch.
- [ ] Record the result in `log.md`. If the prompt reached ordo's queue and
      the commit succeeded, continue. If the prompt was refused without being
      shown, stop and ask Scott whether to add allow entries.

## 7. Run, land and close

- [ ] The trial lead cuts `trial/<package>` from `origin/main`, then runs the
      loop in its brief: worker, reviewer, check, per task group.
- [ ] When every task is checked: one more check job that merges
      `origin/main`, then the trial lead asks Scott to approve. Scott pushes
      the `CHECKED` sha to `main`.
- [ ] The trial lead removes the job worktrees and the `trial/` branches.
- [ ] Add items 6 to 9 of `log.md` from the logs: token sums from the `usage`
      records in the trial lead's transcript and its `subagents/` directory,
      the same sum for the comparable crew package Scott names, the highest
      `rss=` in `~/.local/state/emacs-mem.log`, wall-clock time, send-backs
      and permission prompts.
- [ ] Scott writes the verdict.

Check: the four acceptance bullets in the design.

## Memory

On 2026-12-20 at 11:30 whistle's Emacs was killed for memory a second time.
Two full test runs were in progress: the gate's, started by a push from the
main checkout at 11:22:44, and lane-1's own
`pytest tests -n 6 --ignore=tests/db` at 11:23:01, which does not take the
gate lock. Their fourteen Python processes held 6.8 GiB resident and 3.4 GiB
of swap. Emacs held 1.9 GiB and was the process the kernel chose.

The design's limits cover the trial's own jobs. They do not cover a crew lane
running the suite directly while a trial check job runs, and the design says
so. The trial lead's session lives in the same Emacs, so the same collision
would end the trial lead and every job with it. Two things would close this,
and both are outside this plan until Scott decides:

1. the crew's owner brief gains the worker's rule (direct test runs take the
   gate lock, and a full-suite run uses the gate);
2. `ewm-session.service` gets a memory limit, or the test runs get a lower
   kill priority than Emacs, so the kernel takes a test worker first.

## Out of scope

Everything the design lists under non-goals. This plan adds no ordo code, so
`bash test/run.sh` is not affected by it.
