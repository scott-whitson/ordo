#!/usr/bin/env bash
# Run every ERT suite in this directory. Exits non-zero if any suite fails.
set -uo pipefail
cd "$(dirname "$0")/.."
# No hardcoded machine-specific fallback here: each suite locates its own
# vec0 extension via test/ordo-test-vec0.el (ORDO_VEC0_PATH first, then a
# handful of common install locations) and skips itself cleanly, with a
# clear message, if it finds none. Only a user-supplied ORDO_VEC0_PATH that
# points nowhere is treated as a hard error -- that is a real mistake worth
# failing loudly on, not something to fall back away from; ordo-test-vec0.el
# also enforces this itself now, for a suite run directly rather than
# through this script.
if [ -n "${ORDO_VEC0_PATH:-}" ] && [ ! -f "$ORDO_VEC0_PATH" ]; then
  echo "ORDO_VEC0_PATH does not exist: $ORDO_VEC0_PATH" >&2
  exit 2
fi
fail=0

# Every temporary file of the run, the suites' own included, goes under one
# directory that is removed at exit.  A full run makes about 17,800 of them,
# and a machine that empties /tmp at boot deletes the leftovers before the
# user session can start.
TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/ordo-test.XXXXXX")" || exit 2
export TMPDIR
trap 'rm -rf "$TMPDIR"' EXIT

# `-Q' skips the init file, which is where `package-initialize' normally
# runs, so a suite's dependencies have to be reachable without it.  Locally
# they are (Nix puts them on the default load-path); elsewhere they are
# installed into `package-user-dir', so initialise it explicitly -- a no-op
# where no elpa directory exists.
emacs_args=(-Q -batch -L . --eval "(progn (require 'package) (package-initialize))")

# No suite may reach the operator's real database. `ordo-db-directory'
# defaults to ~/.config/emacs/ordo, and a test that calls `ordo-db' without
# `ordo-test-with-temp-db' opens THAT file: a schema init and a DELETE
# against the live index, and -- while a reindex holds the write lock --
# an intermittent `database is locked' failure, which is how this was
# found. Every suite starts with the directory pointed at a scratch one
# instead (a defcustom keeps a value already bound when it loads), and
# the run fails if anything was created there, so the test that did it
# is named rather than silently tolerated.
scratch_db="$(mktemp -d)"
emacs_args+=(--eval "(setq ordo-db-directory \"$scratch_db\")")

# The crew's queue files get the same treatment.  `ordo-crew-directory'
# defaults to ~/.config/emacs/ordo-crew/, and a suite that creates an item
# without binding it writes crew-root*.org there.
scratch_crew="$(mktemp -d)"
emacs_args+=(--eval "(setq ordo-crew-directory \"$scratch_crew/\")")
# The gate keeps its worktree and runs under ~/.local/state by default.
scratch_gate="$(mktemp -d)"
emacs_args+=(--eval "(setq ordo-crew-gate-directory \"$scratch_gate/\")")

# A chat buffer keeps its input ring under `ordo-shell-root-path', which
# defaults to `user-emacs-directory'.  Suites that open one write there.
scratch_shell="$(mktemp -d)"
emacs_args+=(--eval "(setq ordo-shell-root-path \"$scratch_shell/\")")

# Session transcripts default to ~/.local/share/ordo/sessions, which the
# operator's Emacs reads at startup and lists as sessions.  A save that
# outlives a test's own binding (a timer, a process sentinel) lands there.
scratch_sessions="$(mktemp -d)"
emacs_args+=(--eval "(setq ordo-session-directory \"$scratch_sessions/\")")
# A suite leaves sessions running in the registry, and the exit hook
# saves every one of those; a test of the hook calls it itself.
emacs_args+=(--eval "(with-eval-after-load 'ordo-session (remove-hook 'kill-emacs-hook #'ordo-session--save-running))")

# Likewise no suite may read the operator's configuration file
# (~/.config/ordo/config.eld, see `ordo-config-file'): it would replace the
# index plan, collections, scopes and embedder the suites assume with
# whatever this machine uses. A path that cannot exist makes every
# `ordo-config-load' a no-op; a suite that wants a file passes its own.
export ORDO_CONFIG=/nonexistent/ordo-test-config.eld

# Byte-compile gate. A missing `require' can leave every ERT suite green
# -- phase 4's header line shipped broken exactly that way, because
# nothing in the package required `ordo-index' and six suites did not
# care. Warnings are errors here: this gate exists to catch the class,
# not to be negotiated with.
echo "== byte-compile"
bclog="$(mktemp)"
emacs "${emacs_args[@]}" -f batch-byte-compile ordo*.el >"$bclog" 2>&1
bcstatus=$?
rm -f ./*.elc
if grep -q 'Warning:' "$bclog" || [ "$bcstatus" -ne 0 ]; then
  cat "$bclog" >&2
  echo "byte-compile gate FAILED" >&2
  fail=1
fi
rm -f "$bclog"
total_tests=0
unisolated=()
skipped=0
log="$(mktemp)"
# Suite files as arguments run only those, and ORDO_TEST_SELECTOR narrows
# them to the matching tests, so one test never needs a bare `emacs
# -batch', which skips every scratch directory above.
suites=("$@")
[ ${#suites[@]} -gt 0 ] || suites=(test/test-*.el)
run=(-f ert-run-tests-batch-and-exit)
[ -z "${ORDO_TEST_SELECTOR:-}" ] ||
  run=(--eval "(ert-run-tests-batch-and-exit \"$ORDO_TEST_SELECTOR\")")
# One hung suite would otherwise stop the whole gate with no result.  The
# slowest suite takes about 30 seconds, so the default leaves a wide
# margin; ORDO_TEST_TIMEOUT sets another limit, in seconds.  A suite that
# ignores the first signal is killed ten seconds later.
limit="${ORDO_TEST_TIMEOUT:-600}"
timed_out=()
for f in "${suites[@]}"; do
  echo "== $f"
  timeout -k 10 "$limit" \
    emacs "${emacs_args[@]}" -l test/stub-embedder.el -l "$f" "${run[@]}" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  [ "$status" -eq 0 ] || fail=1
  # `timeout' exits 124 when it stopped the suite.  137 is a kill: by
  # `timeout' when the suite ignored the first signal, or by the kernel
  # when memory ran out, and the status does not say which.
  if [ "$status" -eq 124 ]; then
    echo "$f TIMED OUT after ${limit}s and was stopped (ORDO_TEST_TIMEOUT sets the limit)" >&2
    timed_out+=("$f")
  elif [ "$status" -eq 137 ]; then
    echo "$f was KILLED (past the ${limit}s limit, or out of memory)" >&2
    timed_out+=("$f")
  fi
  if [ -n "$(ls -A "$scratch_db")" ]; then
    echo "$f opened the default ordo database (use ordo-test-with-temp-db)" >&2
    unisolated+=("$f")
    fail=1
    rm -rf "${scratch_db:?}"/*
  fi
  if [ -n "$(ls -A "$scratch_crew")" ]; then
    echo "$f wrote to the default crew directory (bind ordo-crew-directory)" >&2
    unisolated+=("$f")
    fail=1
    rm -rf "${scratch_crew:?}"/*
  fi
  # Files only: every chat buffer makes the empty images/ cache directory.
  if [ -n "$(find "$scratch_sessions" -type f)" ]; then
    echo "$f wrote a file to the default session directory (bind ordo-session-directory)" >&2
    unisolated+=("$f")
    fail=1
    rm -rf "${scratch_sessions:?}"/*
  fi
  if grep -q '^SKIP:' "$log"; then
    skipped=$((skipped + 1))
  else
    # last "Ran N tests" line in this suite's own output, not a stray
    # match from an earlier suite -- each suite gets a fresh $log.
    n=$(grep -oP 'Ran \K[0-9]+(?= tests)' "$log" | tail -1)
    total_tests=$((total_tests + ${n:-0}))
  fi
done
# A suite skipped for want of a vec0 extension still exits 0 -- on
# purpose, that is not a failure -- so without this line, running 83 of
# 149 tests and running all 149 print exactly the same "exit 0" and are
# not otherwise distinguishable from the shell's own exit status alone.
echo "---"
for f in "${unisolated[@]}"; do echo "unisolated suite: $f"; done
for f in "${timed_out[@]}"; do echo "timed out or killed suite: $f"; done
# A skip means the suites that cover the index, search and tool surfaces
# did not run while the run still passed. ORDO_REQUIRE_VEC0=1 turns any skip
# into a failure, for a run that must cover them.
if [ "${ORDO_REQUIRE_VEC0:-}" = 1 ] && [ "$skipped" -gt 0 ]; then
  echo "ORDO_REQUIRE_VEC0=1 and ${skipped} suite(s) skipped" >&2
  fail=1
fi
echo "ordo test summary: ${total_tests} test(s) run across $(( ${#suites[@]} - skipped )) suite(s), ${skipped} suite(s) skipped (no vec0 extension found), exit ${fail}"
exit "$fail"
