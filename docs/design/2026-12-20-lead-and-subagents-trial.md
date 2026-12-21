# Trial: one lead session and a subagent per job

Status: proposed, 2026-12-20.

## Intent

The pearl-platform crew is a lead, lanes, a gate and a check, each a standing
Claude session in Emacs. Every member carries its accumulated context from
item to item and is billed for it on each turn. On 2026-12-19 the Emacs that
hosts them on whistle was killed for memory at 6 GiB while one lane ran six
pytest workers.

The same day, one ordinary session ran the crew's loop four times across four
repositories with subagents: a worker with a written brief, a fresh reviewer,
a send-back, a fix. Each subagent started with an empty context and ended with
its job.

This trial runs one pearl-platform package that way while the crew keeps
working on everything else, so Scott can compare the two from experience and
from the logs. The question only he can answer is how much he misses opening a
lane's buffer to steer a job while it runs.

## Scope

1. **One package.** The crew's lead does intake and numbers packages as it
   does today. The trial package is the next one it numbers whose `tasks.md`
   it would have split across two lanes. Scott tells the crew's lead that the
   package belongs to the trial, and the crew's lead records it in its queue
   as taken, which is how a crew member's claim is recorded today.
2. **Whistle and the Claude backend only.** Jobs are dispatched with Claude
   Code's Agent tool. Rafik's native backend and ordo's delegate sessions are
   outside the trial.
3. **No change to ordo's code.** The trial adds files under the crew notes
   directory, one checkout and one settings file. `ordo-crew*.el`, the crew's
   briefs and the crew's directories are left as they are.
4. **The crew runs during the trial** and takes every other package. It is not
   given the trial package.

## Non-goals

- Deleting or changing any part of the crew.
- A dispatch command, a pane or any other ordo feature for subagent jobs.
- Proving the native backend can do the same.
- Fixing the Emacs memory growth. The trial records memory and does not claim
  to reduce it.

## How the trial runs

### The trial lead

The trial lead is an ordinary ordo session on the Claude backend. It is
started in `~/.local/share/pearl-crew/pearl-platform-trial/`, a worktree of the
pearl-platform repository made the way the repository's rules say
(`git worktree add`, then `scripts/worktree-init.sh`, then
`uv sync --extra dev` inside `nix shell nixpkgs#uv`), and it is not started
through `ordo-crew`. Its first prompt is the
trial lead brief. Scott talks to it about the trial package and to the crew's
lead about everything else.

### Briefs

Roles are files in `~/docs/org/work/agents/pearl-platform/trial/briefs/`:
`lead.md`, `worker.md`, `reviewer.md` and `check.md`. They are written from the
crew's current briefs with everything about being a standing member removed
(inbox, peers, refresh). `lead.md` tells the trial lead to leave
`openspec/roadmap.md` alone outside a worker's branch.

### Jobs

A job is one Agent-tool subagent, dispatched in the background so that the
trial lead stays free to answer Scott. Every job's prompt names the role brief
to read first and the job's progress file,
`~/docs/org/work/agents/pearl-platform/trial/progress/<package>-<job>.log`.
Every job appends a line to its progress file when it starts a step, when it
finishes one and when it is blocked.

The settings file has no allow entries, so a job's `git commit`, test run or
merge raises a permission prompt. The trial depends on that prompt reaching
ordo's permission queue for the trial lead's session, where Scott answers it as
he answers a lane's. This is not known to hold for a background subagent, so it
is tested before the trial: see "Before the first dispatch".

There are three kinds of job.

**Worker.** Its prompt adds the path of the package's `tasks.md`, the task
numbers it owns, and the path of its worktree. The trial lead makes that
worktree at `~/.local/share/pearl-crew/pearl-platform-trial-<package>-<job>/`,
the same way as its own, on a branch named `trial/<package>-<job>` cut from
`trial/<package>`. The worker commits after each task with a message that
begins `<package> task <n>:`. It runs every direct test command with `-n 0`
and under `flock "$(git rev-parse --git-common-dir)/gate.lock"`, the lock
`scripts/check.sh` takes for a full gate. Its final
message is the hand-off line from Scott's global rules:
`ITEM <id> | DONE | branch <b> | sha <s> | tests <p>p/<f>f | next: gate`.

**Reviewer.** Its prompt adds the package's stated intent and the worker's
branch name, and nothing the worker said about its change. It reads the whole
diff and does not re-run the worker's tests. Its final message is
`ITEM <id> | SHIP | branch <b> | sha <s>` or
`ITEM <id> | SEND BACK | <cause> | <finding>`, with one cause per send-back as
the global rules define them. After two send-backs on the same item the trial
lead stops and brings the open findings to Scott as questions.

**Check.** The integration branch `trial/<package>` is cut from `origin/main`
when the package starts. After a ship, the trial lead dispatches a check job
with that branch and the shipped branch, and never while another check job
runs. The check job notes the integration branch's sha, merges the shipped
branch into it in the trial lead's worktree and runs `scripts/check.sh`. Its
final message is
`ITEM <id> | CHECKED | branch trial/<package> | sha <s> | tests <p>p/<f>f` or
`ITEM <id> | CHECK FAILED | <what failed>`. Before a failed check reports, it
puts the integration branch back at the noted sha (`git merge --abort` for a
conflict, `git reset --hard <sha>` otherwise), so the branch only ever holds
checked work. The trial lead gives the failure text to a new worker job on the
shipped branch. A failed check counts as a send-back toward the limit of two,
with the cause recorded as `check`.

### Limits

At most two jobs run at once, and at most one of them is a check job.

At most one test run is in progress across the trial's jobs, because workers
and the full gate take the same lock. The full gate chooses its own number of
pytest workers; the trial does not change `scripts/check.sh`. The crew's own
direct test runs do not take the lock, today or in the trial.

### The worker's stop check

Added 2026-12-21. A worker that ends with a `DONE` line can be wrong about its
own tests, and the reviewer reads without re-running them. A `SubagentStop`
hook, `~/docs/org/work/agents/pearl-platform/trial/worker-stop-check.sh`,
runs a fast subset of `scripts/check.sh` in the worker's worktree. On a
failure it exits 2, which keeps the worker running with the last 80 lines of
output. Any other job, and a worker that ends blocked, stops untouched.

- **Event.** `SubagentStop`, not `Stop`. The workers are subagents, and
  `Stop` fires only when the trial lead ends a turn, which it does after every
  reply to Scott and with no code of its own to check. `SubagentStop` fires
  for every job, so the hook acts only on a final message whose last
  `ITEM ... | DONE | branch <b>` line names a branch, and finds that branch's
  worktree with `git worktree list`.
- **Subset.** `scripts/check.sh` has no flag or variable for a subset; its
  only reduced mode is `scope=docs`, chosen from the diff. The hook runs
  ruff on the tree, `scripts/check_openspec.py`, `scripts/roadmap.py check`,
  and pytest with `-n 0` on the test files the branch changed since
  `trial/<package>`. It leaves out mypy, because a worker's venv is synced
  with `--extra dev` and `scripts/mypy-baseline.py` refuses to run without
  `--all-extras`, and the DB tier. The check job's full gate still covers
  both.
- **Lock.** The hook holds `<git-common-dir>/gate.lock` with `flock` for its
  whole run. It is the lock `scripts/check.sh` takes and that every direct
  test run in the trial takes, so the hook never runs beside another test run.
- **Give-up.** A counter in the worktree's git directory counts failures and
  is removed on a pass. After three failed tries the hook lets the worker stop
  and prints a `systemMessage` naming the branch, so a wrong check cannot hold
  a worker forever. The hook never exits 1, which Claude Code treats as a
  broken hook.

### Verifying findings, and one review round

Added 2026-12-21, from Anthropic's article on long-running Claude Code
sessions. A reviewer's finding can be wrong, and a worker sent a wrong finding
spends a job on it.

- **Verifier.** On `SEND BACK`, the trial lead dispatches one more fresh job,
  the verifier, with `reviewer.md`, the diff and the reviewer's findings, and
  nothing the worker said. It marks each finding `confirmed` or `refuted` with
  the `file:line` that shows it, and ends with
  `ITEM <id> | VERIFIED | sha <s> | <c> confirmed | <r> refuted`. Only
  confirmed findings go to the fix job. When the send-back finding is refuted,
  the trial lead logs a `SHIP` for the reviewed sha and dispatches the check.
- **One round.** After the fix job, the reviewer's second look checks only
  the earlier findings. A finding still open goes into the landing hand-off
  for Scott, not to another worker, and the branch goes on to its check job.
  The two-send-back limit, which a failed check still counts toward, and the
  SETTLED and CHURN rules in the crew's check brief are unchanged.
- **Evidence in the report.** A worker's `DONE` carries the tail of its last
  fast-check run (the commands and their pass or fail lines) above its final
  line. The trial lead sends a report without it back once, which is not a
  send-back, and logs a second one as blocked.

### Before the first dispatch

The trial lead dispatches one background job that makes an empty commit on a
scratch branch in the trial lead's worktree and deletes the branch. If the
permission prompt reaches ordo's queue and the commit succeeds after Scott
allows it, the trial starts. If the prompt is refused without being shown, the
trial does not start and the trial lead tells Scott, who decides whether to add
allow entries to the settings file.

### Landing

Nothing in the trial pushes. The crew lands other packages on `main` while the
trial runs, so when every task of the package is checked, the trial lead
dispatches one more check job that fetches, merges `origin/main` into
`trial/<package>` and runs `scripts/check.sh` again. The trial lead then tells
Scott the branch, the `CHECKED` sha and the check result, and asks for his
approval, as the crew's gate asks once per bundle today. Scott pushes that sha
to `main` himself. If `main` has moved again and the push is refused, the trial
lead repeats the last check job. After the push the trial lead
removes the trial's job worktrees and branches, as the repository's rules
require after a merge.

### Seeing and steering a job

Scott can read a job's progress file at any time. A job cannot be talked to
while it runs. To steer one, Scott tells the trial lead, which stops the job
with the task-stop tool and dispatches a new one on the same branch and
worktree with an amended prompt. Whenever Scott wanted to steer a job and did
not, for any reason, he says so to the trial lead in one line and the trial
lead logs it.

### When the trial lead dies

Jobs die with the trial lead's session. The work a job committed is on its
branch. A new trial lead session reads the trial log, the package's `tasks.md`
and the `trial/` branches. A task counts as done when its branch has a commit
whose message begins `<package> task <n>:`. For every other task it dispatches
a new worker job in the same worktree, and that job's first step is
`git reset --hard` and `git clean -fd`, so half-finished uncommitted edits are
discarded. The same first step applies to a job dispatched to replace one that
was stopped for steering.

## Permissions

A subagent runs under its parent session's rules, so the trial has one set of
rules where the crew has one per role. The file
`~/.local/share/pearl-crew/pearl-platform-trial/.claude/settings.local.json`
carries them.

Its deny list is the one in the lane-1 settings file today, with one line
added and one removed:

- `Bash(./scripts/deploy-nix.sh:*)`, `Bash(scripts/deploy-nix.sh:*)`,
  `Bash(gh pr create:*)`, `Bash(gh pr merge:*)`, `Bash(git push:*)`,
  `Bash(scp:*)`, `Bash(ssh:*)`: kept.
- `Bash(nix shell nixpkgs#uv --command git push:*)`: added. This repository
  pushes through `nix shell`, a form `Bash(git push:*)` does not match, and the
  crew's gate is allowed exactly that command today. The trial allows it to
  nobody.
- `Bash(git merge:*)`: removed, by Scott's decision of 2026-12-19, because the
  check job merges. Today only the gate can merge. In the trial a worker, a
  reviewer or the trial lead could also run `git merge`, and only their briefs
  tell them to leave merging to the check job.

The file has no allow entries. The roadmap rules the crew's lead carries
(`Edit(openspec/roadmap.md)`, `Write(openspec/roadmap.md)`) are not in it,
because a worker's branch updates its package's roadmap row as a lane's does
today. That is weaker for the trial lead than for the crew's lead: its brief is
the only thing keeping it from editing the roadmap.

The remaining settings in the file (plugins, skills, connectors and memory
off) are copied from the lane-1 settings file.

Added 2026-12-21: the deny list also carries `Edit` rules for what decides a
pass, in every `pearl-platform-trial*` worktree: `scripts/check.sh`,
`scripts/test-db.sh`, `scripts/test-frontend.sh`,
`scripts/lib/test-workers.sh`, `scripts/check_openspec.py`,
`scripts/mypy-baseline.py`, `tests/mypy-baseline.txt`, `tests/conftest.py`
(which can skip tests in bulk), `.claude/**` and `.githooks/**`, and the
stop-check script itself. They stop a worker from
passing a check by editing it. `Edit` rules cover the file-editing tools only.
Bash rules match command text, so `sed -i` or a redirect onto the same paths
is not stopped, and the reviewer reading the whole diff is the only guard
there.

These rules stop a command that begins with a denied prefix. They do not stop
the same action reached another way, such as a push wrapped in a script. The
crew has the same limit today.

## Existing records

Unaffected. The trial changes no schema and no stored format.

- **Session rows and transcripts:** the trial lead is one ordinary session and
  is stored as any session is. Jobs are subagents of it and create no ordo
  session, so no row and no ordo transcript exists for them. Claude Code keeps
  its own transcript of each subagent beside the trial lead's.
- **Unidex claims:** distill-on-close applies to the trial lead's session as
  to any other. Nothing a job says is distilled unless the trial lead's
  transcript carries it.
- **The crew's notes, briefs, directories and settings files:** not written,
  except the one queue entry the crew's lead makes for the trial package.
- **What the trial writes:** `trial/` in the crew notes directory;
  `pearl-platform-trial/` and one `trial-<package>-<job>/` worktree per worker
  under `~/.local/share/pearl-crew/`.
- **The pearl-platform repository:** gains `trial/` branches and worktrees,
  which are removed after the push. No existing branch is rewritten.

## What the trial records

The trial lead keeps `~/docs/org/work/agents/pearl-platform/trial/log.md` and
appends to it as the trial runs:

1. the package, and why it counts as two lanes' worth;
2. each job: kind, branch, start and end time, and its final line, or
   `stopped` or `lost` when it had none;
3. each send-back and its cause;
4. each time Scott steered a job, and each time he says he wanted to and did
   not;
5. each time a job was lost to the trial lead's session ending.

When the package has landed, these are added from the logs:

6. tokens used by the trial lead's session and its subagents. Claude Code
   writes a `usage` record on every assistant message of a session's
   transcript, and keeps each subagent's transcript in the session's
   `subagents/` directory; the figure is the sum over both;
7. the same sum for the crew members that worked one comparable package,
   taken over their messages between that package's first assignment and its
   landing. A standing member's context carried in from earlier packages is
   billed on those messages and is counted, since that cost is what the trial
   compares. The figure is an approximation and is recorded as one;
8. the highest `rss=` value in `~/.local/state/emacs-mem.log` for the trial's
   days. The crew runs in the same Emacs, so this cannot be split between the
   two and is recorded as context only;
9. wall-clock time from first dispatch to Scott's push, the number of
   send-backs, and the number of permission prompts Scott answered for the
   trial lead's session. The comparable package's wall-clock and send-backs
   are added where the crew's queue and gate records hold them.

## Verdict

The verdict is Scott's, written at the end of the log in his own words. The
log gives him the numbers, and the entries in item 4 are the evidence for the
open question. This design claims no outcome in advance.

If the crew is to be replaced, removing `ordo-crew*.el` and porting the
approach to the native backend are separate designs.

## Acceptance

The trial has been run as designed when all of these hold:

- the trial log names one package and has an entry for every job, each with a
  final line, `stopped` or `lost`;
- every branch merged into `trial/<package>` has a `SHIP` line in the log
  dated before its merge commit, and the pushed sha has a `CHECKED` line;
- the settings file exists with the deny list above, and the log records the
  result of the permission test, before the first worker is dispatched;
- the log ends with Scott's verdict.

## Assumptions

Scott can reopen any of these.

- Landing: Scott approves and pushes. The alternative is to allow the trial
  lead's session the gate's exact push command, which every job would then
  also have.
- The directories, the branch naming, the commit-message prefix, the three
  kinds of progress line and the final-line formats of the reviewer and check
  jobs are as written above.
- Two concurrent jobs and one test run at a time are enough to keep the trial
  from repeating the memory pressure of 2026-12-19.
- A permission prompt from a background subagent reaches ordo's queue. The
  test before the first dispatch settles it.
- The crew's lead can mark a package as taken in its queue without assigning
  it to a member.
- One comparable crew package can be chosen for the token comparison after the
  trial, by Scott.
