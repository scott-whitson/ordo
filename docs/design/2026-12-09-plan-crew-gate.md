# Crew gate implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A crew whose profile names `:check` bundles checked work, merges and checks it once per bundle in its own worktree, bisects a failure to its branch, and lands a green bundle on trunk after one approval from the human, with no model in the loop.

**Architecture:** A new `ordo-crew-gate.el` holds the gate: readiness marking on `ordo-crew-changed-hook`, a state machine stored as `GATE_*` properties on one queue item per bundle, a reused `git worktree` per project, a check runner that writes an exit-code file (a `systemd-run --user` unit, else an Emacs process), and a result cache. `ordo-crew--watch` calls `ordo-crew-gate-tick` for gated crews; landing runs inside the approval through the `decide` verb of the same hook. `ordo-crew.el` loads the gate lazily, so an ungated crew loads and behaves exactly as before.

**Tech Stack:** Emacs Lisp (Emacs 30.1+), Org properties, ERT, git 2.29+ (`git bisect start --first-parent`), `systemd-run --user` when present.

**Spec:** `docs/design/2026-12-09-crew-gate.md` (binding). Repo contract: `AGENTS.md`.

## Global Constraints

- No commit, stash, branch switch or push steps. The owner commits once at the end. Stay on `dev-process-adoption`.
- `bash test/run.sh` ends with exit 0; byte-compile warnings are errors. Report its last line.
- No test touches the real crew directory, the human's checkout, a real remote or `systemd-run`. Tests bind `ordo-crew-directory` to a temp dir, build throwaway repos and bare remotes, and bind `ordo-crew-gate-runner` to a synchronous test runner.
- The gate writes only in its own worktree, its run directory, the trunk ref of `:remote`, and the branches `gate/<bundle-id>` and `gate/after-<bundle-id>` in the root's repository. It never checks out, resets or moves a branch in the human's checkout or a member's worktree. No rebase, no force push, no second push attempt by another route.
- Every gate state change is a queue write. No new timer, no poll loop, no state file other than the cache (a derived, discardable file).
- Exit codes follow `git bisect run`: 0 pass, 125 could not run, anything else fail (see Ruling R7 for 126 and 127).
- Pinned values: `ordo-crew-gate-quiet-minutes` default 10; output tail 40 lines; `:remote` default `"origin"`; trunk is the profile's `:trunk`, else `ordo-crew-trunk` (`ordo-crew-board--trunk`).
- Restart class for the hand-off: a new file, new `defcustom`s and `defvar`s, and a new `ordo-crew--read-item` key need the human's Emacs restarted.
- Briefs and docs are normal prose: whole sentences, no "-ing" clauses, no Pearl client names.

## Review Focus

1. A fetch or push that would prompt for credentials or a host key: it must fail at once and park, never hang Emacs inside the decision. Test `gate-git-never-prompts` (Task 5).
2. The human's checkout has trunk checked out with uncommitted edits while a bundle lands: its HEAD, its trunk ref and its dirty file are unchanged afterwards. Test `gate-land-leaves-the-human-checkout-alone` (Task 5).
3. A `:check` command that is missing or not executable (shell exit 127 or 126): it is "could not run", never a culprit, so no member gets a branch back for it. Test `gate-a-missing-check-command-parks-and-blames-nobody` (Task 3).
4. The queue buffer holds an unsaved hand edit when the tick runs: the tick fails quietly, the watch goes on, and the next tick resumes from the same state. Test `gate-a-tick-over-a-hand-edited-queue-changes-nothing` (Task 6).
5. A branch deleted or rebased after its item became ready: the bundle merges the recorded sha, which is what the checker passed. Test `gate-merges-the-checked-sha-not-the-branch-tip` (Task 2).

---

### Task 1: Profile keys, readiness and the archive

**Files:**
- Create: `ordo-crew-gate.el`
- Create: `test/ordo-crew-test-git.el` (helpers moved from `test/test-ordo-crew-queue.el`)
- Create: `test/test-ordo-crew-gate.el`
- Modify: `ordo-crew-queue.el` (`ordo-crew--read-item`, `ordo-crew--archivable`, new `ordo-crew-queue-record-gate`)
- Modify: `ordo-crew.el` (`ordo-crew-profiles` docstring, new `ordo-crew--gated-p`, `ordo-crew-start-profile`)
- Modify: `test/test-ordo-crew-queue.el` (require the moved helpers)

**Interfaces:**
- Produces, in `ordo-crew-queue.el`:
  - `(ordo-crew-queue-record-gate ROOT ID PROPS &optional LINE) -> nil`. PROPS is an alist `(("GATE_STATE" . "check") ("GATE_CULPRIT" . nil))`; a nil value deletes the property. LINE, when non-nil, is logged as `gate: LINE`. Any state, no owner check (written by the crew itself, like `ordo-crew-queue-record-run`). Hook verb `gate`.
  - `ordo-crew--read-item` gains `:gate`, an alist of every property whose name starts with `GATE_`, values as strings, nil when none.
- Produces, in `ordo-crew.el`: `(ordo-crew--gated-p ROOT) -> non-nil` when any profile for ROOT has a non-nil `:check`. Used by Tasks 6's watch and brief.
- Produces, in `ordo-crew-gate.el` (requires `ordo-crew-board`, which requires `ordo-crew`):
  - `(defcustom ordo-crew-gate-quiet-minutes 10 ...)`.
  - `(ordo-crew-gate-config ROOT) -> plist or nil`: `(:check LIST :check-ignore LIST :after-merge LIST :remote STRING :trunk STRING)` taken from the profile for ROOT that has `:check`; `:remote` defaults to `"origin"`, `:trunk` is `(ordo-crew-board--trunk root)`. nil when no profile has `:check`. Signals `user-error` naming both profiles when two profiles for ROOT have different non-nil `:check` values.
  - `(ordo-crew-gate--prop ITEM NAME) -> string or nil`: NAME without the `GATE_` prefix, e.g. `"STATE"`.
  - `(ordo-crew-gate--ready-sha ROOT ITEM) -> full sha or nil`: the readiness rule.
  - `(ordo-crew-gate--on-change ROOT ID VERB)`: the hook function, added to `ordo-crew-changed-hook` at load. Task 1 handles `done`; Task 5 adds `decide`. Never signals.
- Item properties: `GATE_READY` (full sha), `GATE_READY_AT` (epoch seconds as an integer string), `GATE_LANDED` (the trunk sha the item landed in).

- [ ] **Step 1: Move the git test helpers.** Move `crew-test--with-project`, `crew-test--git`, `crew-test--git-out`, `crew-test--repo` and `crew-test--age` verbatim from `test/test-ordo-crew-queue.el` into `test/ordo-crew-test-git.el` (`(provide 'ordo-crew-test-git)`). `test/test-ordo-crew-queue.el` adds its own directory to `load-path` the way `test/test-ordo-crew.el` does and requires it. Run `bash test/run.sh`: the queue suite still passes with the same count.

- [ ] **Step 2: Write the gate test fixture** in `test/test-ordo-crew-gate.el`:
  - `gate-test--with-crew (root &rest body)`: wraps `crew-test--with-project`; makes ROOT a repo on `main` with `git config user.name t` and `user.email t@t`; commits `check.sh` (below) on `main`; binds `ordo-crew-profiles` to `(("app" :root ROOT :check ("sh" "check.sh") :members ((:role "owner") (:role "check"))))`, `ordo-crew-changed-hook` to `(list #'ordo-crew-gate--on-change)`, `ordo-crew-gate-runner` to `#'gate-test--sync-run`, `ordo-crew-gate-quiet-minutes` to 0.
  - `check.sh`: `echo run >> COUNT` (COUNT an absolute temp path outside the tree), then `[ -f SKIP ] && exit 125`, `[ -f FAIL ] && exit 1`, `[ -f a ] && [ -f b ] && exit 1`, `exit 0`.
  - `gate-test--ready (root branch file &optional content) -> item id`: branch from `main`, commit FILE, switch back to `main`; create an item from `owner@my-app` for `check@my-app` with `:branch` BRANCH; claim and close it as `check@my-app` with reason `ITEM <id> | DONE | branch <b> | sha <sha> | tests 1p/0f`.
  - `gate-test--runs () -> integer` (lines in COUNT), `gate-test--bundle (root) -> item` (the newest item FROM `gate` whose `:gate` has STATE), `gate-test--sync-run` (Task 3 Interfaces).

- [ ] **Step 3: Write the failing tests**

```elisp
(ert-deftest gate-config-reads-the-profile-keys ()
  ;; profile adds :check-ignore ("docs/") :after-merge ("sh" "after.sh")
  (should (equal (plist-get cfg :check) '("sh" "check.sh")))
  (should (equal (plist-get cfg :check-ignore) '("docs/")))
  (should (equal (plist-get cfg :after-merge) '("sh" "after.sh")))
  (should (equal (plist-get cfg :remote) "origin"))
  (should (equal (plist-get cfg :trunk) "main")))
(ert-deftest gate-config-is-nil-without-check ()
  (should-not (ordo-crew-gate-config root)) (should-not (ordo-crew--gated-p root)))
(ert-deftest gate-config-a-profile-without-check-shares-the-gate ()
  ;; second profile for ROOT with no :check
  (should (equal (plist-get (ordo-crew-gate-config root) :check) '("sh" "check.sh"))))
(ert-deftest gate-two-profiles-with-different-checks-are-refused ()
  ;; profiles "app" (:check ("a")) and "app-small" (:check ("b")), same root
  (should-error (ordo-crew-gate-config root) :type 'user-error)
  ;; `ordo-crew--start-member' stubbed to push its args onto STARTED
  (should-error (ordo-crew-start-profile "app-small") :type 'user-error)
  (should-not started))
(ert-deftest gate-ready-when-the-checker-closes-with-a-sha ()
  (let* ((id (gate-test--ready root "b1" "x")) (item (ordo-crew-queue-get root id)))
    (should (equal (ordo-crew-gate--prop item "READY") (crew-test--git-out root "rev-parse" "b1")))
    (should (string-match-p "\\`[0-9]+\\'" (ordo-crew-gate--prop item "READY_AT")))))
(ert-deftest gate-not-ready-without-a-real-sha-on-a-branch ()
  ;; four items: reason "sha none"; CANCELED; closed DONE by owner@my-app (not a checker);
  ;; sha that BRANCH does not contain
  (dolist (id ids) (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))))
(ert-deftest gate-not-ready-when-already-on-trunk ()
  ;; merge b1 into main by hand before the checker closes the item
  (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))
(ert-deftest gate-no-readiness-without-a-gate ()
  ;; ordo-crew-profiles without :check
  (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))
(ert-deftest gate-archive-keeps-ready-work-until-it-lands ()
  (crew-test--age root id 30)
  (should (= (ordo-crew-queue-archive root 7) 0))
  (ordo-crew-queue-record-gate root id '(("GATE_LANDED" . "abc1234")))
  (crew-test--age root id 30)
  (should (= (ordo-crew-queue-archive root 7) 1)))
(ert-deftest gate-record-gate-sets-and-deletes ()
  (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "cut")) "cut from abc")
  (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root id) "STATE") "cut"))
  (ordo-crew-queue-record-gate root id '(("GATE_STATE" . nil)))
  (should-not (plist-get (ordo-crew-queue-get root id) :gate))
  (should (string-match-p "gate: cut from abc" (string-join (plist-get (ordo-crew-queue-get root id) :log) "\n"))))
```

- [ ] **Step 4: Run** `bash test/run.sh`. Expected: FAIL, `ordo-crew-gate` not found.

- [ ] **Step 5: Implement.** `ordo-crew-queue-record-gate` and the `:gate` key as above (read with `org-entry-properties nil 'standard`). `ordo-crew--archivable` also requires `(or (not GATE_READY) GATE_LANDED)` from `:gate`. `ordo-crew--gated-p` in `ordo-crew.el`. `ordo-crew-start-profile`, after its existing member checks and before any member starts: `(when (ordo-crew--gated-p root) (require 'ordo-crew-gate) (ordo-crew-gate-config root))`, with `(declare-function ordo-crew-gate-config "ordo-crew-gate")`. The profile docstring documents `:check`, `:check-ignore`, `:after-merge`, `:remote`.

  `ordo-crew-gate--ready-sha` returns the sha only when all hold: the crew has a gate; ITEM is DONE; its owner's role, read from the profile member whose `ordo-crew-member-name` equals the owner, is `"check"`; the reason of its last `done by` log line has a sha (`ordo-crew--reason-sha`) that resolves with `rev-parse --verify <sha>^{commit}` in ROOT; its `:branch` names a ref that contains the sha (`merge-base --is-ancestor`); the sha is not an ancestor of the local trunk, nor of `<remote>/<trunk>` when that ref exists. `ordo-crew-gate--on-change` on `done` writes `GATE_READY` and `GATE_READY_AT` through `ordo-crew-queue-record-gate` with line `ready for the gate: <short sha>`, and ignores every other verb, including its own `gate`.

- [ ] **Step 6: Run** `bash test/run.sh`. Expected: PASS.

### Task 2: The gate worktree, the bundle item, cut and merge

**Files:**
- Modify: `ordo-crew-gate.el`
- Test: `test/test-ordo-crew-gate.el`

**Interfaces:**
- Consumes: `ordo-crew-gate-config`, `ordo-crew-gate--prop`, `ordo-crew-queue-record-gate`, `ordo-crew-queue-create`, `ordo-crew-queue-done`, `ordo-crew--notify`, `ordo-crew--nudge-text`, `ordo-crew--git`, `ordo-crew--git-out`.
- Produces:
  - `(ordo-crew-gate--dir ROOT) -> directory`: `<ordo-crew-directory>/gate/<base name of ordo-crew-queue-file ROOT>/`. `(ordo-crew-gate--tree ROOT)` is its `tree/`.
  - `(ordo-crew-gate--git DIR &rest ARGS) -> (CODE . OUTPUT)`: git in DIR with stdout and stderr together, `GIT_TERMINAL_PROMPT=0` in `process-environment`. Used for every gate git call whose output matters (merge, fetch, push).
  - `(ordo-crew-gate--base ROOT CONFIG) -> sha`: with a `:remote` that `git remote get-url` finds, fetch it and return `<remote>/<trunk>` (the last fetched value when the fetch fails, logged); else the local trunk.
  - `(ordo-crew-gate--reset-tree ROOT SHA)`: create the worktree with `git worktree add --detach TREE SHA` when missing, else `git bisect reset`, `git reset --hard SHA`, `git clean -fd` in it.
  - `(ordo-crew-gate--waiting ROOT) -> items`: DONE items with `GATE_READY`, no `GATE_LANDED`, not listed in the open bundle's `GATE_ITEMS`, sorted by `GATE_READY_AT`.
  - `(ordo-crew-gate--open-bundle ROOT) -> item or nil`: the open item FROM `"gate"` with a `GATE_STATE`.
  - `(ordo-crew-gate--cut ROOT &optional NOW FORCE) -> bundle id or nil`: nil when a bundle is open, nothing is waiting, or (unless FORCE) the newest `GATE_READY_AT` is within `ordo-crew-gate-quiet-minutes` of NOW.
  - `(ordo-crew-gate--merge ROOT BUNDLE-ID) -> state string`.
  - `(ordo-crew-gate--hand-back ROOT ITEM-ID WHY &optional TAIL) -> new item id`.
  - `(ordo-crew-gate--advance ROOT BUNDLE-ID)`: runs transitions until the bundle waits on a run, on the human, or closes. Task 2 handles `cut` and `merge`; Tasks 3 to 5 add the rest.
  - `;;;###autoload (ordo-crew-gate ROOT)`: interactive (`ordo-crew--read-root`), `user-error` without a gate; advances the open bundle, else cuts with FORCE.
- Bundle item: created with actor `"gate"`, owner `"human"`, title `Gate bundle: N items onto <trunk>`, `:base` the cut sha and `:base-branch` the trunk. Properties `GATE_STATE`, `GATE_TRUNK` (base sha), `GATE_ITEMS` (ids, space-separated, merge order), `GATE_HEAD` (the tree's HEAD after merging), `GATE_RUN` (integer, starts at 1).
- Merge commit message: `Merge branch '<branch>'` (the form `ordo-crew-board--merged-commit` already greps), merging the recorded `GATE_READY` sha with `--no-ff`.
- Hand-back item: actor `"gate"`, owner the ready item's FROM (the member who handed it to the checker), title `Gate: <original title>`, `:ref` the original's ref or its id, `:branch` and `:base`/`:base-branch` inherited, no `:parent` (`ordo-crew--insert-item` refuses a parent `gate` did not create). The original loses `GATE_READY` (line `returned by the gate: <why>`). The owner is nudged with `ordo-crew--nudge-text`.

- [ ] **Step 1: Write the failing tests**

```elisp
(ert-deftest gate-cut-waits-for-quiet ()
  (let ((ordo-crew-gate-quiet-minutes 10) (now (current-time)))
    (gate-test--ready root "b1" "x")
    (should-not (ordo-crew-gate--cut root now))
    (should (ordo-crew-gate--cut root (time-add now (* 11 60))))))
(ert-deftest gate-cut-now-ignores-quiet ()
  (let ((ordo-crew-gate-quiet-minutes 10))
    (gate-test--ready root "b1" "x")
    (should (ordo-crew-gate--cut root nil t))))
(ert-deftest gate-one-open-bundle-per-crew ()
  (should (ordo-crew-gate--cut root nil t))
  (gate-test--ready root "b2" "y")
  (should-not (ordo-crew-gate--cut root nil t)))
(ert-deftest gate-merges-in-closing-order-with-no-ff ()
  ;; ready b1 then b2; cut; merge
  (let ((b (gate-test--bundle root)) (tree (ordo-crew-gate--tree root)))
    (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1 id2)))
    (should (equal (crew-test--git-out tree "log" "--format=%s" "--first-parent" "-2")
                   "Merge branch 'b2'\nMerge branch 'b1'"))
    (should (equal (ordo-crew-gate--prop b "HEAD") (crew-test--git-out tree "rev-parse" "HEAD")))
    (should (equal (ordo-crew-gate--prop b "TRUNK") (crew-test--git-out root "rev-parse" "main")))
    (should (equal (plist-get b :owner) "human"))))
(ert-deftest gate-a-conflict-goes-back-and-leaves-the-bundle ()
  ;; b1 and b2 both write "x" with different content
  (let* ((b (gate-test--bundle root)) (back (car (ordo-crew-queue-list root "owner@my-app"))))
    (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1)))
    (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id2) "READY"))
    (should (equal (plist-get back :from) "gate"))
    (should (equal (plist-get back :branch) "b2"))
    (should (equal (plist-get back :ref) id2))
    (should (string-match-p "Rebase it onto main" (plist-get back :brief)))))
(ert-deftest gate-a-bundle-left-empty-closes ()
  ;; one ready branch that conflicts with a later commit on main
  (should (equal (plist-get (gate-test--bundle root) :state) "CANCELED")))
(ert-deftest gate-merges-the-checked-sha-not-the-branch-tip ()
  ;; ready b1, then commit "FAIL" on b1, then delete b1
  (should (equal (crew-test--git-out (ordo-crew-gate--tree root) "rev-parse" "HEAD^2") sha)))
(ert-deftest gate-never-writes-in-the-root-checkout ()
  (let ((head (crew-test--git-out root "rev-parse" "HEAD")))
    ;; cut and merge
    (should (equal (crew-test--git-out root "rev-parse" "HEAD") head))
    (should (equal (crew-test--git-out root "status" "--porcelain") ""))))
```

- [ ] **Step 2: Run** `bash test/run.sh`. Expected: FAIL, functions undefined.

- [ ] **Step 3: Implement** the Produces list. `cut` creates the bundle item, resets the tree to `ordo-crew-gate--base`, and sets state `merge`. `merge` resets the tree to `GATE_TRUNK` and merges each item's sha in `GATE_ITEMS` order (so a re-run after a crash repeats it exactly); on a non-zero merge it runs `git merge --abort`, hands the item back with why `conflict` and the brief `The gate could not merge branch <b> onto <trunk>: it conflicts. Rebase it onto <trunk>, then hand it to the checker again.` plus the merge output, and drops it from `GATE_ITEMS`. No item left: close the bundle CANCELED as `"human"` with reason `no branch merged`. Else write `GATE_HEAD` and go to state `check`.

- [ ] **Step 4: Run** `bash test/run.sh`. Expected: PASS.

### Task 3: Running the check, reading its result, and the cache

**Files:**
- Modify: `ordo-crew-gate.el`
- Test: `test/test-ordo-crew-gate.el`

**Interfaces:**
- Consumes: Task 2's `ordo-crew-gate--advance`, `ordo-crew-gate--hand-back`.
- Produces:
  - `(defvar ordo-crew-gate-runner nil)`: a function `(UNIT DIR ARGV RUN-DIR) -> symbol`, `systemd` or `process`, which starts ARGV in DIR. nil means `ordo-crew-gate--default-runner`.
  - `(ordo-crew-gate--default-runner) -> function`: `ordo-crew-gate--systemd-run` when `(executable-find "systemd-run")`, else `ordo-crew-gate--process-run`.
  - `(ordo-crew-gate--wrap ARGV RUN-DIR) -> argv`: `("sh" "-c" ordo-crew-gate--wrapper "ordo-gate" RUN-DIR . ARGV)`, where the pinned wrapper is
    `out=$1; shift; "$@" >"$out/output" 2>&1; code=$?; printf '%s\n' "$code" >"$out/exit.tmp" && mv "$out/exit.tmp" "$out/exit"`.
  - `(ordo-crew-gate--systemd-argv UNIT DIR WRAPPED) -> argv`: `("systemd-run" "--user" "--quiet" "--collect" "--unit" UNIT "--working-directory" DIR "--" . WRAPPED)`. `ordo-crew-gate--systemd-run` runs it with `call-process`; a non-zero exit falls back to `ordo-crew-gate--process-run` and logs why.
  - `ordo-crew-gate--process-run` starts WRAPPED with `make-process` (`:noquery t`) and records it in `(defvar ordo-crew-gate--processes (make-hash-table :test #'equal))` keyed by RUN-DIR.
  - `(ordo-crew-gate--unit-name ROOT BUNDLE-ID RUN) -> string`: `ordo-gate-<project>-<bundle-id>-<run>`, every character outside `[A-Za-z0-9_-]` replaced by `_`.
  - `(ordo-crew-gate--run-dir ROOT BUNDLE-ID RUN) -> directory`: `<gate dir>/runs/<bundle-id>-<run>/`, holding `output`, `exit` and, at await, `summary.txt`.
  - `(ordo-crew-gate--exit RUN-DIR) -> integer or nil` (one `file-exists-p` per call), `(ordo-crew-gate--tail RUN-DIR &optional N) -> string` (last N lines of `output`, N default 40).
  - `(ordo-crew-gate--start ROOT BUNDLE-ID KIND ARGV)`: KIND is the state the bundle waits in (`check`, `trunk`, `bisect`, `alone`, `after`); bumps `GATE_RUN`, records `GATE_STATE` KIND and `GATE_RUNNER`, then calls the runner with the tree as DIR.
  - Cache: `<gate dir>/cache.eld`, a printed alist `((KEY . CODE) ...)`. `(ordo-crew-gate--cache-key TRUNK SHAS) -> string` is TRUNK, a space, and the sorted SHAS joined by spaces. `(ordo-crew-gate--cache-get ROOT KEY) -> integer or nil`, `(ordo-crew-gate--cache-put ROOT KEY CODE)`. Only codes other than 125, 126 and 127 are stored.
  - `(ordo-crew-gate--could-not-run-p CODE)`: CODE is 125, 126 or 127.
  - `(ordo-crew-gate--park ROOT BUNDLE-ID QUESTION &optional EVIDENCE)`: `ordo-crew-queue-park` as actor `"human"` (the bundle's owner).
  - Test runner `gate-test--sync-run (unit dir argv run-dir)`: `call-process` of `(ordo-crew-gate--wrap argv run-dir)` in DIR, returns `process`.
- State `check` on a result: 0 goes to `await` (Task 5); could-not-run parks with `The check could not run (exit <code>). Last lines are in the evidence. (1) run it again; (2) reject the bundle` and evidence the `output` path; any other code with one item hands that item back (why `check failed`, brief with the run's tail and log path) and closes the bundle CANCELED; with several items goes to `trunk` (Task 4).

- [ ] **Step 1: Write the failing tests**

```elisp
(ert-deftest gate-wrapper-writes-output-and-exit ()
  (let ((dir (make-temp-file "run" t)))
    (gate-test--sync-run "u" dir '("sh" "-c" "echo hi; exit 3") dir)
    (should (= (ordo-crew-gate--exit dir) 3))
    (should (string-match-p "hi" (ordo-crew-gate--tail dir)))))
(ert-deftest gate-unit-name-is-safe ()
  (should (equal (ordo-crew-gate--unit-name "/x/my.app/" "c-1209-101010-ab12" 2)
                 "ordo-gate-my_app-c-1209-101010-ab12-2")))
(ert-deftest gate-systemd-argv ()
  (should (equal (ordo-crew-gate--systemd-argv "u" "/t/" '("sh" "-c" "s"))
                 '("systemd-run" "--user" "--quiet" "--collect" "--unit" "u"
                   "--working-directory" "/t/" "--" "sh" "-c" "s"))))
(ert-deftest gate-falls-back-to-a-process-without-systemd-run ()
  (cl-letf (((symbol-function 'executable-find) (lambda (p) (unless (equal p "systemd-run") "/bin/x"))))
    (should (eq (ordo-crew-gate--default-runner) #'ordo-crew-gate--process-run))))
(ert-deftest gate-green-bundle-awaits ()
  ;; ready b1 adding "x"; ordo-crew-gate-tick
  (let ((b (gate-test--bundle root)))
    (should (equal (ordo-crew-gate--prop b "STATE") "await"))
    (should (equal (plist-get b :state) "PARKED"))
    (should (= (gate-test--runs) 1))))
(ert-deftest gate-exit-125-parks-without-bisect ()
  ;; ready b1 adding SKIP and b2 adding "y"
  (let ((b (gate-test--bundle root)))
    (should (equal (plist-get b :state) "PARKED"))
    (should (equal (ordo-crew-gate--prop b "STATE") "check"))
    (should (string-match-p "could not run (exit 125)" (plist-get b :question)))
    (should (= (gate-test--runs) 1))))
(ert-deftest gate-a-missing-check-command-parks-and-blames-nobody ()
  ;; profile :check ("./no-such-check"); one ready branch
  (should (equal (plist-get (gate-test--bundle root) :state) "PARKED"))
  (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate"))
                        (ordo-crew-queue-list root "owner@my-app"))))
(ert-deftest gate-one-failing-branch-goes-back ()
  ;; ready b1 adding FAIL
  (let ((back (car (ordo-crew-queue-list root "owner@my-app"))))
    (should (equal (plist-get (gate-test--bundle root) :state) "CANCELED"))
    (should (equal (plist-get back :branch) "b1"))
    (should (string-match-p "Last 40 lines" (plist-get back :brief)))
    (should (= (gate-test--runs) 1))))
(ert-deftest gate-check-ignore-passes-without-a-run ()
  ;; profile :check-ignore ("docs/"); ready b1 adding docs/n.md
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "await"))
  (should (= (gate-test--runs) 0)))
(ert-deftest gate-an-unchanged-bundle-is-not-checked-twice ()
  ;; green bundle of b1; reject it (Task 5's decide), cut again
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "await"))
  (should (= (gate-test--runs) 1)))
(ert-deftest gate-125-is-never-cached ()
  (ordo-crew-gate--cache-put root "k" 125)
  (should-not (ordo-crew-gate--cache-get root "k")))
```

  `gate-an-unchanged-bundle-is-not-checked-twice` needs Task 5's reject: reject the green bundle, have the builder re-hand and the checker re-close the item at the same sha, cut again, and assert no new run. Write it here and expect it to pass after Task 5, or add it in Task 5.

- [ ] **Step 2: Run** `bash test/run.sh`. Expected: FAIL.

- [ ] **Step 3: Implement** the Produces list and `(ordo-crew-gate-tick ROOT &optional NOW)`: when an open bundle exists, advance it; else cut with NOW. In state `check`, before starting a run: when every path in `git diff --name-only GATE_TRUNK GATE_HEAD` starts with a `:check-ignore` prefix, the result is 0 with the note `passed by :check-ignore`; else a cache hit is the result; else start the run. A waiting state reads `ordo-crew-gate--exit` and, once present, stores the code in the cache under the key that run was for and dispatches.

- [ ] **Step 4: Run** `bash test/run.sh`. Expected: PASS.

### Task 4: Bisect

**Files:**
- Modify: `ordo-crew-gate.el`
- Test: `test/test-ordo-crew-gate.el`

**Interfaces:**
- Consumes: Task 3's `ordo-crew-gate--start`, cache, `ordo-crew-gate--park`, `ordo-crew-gate--hand-back`.
- Produces:
  - Pinned bisect script `ordo-crew-gate--bisect-script`, run through the wrapper as `("sh" "-c" SCRIPT "ordo-gate-bisect" GATE_HEAD GATE_TRUNK . CHECK)`:
    `git bisect start --first-parent "$1" "$2" && shift 2 && git bisect run "$@"; code=$?; git bisect reset; exit $code`.
  - `(ordo-crew-gate--first-bad RUN-DIR) -> sha or nil`: the sha before ` is the first bad commit` in `output`.
  - Property `GATE_CULPRIT`: the item id under test in state `alone`.
- Transitions:
  - `trunk`: the cached result for key `(cache-key GATE_TRUNK nil)`, else a run of CHECK on the tree reset to `GATE_TRUNK`. Failure parks `Trunk <short> fails the check on its own, so no branch is to blame. (1) run it again; (2) reject the bundle`. Pass resets the tree to `GATE_HEAD` and goes to `bisect`.
  - `bisect`: the first bad commit is a merge in the tree; its second parent is the culprit's sha, mapped to the item in `GATE_ITEMS` with that `GATE_READY`. No first bad commit (all skipped, or bisect aborted) parks with the output tail and the retry/reject options. A culprit that is the first item merged goes back at once. Otherwise go to `alone`: reset the tree to `GATE_TRUNK`, merge the culprit alone, and check (cache key `(cache-key GATE_TRUNK (list sha))`).
  - `alone` failing: hand the culprit back (why `check failed`), drop it from `GATE_ITEMS`, and re-cut the same bundle (state `merge` on the same `GATE_TRUNK`). Passing: park `The check fails only with <culprit branch> merged after <earlier branches>: they fail together. (1) run it again; (2) reject the bundle`, naming the culprit and every branch merged before it.

- [ ] **Step 1: Write the failing tests**

```elisp
(ert-deftest gate-bisect-finds-the-failing-branch ()
  ;; ready b1 ("x"), b2 (FAIL), b3 ("z"); tick until the bundle waits
  (let ((b (gate-test--bundle root)) (back (car (ordo-crew-queue-list root "owner@my-app"))))
    (should (equal (plist-get back :branch) "b2"))
    (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1 id3)))
    (should (equal (ordo-crew-gate--prop b "STATE") "await"))
    (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id2) "READY"))))
(ert-deftest gate-trunk-green-is-checked-once-per-trunk ()
  ;; two failing bundles in turn on the same main
  (should (eql (ordo-crew-gate--cache-get root (ordo-crew-gate--cache-key trunk nil)) 0))
  (should (= runs-for-second-bundle (+ bundle-runs bisect-runs alone-runs))))  ; no trunk run
(ert-deftest gate-broken-trunk-parks-and-blames-nobody ()
  ;; commit FAIL on main after the cut; b1 and b2 ready
  (should (string-match-p "fails the check on its own" (plist-get (gate-test--bundle root) :question)))
  (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate")) (ordo-crew-queue-list root "owner@my-app"))))
(ert-deftest gate-a-combined-failure-parks-with-both-branches ()
  ;; ready b1 adding "a", b2 adding "b": each alone passes
  (let ((q (plist-get (gate-test--bundle root) :question)))
    (should (string-match-p "b2" q)) (should (string-match-p "b1" q))
    (should (string-match-p "fail together" q))
    (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate")) (ordo-crew-queue-list root "owner@my-app")))))
(ert-deftest gate-bisect-reads-the-first-bad-commit ()
  ;; output file containing "0a1b2c3d... is the first bad commit"
  (should (equal (ordo-crew-gate--first-bad dir) "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567")))
```

- [ ] **Step 2: Run** `bash test/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the transitions above.
- [ ] **Step 4: Run** `bash test/run.sh`. Expected: PASS.

### Task 5: Await, decide, land and after-merge

**Files:**
- Modify: `ordo-crew-gate.el`
- Test: `test/test-ordo-crew-gate.el`

**Interfaces:**
- Consumes: everything above; `ordo-crew-queue-decide` (fires `decide` on the hook after its write); `ordo-crew-queue-done`.
- Produces:
  - `(ordo-crew-gate--summary ROOT BUNDLE-ID) -> file`: writes `summary.txt` in the run directory: per item its title and its `done by` reason line, then `git diff --stat GATE_TRUNK GATE_HEAD`, then `Check: exit <code>` (or `passed by :check-ignore`, or `cached`), the last 40 lines of output, and the log path.
  - Await park: question `Bundle <id>: <n> items onto <trunk>, check passed. Land it? (1) approve; (2) reject`, evidence the summary file (absolute; `ordo-crew-decide-item` opens it).
  - `(ordo-crew-gate--choice DECISION) -> 1, 2 or nil`: a leading `1` or `2` (the decide prompt's `1 — approve` form), or a first word `approve`, `retry`, `landed` (1) or `reject`, `close` (2), case-insensitive. nil re-parks the same question prefixed `Not understood: <decision>.`
  - `ordo-crew-gate--on-change` on `decide`: for a bundle item, dispatch by `GATE_STATE`: `await` 1 lands, 2 rejects; `stranded` 1 verifies, 2 rejects; a failed `after` 1 re-runs after-merge, 2 closes DONE; any other state 1 repeats that state's step with a new run, 2 rejects. Errors inside are caught and parked with the error text.
  - Reject: hand each item back to its builder (the item's FROM), with why `rejected` and the human's decision text as the brief, through the same hand-back helper the gate uses for a culprit (so it counts as a return, and over `ordo-crew-max-returns` it parks instead). Clear `GATE_READY` on each item, then close the bundle CANCELED as `"human"` with reason `rejected by the human`.
  - `(ordo-crew-gate--land ROOT BUNDLE-ID)`, state `land`, in this order:
    1. No remote (`git remote get-url` fails): go to `stranded`.
    2. Fetch `:remote`. Remote trunk equal to `GATE_HEAD`: the push already happened (resume after a crash), go to step 5.
    3. Remote trunk not equal to `GATE_TRUNK`: set `GATE_TRUNK` to it and go to `merge` (a re-cut that re-checks and parks for a new approval).
    4. `git push <remote> HEAD:refs/heads/<trunk>` in the tree. Refused: go to `stranded` with the push output.
    5. Write `GATE_LANDED` = `GATE_HEAD` on every item, then run `:after-merge` (state `after`, ARGV `:after-merge` followed by the item ids) or, without one, close the bundle DONE with reason `landed <short> on <remote>/<trunk>` (no `sha` word, so the done-time base check does not apply).
  - `stranded`: create branch `gate/<bundle-id>` at `GATE_HEAD` in ROOT (`git branch`, refusing to move an existing one), then park `Bundle <id> is approved but not on <trunk>: <push refusal or "this repository has no remote <remote>">. Land it with: <command>. (1) I landed it; (2) reject the bundle`. The command is `git push <remote> gate/<id>:<trunk>` after a refused push and `git merge --ff-only gate/<id>` (on trunk, in the root) without a remote. Choice 1 checks that `GATE_HEAD` is an ancestor of the local trunk or of the fetched `<remote>/<trunk>`; true continues at step 5, false re-parks with `Not landed yet.` prefixed.
  - `after` result: whatever the code, when the tree's HEAD has moved past `GATE_HEAD`, create branch `gate/after-<bundle-id>` there and an item FROM and owned by `"gate"`, title `After-merge commits of <bundle-id>`, base `GATE_HEAD`, closed DONE as `"gate"` with reason `sha <head>`, with `GATE_READY` written directly (a gate item has no checker). Code 0 closes the bundle DONE; any other parks `The after-merge command failed (exit <code>). (1) run it again; (2) close the bundle`.

- [ ] **Step 1: Write the failing tests.** `gate-test--bare (root) -> dir` clones ROOT bare, adds it as `origin`, and fetches.

```elisp
(ert-deftest gate-await-summary-lists-the-work ()
  (let ((text (with-temp-buffer (insert-file-contents (plist-get b :evidence)) (buffer-string))))
    (should (string-match-p (regexp-quote title1) text))
    (should (string-match-p "| DONE | branch b1 | sha " text))
    (should (string-match-p "1 file changed" text))
    (should (string-match-p "Check: exit 0" text))
    (should (string-match-p "(1) approve; (2) reject" (plist-get b :question)))))
(ert-deftest gate-approve-pushes-and-closes ()
  (ordo-crew-queue-decide root bid "1 — approve")
  (should (equal (crew-test--git-out bare "rev-parse" "main") head))
  (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
  (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root id1) "LANDED") head))
  (should (= (gate-test--runs) 1)))   ; approval on an unmoved trunk runs nothing
(ert-deftest gate-reject-returns-the-items-to-ready ()
  (ordo-crew-queue-decide root bid "2 — reject")
  (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
  (should (equal (mapcar (lambda (i) (plist-get i :id)) (ordo-crew-gate--waiting root)) (list id1))))
(ert-deftest gate-a-moved-trunk-re-cuts-and-asks-again ()
  ;; a second clone pushes commit "m" to bare main before the approval
  (ordo-crew-queue-decide root bid "1")
  (let ((b (ordo-crew-queue-get root bid)))
    (should (equal (crew-test--git-out bare "rev-parse" "main") moved))
    (should (equal (ordo-crew-gate--prop b "TRUNK") moved))
    (should (equal (ordo-crew-gate--prop b "STATE") "await"))
    (should (equal (plist-get b :state) "PARKED"))))
(ert-deftest gate-a-refused-push-leaves-a-branch-and-one-command ()
  ;; bare/hooks/pre-receive is "#!/bin/sh\nexit 1", executable
  (ordo-crew-queue-decide root bid "1")
  (let ((b (ordo-crew-queue-get root bid)))
    (should (equal (crew-test--git-out root "rev-parse" (format "gate/%s" bid)) head))
    (should (string-match-p (regexp-quote (format "git push origin gate/%s:main" bid)) (plist-get b :question)))
    (should (equal (crew-test--git-out bare "rev-parse" "main") trunk))))
(ert-deftest gate-no-remote-lands-locally-only ()
  (ordo-crew-queue-decide root bid "1")
  (should (string-match-p (regexp-quote (format "git merge --ff-only gate/%s" bid))
                          (plist-get (ordo-crew-queue-get root bid) :question)))
  (crew-test--git root "merge" "-q" "--ff-only" (format "gate/%s" bid))
  (ordo-crew-queue-decide root bid "1 — I landed it")
  (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE")))
(ert-deftest gate-after-merge-commits-become-the-next-bundle ()
  ;; :after-merge ("sh" "after.sh"); after.sh writes "$@" to landed.txt and commits it
  (ordo-crew-queue-decide root bid "1")
  (let ((next (seq-find (lambda (i) (equal (plist-get i :title) (format "After-merge commits of %s" bid)))
                        (ordo-crew-queue-list root))))
    (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
    (should (equal (crew-test--git-out root "show" (format "gate/after-%s:landed.txt" bid)) id1))
    (should (equal (ordo-crew-gate--prop next "READY") (crew-test--git-out root "rev-parse" (format "gate/after-%s" bid))))
    (should (equal (crew-test--git-out bare "rev-parse" "main") head))))
(ert-deftest gate-land-leaves-the-human-checkout-alone ()
  ;; root on main with an uncommitted edit to check.sh
  (ordo-crew-queue-decide root bid "1")
  (should (equal (crew-test--git-out root "rev-parse" "main") trunk))
  (should (equal (crew-test--git-out root "status" "--porcelain") " M check.sh")))
(ert-deftest gate-git-never-prompts ()
  (should (equal (cdr (ordo-crew-gate--git root "-c" "alias.p=!echo $GIT_TERMINAL_PROMPT" "p")) "0")))
(ert-deftest gate-an-unclear-decision-asks-again ()
  (ordo-crew-queue-decide root bid "maybe later")
  (should (string-match-p "\\`Not understood: maybe later\\." (plist-get (ordo-crew-queue-get root bid) :question))))
```

- [ ] **Step 2: Run** `bash test/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the Produces list.
- [ ] **Step 4: Run** `bash test/run.sh`. Expected: PASS, including `gate-an-unchanged-bundle-is-not-checked-twice` from Task 3.

### Task 6: The watch, restart, the gated check brief and the docs

**Files:**
- Modify: `ordo-crew.el` (`ordo-crew--watch`, `ordo-crew--intro`, `ordo-crew--brief-fingerprint` and its caller in `ordo-crew--item-closed`, new `ordo-crew--role-brief`, `ordo-crew-watch-mode` docstring)
- Modify: `ordo-crew-gate.el` (resume)
- Create: `crew/briefs/check-gated.md`
- Modify: `crew/briefs/HISTORY.md`, `test/test-ordo-crew.el` (`crew-test--brief-rule-labels` reads `check-gated` too), `README.org` (Crew section), `docs/crew-design.md` (both "does not manage git" passages, lines 293 and 387, and a short gate section)
- Test: `test/test-ordo-crew-gate.el`, `test/test-ordo-crew.el`

**Interfaces:**
- Produces:
  - `ordo-crew--watch`, inside its existing per-root loop and its own `condition-case` that messages and continues: `(when (ordo-crew--gated-p root) (require 'ordo-crew-gate) (ordo-crew-gate-tick root))`, with `declare-function`.
  - Resume in `ordo-crew-gate-tick`: a waiting state with no exit file and `GATE_RUNNER` `process` whose run directory has no live process in `ordo-crew-gate--processes` starts the same step again with the next run number, logging `restarted: the check ran inside Emacs and did not survive a restart`. `GATE_RUNNER` `systemd` with no exit file is left alone. State `land` resumes at `ordo-crew-gate--land` (step 2 makes a repeat safe). State `merge` repeats the merge.
  - `(defconst ordo-crew--gated-check-brief (expand-file-name "crew/briefs/check-gated.md" ordo-crew--package-dir))`.
  - `(ordo-crew--role-brief ROLE ROOT &optional OVERRIDE) -> string`: `(ordo-crew--brief ROLE OVERRIDE)`, followed by a blank line and the text of `ordo-crew--gated-check-brief` when ROLE is `"check"` and `(ordo-crew--gated-p ROOT)`. `ordo-crew--intro` uses it.
  - `(ordo-crew--brief-fingerprint SPEC ROOT)`: hashes `ordo-crew--role-brief`, so a gated checker's brief version differs.
  - `check-gated.md`: one labelled rule, `READ, DON'T RE-RUN:`. It says the crew has a gate that runs the whole check once per bundle, that this replaces "Run the tests yourself" above, and that the checker reads the change and runs only a test that proves a case it suspects, which it then names in its send-back.
  - `HISTORY.md` row: `| READ, DON'T RE-RUN (check-gated) | 2026-12-09 | Pearl crew: the checker re-ran the full suite the gate runs once per bundle | - |`.

- [ ] **Step 1: Write the failing tests**

```elisp
;; test-ordo-crew-gate.el
(ert-deftest gate-the-watch-ticks-gated-crews-only ()
  ;; ordo-crew--running-roots stubbed to (ROOT OTHER); OTHER has no profile;
  ;; ordo-crew-gate-tick stubbed to push its root onto TICKED; ordo-crew-archive-days nil
  (ordo-crew--watch)
  (should (equal ticked (list root))))
(ert-deftest gate-resumes-a-systemd-run-after-a-restart ()
  ;; runner returns 'systemd and runs nothing; tick; kill the queue buffer
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "check"))
  (write-region "0\n" nil (expand-file-name "exit" run-dir))
  (ordo-crew-gate-tick root)
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "await")))
(ert-deftest gate-re-runs-a-process-check-lost-in-a-restart ()
  ;; runner returns 'process and runs nothing; tick; clrhash ordo-crew-gate--processes
  (ordo-crew-gate-tick root)
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "RUN") "2"))
  (should (string-match-p "did not survive a restart" (string-join (plist-get (gate-test--bundle root) :log) "\n"))))
(ert-deftest gate-resumes-a-landing-cut-short ()
  ;; approve with a remote; then set GATE_STATE back to "land" by hand (crash after the push)
  (ordo-crew-gate-tick root)
  (should (equal (plist-get (gate-test--bundle root) :state) "DONE")))
(ert-deftest gate-a-tick-over-a-hand-edited-queue-changes-nothing ()
  ;; insert text into the queue buffer without saving; ordo-crew--running-roots stubbed to (ROOT)
  (ordo-crew--watch)                      ; does not signal
  (with-current-buffer (find-buffer-visiting (ordo-crew-queue-file root)) (revert-buffer t t t))
  (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") state-before)))
;; test-ordo-crew.el
(ert-deftest crew-a-gated-checker-reads-and-does-not-re-run ()
  ;; ordo-crew-profiles with :check for ROOT
  (should (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "check" "check@my-app" root)))
  (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "owner" "owner@my-app" root)))
  (let ((ordo-crew-profiles nil))
    (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "check" "check@my-app" root)))
    (should (string-match-p "Run the tests yourself" (ordo-crew--intro "check" "check@my-app" root)))))
(ert-deftest crew-the-gated-brief-has-its-own-fingerprint ()
  (should-not (equal (ordo-crew--brief-fingerprint '(:role "check") root)
                     (let ((ordo-crew-profiles nil)) (ordo-crew--brief-fingerprint '(:role "check") root)))))
```

  `crew-every-brief-rule-has-a-ledger-row` already fails once `check-gated.md` has a label with no row, after `crew-test--brief-rule-labels` lists `"check-gated"`.

- [ ] **Step 2: Run** `bash test/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the Produces list. Docs, in the same change:
  - `README.org` Crew section, one paragraph: a profile with `:check` gets a gate; `:check-ignore`, `:after-merge`, `:remote`; one approval per bundle through `ordo-crew-decide`; `M-x ordo-crew-gate` cuts at once; a refused push leaves `gate/<bundle>` and the command to land it; the gate never touches your checkout; checks run as `systemd-run --user` units when available.
  - `docs/crew-design.md`: both "does not manage git" sentences gain the exception (the gate writes only its own worktree under `ordo-crew-directory`, the remote trunk, and `gate/*` branches); a "The gate" section listing the states, the properties, the run directory layout and the cache file.
- [ ] **Step 4: Run** `bash test/run.sh`. Expected: PASS; report the summary line.

---

## Self-review

- Spec coverage: configuration (T1), readiness and its edge cases (T1), cut and merge (T2), check, result, `:check-ignore`, cache (T3), bisect incl. trunk-green cache and combined failure (T4), await, land, moved trunk, refused push, no remote, after-merge (T5), when the gate acts, restart, the gated brief, docs (T6). Hand-backs linked by ref and branch (T2).
- Every transition, both cache hits (`gate-an-unchanged-bundle-is-not-checked-twice`, `gate-trunk-green-is-checked-once-per-trunk`, plus the unmoved-trunk approval in `gate-approve-pushes-and-closes`), exit 125, moved trunk, refused push, no remote, after-merge commit and resume have named tests.
- Names checked across tasks: `ordo-crew-gate--prop`, `ordo-crew-gate--advance`, `ordo-crew-gate--start`, `ordo-crew-gate--park`, `ordo-crew-gate--hand-back`, `ordo-crew-gate-tick`, `ordo-crew-gate-runner`, `ordo-crew-queue-record-gate`, `ordo-crew--gated-p`.

## Rulings

- **R1 Lazy load, not a hard require.** `ordo-crew-gate.el` requires `ordo-crew-board` (for `ordo-crew-board--trunk`), and the board requires `ordo-crew`, so `ordo-crew.el` cannot require the gate at load. It loads the gate in `ordo-crew-start-profile` and in the watch tick, only for a gated root. Readiness is marked by the hook, which is installed when the gate loads; that happens at the latest when a gated profile starts, before any member can close an item.
- **R2 State lives in `GATE_*` properties**, read through one new `:gate` key on `ordo-crew--read-item` and written by one new `ordo-crew-queue-record-gate`. The queue has no generic property writer, and every existing writer checks an owner or a state that a closed item fails.
- **R3 The bundle is owned by `"human"` and created by `"gate"`.** `ordo-crew-queue-park` requires the actor to be the owner, so the gate parks and closes the bundle as `"human"`; its log reads "by human" for those lines. Approval is the `decide` verb on `ordo-crew-changed-hook`, so landing runs inside `ordo-crew-decide-item` with no change to the decide code.
- **R4 A ready item is one a member with role `check` closed.** The code's DONE owner is the checker; the hand-back goes to the item's FROM, the member that handed the work to the checker, because the design's "original item's owner" would otherwise be the checker itself.
- **R5 Returns are counted by branch, not ref.** `ordo-crew--returns` matches `:branch`. The hand-back carries both the original's ref and its branch, so it counts either way.
- **R6 A profile without `:check` shares the root's gate.** The design refuses "different :check values"; comparing nil too would refuse the common small-profile-of-a-full-profile setup that `ordo-crew-members` documents. Only two different non-nil values are refused.
- **R7 Exit codes 126 and 127 count as "could not run",** like 125. They are the shell's "not executable" and "not found" from the wrapper, and treating them as failures hands a branch back for a broken check command.
- **R8 The cut fetches and starts from `<remote>/<trunk>`** when the remote exists. Cutting from a stale local trunk would make nearly every approval a moved-trunk re-cut.
- **R9 The gate merges the recorded sha, not the branch tip,** with the message `Merge branch '<branch>'`, so it lands exactly what the checker passed and the board's merged check recognises it.
- **R10 Gate files live under `ordo-crew-directory`/`gate/`,** named after the queue file, so the tests' existing binding isolates them and no new defcustom is needed.
- **R11 The worktree is cleaned with `git clean -fd`, keeping ignored files,** so a check's build caches survive between bundles.
- **R12 A culprit found by bisect re-cuts the same bundle item** with the culprit dropped, and does not take in work that became ready meanwhile.
- **R13 The refused-push command is `git push <remote> gate/<id>:<trunk>`;** `git merge --ff-only gate/<id>` is used only without a remote. After a refusal the human's local merge would not reach the remote.
- **R14 The bundle closes without a `sha` field in its reason,** because the done-time base check would read it, and a re-cut moves the base.

## Design gaps (settled 2026-12-09)

1. **Rejecting a bundle** hands each item back to its builder with the human's text and clears its readiness (Scott: option a). See the Reject step in Task 5.
2. **A hand-back over `ordo-crew-max-returns`** parks on the human instead of handing back (my call, consistent with SECOND LOOK).
3. **Options on non-approval parks** are as listed in the provisional text: exit 125, broken trunk, inconclusive bisect and combined failure offer `(1) run it again; (2) reject the bundle`; a failed `:after-merge` offers `(1) run it again; (2) close the bundle`; a stranded bundle offers `(1) I landed it; (2) reject the bundle` (my call).
4. **`:after-merge` after a hand landing** runs too (my call).
5. **A failing `:after-merge`** parks with the output tail; commits it made still become `gate/after-<id>` (my call).
