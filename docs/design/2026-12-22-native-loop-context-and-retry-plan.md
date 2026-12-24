# Plan: the native loop's context, history, retry and distill

Implements `2026-12-22-native-loop-context-and-retry.md` (the design). Its
requirement numbers (R1.1 and so on) are used below. The design is the
authority; this plan only orders the work.

Each task lands as its own commit, one concern each, and each ends with the
gate: `bash test/run.sh`, reporting its last line. A task that changes
behaviour updates `README.org` in the same commit, as AGENTS.md requires.
No task is committed until Scott asks.

The order follows the dependencies:

| Task | Depends on | Why it comes here |
|---|---|---|
| 1. Baseline count for the pass rule | nothing | R5.3 needs two weeks of data from before the rule |
| 2. Result cap and `:full` | nothing | Parts 2 and 3 point at full outputs |
| 3. `history` tool | 2 | It reads the `full` key |
| 4. Retry wrapper | nothing | Part 6's distill requests go through it |
| 5. Trim before summarize | 2, 3 | Stubs and markers point at `history` |
| 6. Distill before compaction | 4, 5 | It runs where task 5 decides a summary is needed |
| 7. TAMPERING rule | 1 | It must land after the baseline is taken |
| 8. Close-out | all | Restart note and the design's "As built" |

## 1. Baseline count for the pass rule (R5.3)

- [x] From the crew queue and the gate's archive, list the items the
      `check` role passed during the 14 days before task 7 lands, and
      whose diff touches an existing test assertion: a changed or removed
      line containing `should`, `assert` or `expect` in a file under
      `test/`.
- [x] Record the count, the item ids and the date range in a "Pass rule
      baseline" section of this plan.

Check: the section exists, with the counting command written beside the
count so the after-count can use the same one.

## 2. Result cap and `:full` (R1.1 to R1.4)

- [x] Add the constant `ordo-native-result-cap` (20,480) to
      `ordo-native.el`. Make `ordo-native--output-limit` return
      `(min (* 3 (/ window 4)) ordo-native-result-cap)`.
- [x] In `ordo-native-tools--process`, compute the capture cap as
      `(* 4 ordo-native-tools--default-cap)` regardless of LIMIT.
- [x] Make `ordo-native-tools--result` add `:full TEXT` to its plist when
      `ordo-native-tools-cut` shortened the text. Check that every result
      path goes through it: MCP results in `ordo-native-mcp.el`, web
      results and delegate answers. Any path that does not is changed to
      go through it.
- [x] Add the wrapper from R1.2 in `ordo-native--run-call`. It rewrites the
      cut line to name the call id and point at `history`. Leave
      `ordo-native-tools-cut` unchanged.
- [x] Make `ordo-native--log` write `full` on the tool-result record when
      the result carries `:full`.
- [x] Tests in `test/test-ordo-native.el`: a 100 KB shell output enters the
      messages at no more than 20,480 characters with the call id in the
      cut line, and the log line for that result holds all 100 KB under
      `full`. An uncut result's log line has no `full` key.
- [x] Test in `test/test-ordo-native-tools.el`: a process whose LIMIT is
      small still captures up to the 1,000,000-character cap.

## 3. The `history` tool (R3.1 to R3.5)

- [x] Define `history` beside the other built-in tools in
      `ordo-native-tools.el`. It has the two argument shapes from R3.2 and
      no path argument. Add it to the tool list and to
      `ordo-native-tools--names`. The collision check in
      `ordo-native-mcp.el` reads the names, so it covers `history` with no
      edit.
- [x] Add `history` to the read-only branch of `ordo-native-tools-asks-p`
      (`ordo-native-tools.el:301`).
- [x] Implement the reader on top of `ordo-native-log-read`: the call-id
      form finds the result record and returns `full`, or `content` when
      `full` is absent. The messages form returns the logged messages from
      before the latest `compact` or `trim` record, rendered with
      `ordo-native--render` and filtered by PATTERN. Both forms page by
      OFFSET and LIMIT, and each page stays under the R1.1 cap.
- [x] An unknown call id, or a log that cannot be read, gives an error
      result naming which (R3.4).
- [x] Add the R3.5 sentence to `ordo-native-system-prompt`.
- [x] Update the test that asserts the exact tool names.
- [x] Tests: a full output is returned by call id; an old-style record with
      no `full` returns its content; an unknown id is an error result; the
      tool does not ask in ask mode; the pattern filter returns only
      matching messages.
- [x] `README.org`: the native tools list and what `history` reads.

## 4. Retry wrapper (R4.1 to R4.6)

- [x] In `ordo-native-api.el`, add `:retry-after` (seconds, or nil) to the
      `on-error` plist, read from `plz-response-headers` on an HTTP error.
- [x] In `ordo-native.el`, add one function that wraps
      `ordo-native-api-chat` for a session. On an error before anything
      has streamed, with a code from R4.1, it posts a notice and starts a
      timer for the wait (2, 8, then 30 s, or `Retry-After` when it is at
      most 120 s). It resends through `ordo-native--live`. After the third
      retry, or for any other error, it calls the caller's `on-error` as
      today.
- [x] Route the turn request in `ordo-native--send` and the summary request
      in `ordo-native--summarize` through the wrapper.
- [x] Keep the timer on the session's state, and stop it with
      `cancel-timer` in `ordo-native--close-turn`.
- [x] Extend `test/fake-openai-server.el` so a step can send a response
      header (for `Retry-After`), if its `(:http STATUS BODY)` step cannot
      already.
- [x] Tests in `test/test-ordo-native.el`. The server answers 503 twice and
      then streams a reply, and the turn completes after two notices. A 400
      ends the turn with no retry. An error after the first streamed chunk
      is not retried. A cancel during the wait sends no further request.
      `Retry-After: 1` sets the wait to 1 s. Bind the waits to small values
      in the tests through a variable, so the suite does not sleep for
      40 s.
- [x] `README.org`: what a native session does on a provider error.

## 5. Trim before summarize (R2.1 to R2.8)

- [x] In `ordo-native-context.el`, add a pure function that takes the older
      part, the protected head and a target in tokens, and returns the
      trimmed messages plus a description of what was trimmed. Step 1
      stubs old tool results, oldest first, and stops once under the
      target. Step 2 collapses middle exchanges into one marker, and stops
      the same way.
- [x] In `ordo-native--send`, at the threshold, compute the trim. If it is
      enough, apply it, log a `trim` record, post the R2.6 notice and send
      with COMPACTED non-nil. Otherwise discard it and call
      `ordo-native--compact` as today.
- [x] Define the `trim` record's shape so that replaying it reproduces the
      live history. Make `ordo-native-log-read` apply it in order with the
      `compact` records.
- [x] Change `ordo-native--summary-failed`. Except on a cancel, it applies
      and logs the full trim, posts the R2.7 notice and continues the turn.
      The turn stops with `context` only when even that does not fit
      (R2.8).
- [x] Tests in `test/test-ordo-native-context.el` for the pure function:
      protected messages are never changed; stubs keep the tool name, call
      id and size; the function stops as soon as it is under the target.
- [x] Tests in `test/test-ordo-native.el`. A history over the threshold,
      whose tool results alone exceed it, is trimmed and the fake server
      receives no summary request. A summary answered with an error leads
      to a trim and a turn that continues. A resumed session's history
      equals the live session's after a trim.
- [x] `README.org`: the compaction section.

## 6. Distill before compaction (R6.1 to R6.8)

- [x] Add the `defcustom` `ordo-native-distill-at-compaction` (default `t`)
      to `ordo-native.el`.
- [x] Add the predicate from R6.1: the option is on,
      `ordo-native-mcp-unidex` returns a running server,
      `ordo-session-crew` is nil, and the session is no `:child` in
      `ordo-native-delegate--live`.
- [x] At the start of `ordo-native--compact`, when the predicate holds, run
      the distill round. It sends the current messages, the same tool
      list, and the distill instruction as a final user message, through
      the task 4 wrapper. Tool calls run through the normal dispatch, but
      a call to anything other than `mcp__unidex__*` is answered with the
      R6.3 "not run" text. Stop after 5 rounds of tool calls.
- [x] Keep the round's messages out of `:messages`. Log them under a
      `distill` record, which `ordo-native-log-read` skips when it builds
      the history. Let the tool calls reach the transcript as entries, as
      any call does.
- [x] Afterwards, count `unidex_remember` calls with the existing counter
      in `ordo-sessions.el`, and post the R6.6 notice. On a failure or at
      the round limit, post the R6.5 notice and compact anyway. On a
      cancel, end the turn and do not compact.
- [x] Write the distill instruction with the R6.7 criteria and examples.
- [x] Tests in `test/test-ordo-native-mcp.el`, with `fake-mcp-server.py`
      playing unidex. A summary compaction sends one distill round before
      the summary request. `unidex_remember` runs, and a `shell` call in
      that round gets "not run". The history after the round equals the
      history before it. A crew session, a delegated child and a session
      without unidex send no distill round. A failed distill still
      compacts. A cancel in the round does not compact. A trim alone sends
      no distill round.
- [x] `README.org`: distill at compaction, the option, and that crew
      sessions are excluded.

## 7. The TAMPERING rule (R5.1 to R5.3)

- [x] Add the TAMPERING rule to `crew/briefs/check.md`, worded as R5.1,
      including its cases on each side.
- [x] Add the row to `crew/briefs/HISTORY.md`, dated the day it lands, with
      the task 1 baseline cited in "Why".
- [x] Write a dated line in this plan for the day 14 days after landing,
      when the after-count is taken with the task 1 command.

      After-count due 2027-01-07, counting 2026-12-24 to 2027-01-06, if
      the rule lands on 2026-12-24. Move both dates if it lands later.

Check: the gate passes. Its ledger test fails a brief label that has no
row.

## 8. Close-out

- [x] Add an "As built" section to the design. It lists any departure from
      the requirements, with the reason for each.
- [x] Hand-off note: Scott's Emacs needs a restart, because of the new
      `defcustom` and the new constant. The `ordo-serve` daemon needs no
      restart, because retrieval is untouched.
- [ ] Fourteen days after task 7: take the after-count and compare it with
      the bar. Record pass or fail in the design's "As built" and in the
      HISTORY row. On a fail, remove the label from `check.md`.

## Pass rule baseline

Taken 2026-12-24 on whistle, in `~/projects/work/pearl-platform`, over
`main` from 2026-12-10 to 2026-12-23. The pearl crew is the only crew with
history. Its gate fast-forwards `main`, so the item branches are not
ancestors of `main`. An item is therefore identified by the number that
starts its commit subjects on `main` (`501: ...`). Commits with no item
number (Scott's own) are not counted. A landed item has passed its check.

- Items landed: 69.
- Items whose diff removed or changed an assertion line in a test file:
  27. The items, with the count of such lines: 430 (1), 431 (32),
  432 (22), 433 (4), 440 (4), 442 (1), 443 (1), 444 (2), 446 (4),
  447 (1), 452 (2), 453 (8), 457 (24), 458 (1), 459 (15), 461 (3),
  462 (11), 463 (2), 465 (4), 467 (9), 468 (32), 471 (1), 476 (6),
  479 (13), 485 (10), 486 (10), 501 (2).

The count is broad on purpose. It includes assertions an item rewrote
because the item asked for new behaviour. The after-count uses the same
command, and the bar is judged on the check notes of the items it finds.

Command (run in the pearl repository, with the dates moved for the
after-count):

```bash
git log main --since='2026-12-10 00:00' --until='2026-12-24 00:00' --no-merges -p \
    --format="@@C %h %s" -- "*test*" | awk '
/^@@C /{ item=""; if (match($0,/^@@C [0-9a-f]+ [0-9]+[:,]/)) {
    s=substr($0,RSTART,RLENGTH); split(s,a," "); item=a[3]; sub(/[:,]$/,"",item)}; next }
/^--- /{next}
/^-/{ if (item!="" && $0 ~ /assert|expect\(|should|pytest\.raises|toBe|toEqual|toHave/) c[item]++ }
END{ for (k in c) print k, c[k] }' | sort -n
```

## Out of scope

Everything in the design's non-goals: non-blocking `delegate`, a Python
kernel, an MCP tool index, ACP sessions, distill in crew sessions, and a
log size cap.
