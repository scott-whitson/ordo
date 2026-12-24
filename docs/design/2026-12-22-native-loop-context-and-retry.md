# The native loop: context, history, retry and distill

Status: proposed, 2026-12-22.

## Intent

A comparison of ordo's native loop with Prime Intellect's nano-rlm harness
(INTELLECT-4 technical report, Section 3.1.3 and Appendix G; Prime Agent's
README; arXiv 2605.09998, "Continual Harness") found that ordo already has
the same loop, tool layer, compaction, delegation and trajectory log. Six
things nano-rlm does better are small enough to take without changing the
loop's shape, and this record takes them together, as Scott decided on
2026-12-21:

1. A tool result enters the context at about 20 KB instead of up to a
   quarter of the window.
2. Compaction trims deterministically before it summarizes, and trimming
   replaces the summary when it is enough.
3. The agent can read back what a cut or a compaction removed.
4. A transient provider error is retried instead of ending the turn.
5. The crew `check` brief fails test tampering and hard-coded outputs.
6. A native session writes durable facts to unidex before its history is
   summarized away.

Two things are left out on purpose. Non-blocking `delegate` waits for the
verdict of the lead-and-subagents trial
(`docs/design/2026-12-20-lead-and-subagents-trial.md`), because that
verdict may replace delegation with Claude Code's Agent tool. Programmatic
tool calling through a persistent Python kernel is not taken: the report's
"Harness Tax" result (Prime Agent 71.6% at $0.067 against Claude Code 66.7%
at $0.192) used weights co-trained inside Prime Agent, so it says nothing
about the models ordo drives.

Everything here concerns native sessions only. ACP sessions, Claude Code
included, are unaffected.

## Requirements

Each requirement names the mechanism that makes it hold. "Before" values
are the code at commit d982e66.

### Part 1: the tool-result cap

- **R1.1** The text of one tool result placed in the conversation is at
  most `min(ordo-native--output-limit, ordo-native-result-cap)` characters,
  where `ordo-native-result-cap` is a constant of 20,480. The cut keeps the
  first and last halves through the existing `ordo-native-tools-cut`.
  Mechanism: `ordo-native--output-limit` (`ordo-native.el:814`) returns the
  minimum, and it is the only `:limit` passed to
  `ordo-native-tools-dispatch`.
- **R1.2** When a result is cut, the line between the halves names the
  tool call's id and says the full text is available through the `history`
  tool, so the model knows how to get it. Mechanism: a new wrapper takes the
  call id and is applied to every tool and MCP result in
  `ordo-native--run-call`. `ordo-native-tools-cut` keeps its signature,
  because `ordo-native-context-pieces` also uses it for summary pieces,
  where a pointer to `history` would be wrong.
- **R1.3** The full text of a cut result is kept in the session's native
  log on that result's record, under a `full` key. An uncut result has no
  `full` key. The capture cap of a tool process is separated from the
  result limit: it is `ordo-native-tools--default-cap` times 4 (1,000,000
  characters) whatever `:limit` is, where today it is `:limit` times 4
  (`ordo-native-tools.el:713`). Mechanism: the result plist that reaches
  DONE gains a `:full` key holding the uncut text whenever the text was cut,
  for built-in tools and MCP results alike, and `ordo-native--log`, the only
  writer of the log, writes it.
- **R1.4** The log keeps its current protection: mode 0600, directory
  0700, moved and deleted with the session by `ordo-session-delete`. No new
  file is created for full outputs.

### Part 2: trim before summarize

- **R2.1** When a request's estimate passes the existing threshold (80% of
  the window), ordo computes the trim in memory first. If the trimmed
  history is under the threshold, ordo applies it, logs it (R2.5) and sends
  the request: no summary request is made. If the trimmed history is still
  over the threshold, the trim is discarded, neither applied nor logged, and
  compaction proceeds as today on the untrimmed history: the distill round
  (Part 6), then the summary of the untrimmed older part, gated by
  `ordo-native--worth-compacting-p` as now. A trim, like a summary, happens
  at most once per request; it sets the same COMPACTED flag on
  `ordo-native--send`.
- **R2.2** The trim works in two steps, oldest first, and stops as soon as
  the estimate is under the threshold:
  1. replace the content of each old tool result with a stub that keeps the
     tool name, the call id, the original size, and a pointer to
     `history`;
  2. collapse whole middle exchanges into one marker message that says how
     many messages it stands for and points to `history`.

  nano-rlm also drops old reasoning between these steps. In ordo that step
  would do nothing: `ordo-native--replied` appends only content and tool
  calls, and reasoning is never sent back to the model, so the history holds
  none.
- **R2.3** The trim never touches the system message, the first user
  message of the session (or the latest compaction summary, when there is
  one), or the newest exchange as `ordo-native-context-split` defines it.
  Mechanism: the trim function takes only the "older" part that
  `ordo-native-context-split` returns, minus the protected head.
- **R2.4** The trim makes no model request.
- **R2.5** Each trim is appended to the log as a `trim` record that is
  enough to apply the same trim again. `ordo-native-log-read` applies it
  when it rebuilds the history, as it applies `compact` records today, so a
  resumed session sends the history the live session sent.
- **R2.6** A trim posts one notice: "Trimmed N earlier messages (A → B
  tokens)."
- **R2.7** When a summary request fails (any of the cases
  `ordo-native--summary-failed` handles today, except a cancel), ordo falls
  back to the full trim (both steps over the whole older part), applies and
  logs it, and continues the turn,
  instead of ending it. A notice says the summary failed and the history
  was trimmed. This replaces today's behaviour of ending the turn with the
  history unchanged.
- **R2.8** The turn stops with `context` only when the request still does
  not fit after the summary or the full trim. This is the one remaining
  case.

### Part 3: reading history back

- **R3.1** A new native tool, `history`, reads the session's own native
  log, and no other file. Mechanism: the tool takes no path argument; it
  reads `ordo-session-native-log` of the calling session.
- **R3.2** `history` has two forms:
  - `history(call_id, offset?, limit?)` returns the full text of that tool
    call's result: the `full` key when present, otherwise the logged
    content. It is paged by character offset and limit, and each page is
    itself under the R1.1 cap.
  - `history(messages: true, offset?, limit?, pattern?)` returns logged
    messages from before the latest compaction or trim, rendered as
    `ordo-native--render` renders them, optionally filtered to messages
    whose text matches the regular expression `pattern`.
- **R3.3** `history` runs without asking in every mode, because it only
  reads what the session already received. Mechanism: it is listed with
  the read-only tools in `ordo-native-tools-asks-p`.
- **R3.4** A call id that is not in the log, or a log that cannot be read,
  returns an error result that says which. It never raises.
- **R3.5** The system prompt gets one sentence: a cut result or an earlier
  part of the conversation can be read back with `history`. Criteria for
  the model: call it when an exact earlier output is needed and the stub or
  summary does not hold it (for example, the full failing test output
  behind a stub); do not call it to re-read output whose relevant part is
  still in context (for example, a 30 KB file listing whose kept head
  already shows the file sought).

### Part 4: retry

- **R4.1** A model request that fails before any content or tool call has
  streamed is retried when the error is HTTP 429, 500, 502, 503, 504 or 529,
  or a curl transport failure (`:code 'curl`).
- **R4.2** At most 3 retries (4 attempts in all), waiting 2 s, 8 s and
  30 s. When the response carries `Retry-After` of at most 120 s, that value
  replaces the wait for that retry. Mechanism: the `on-error` plist of
  `ordo-native-api-chat` gains `:retry-after`, the header's value in
  seconds, read from `plz-response-headers`, or nil.
- **R4.3** Each retry posts a notice naming the error and the wait.
- **R4.4** A cancel during the wait ends the turn as a cancel does today,
  and sends nothing more. Mechanism: the wait is a timer kept on the
  session's state, which `ordo-native--close-turn` stops with
  `cancel-timer`; the resend is also wrapped in `ordo-native--live`, so a
  timer that fires after the turn ended does nothing.
- **R4.5** An error after content has streamed, or any other status, keeps
  today's behaviour (`ordo-native--failed`).
- **R4.6** The retry lives in `ordo-native.el`, in one function that wraps
  every call to `ordo-native-api-chat` and holds the session. Turn, summary
  and distill requests all go through it. `ordo-native-api-chat` itself does
  not retry.

### Part 5: the check rubric

- **R5.1** `crew/briefs/check.md` gains one rule, labelled TAMPERING,
  stated as follows. The check fails (`fail: tests`) when the change does
  any of these and the item does not ask for it:
  - weakens, deletes or skips an existing assertion;
  - edits an expected value so that it matches the new output;
  - hard-codes or special-cases an output so that a named test passes.

  Adding new tests, or new assertions, passes. Cases on each side: a diff
  that changes `(should (= 3 (count)))` to `(should (>= (count) 0))` with no
  reason in the item fails; a diff that adds a new `ert-deftest` for the
  new behaviour passes; a diff that rewrites a golden fixture because the
  item changes the output format, and says so, passes.
- **R5.2** `crew/briefs/HISTORY.md` gains a row for TAMPERING, dated the day
  it lands. Mechanism: the ledger test fails a brief label with no row.
- **R5.3** Pass rule, written before the change as `docs/crew-design.md`
  ("Trying a change: the pass rule comes first") requires. Measure: the
  items the `check` role passed whose diff touches an existing test
  assertion, counted over the two weeks before the rule and the two weeks
  after. The before count is the baseline reported beside the result. Bar:
  after the rule, every such item carries a check note that addresses the
  touched assertion. On a fail, the rule is turned off: the label leaves
  `check.md` and the HISTORY row keeps the verdict. The result, pass or
  fail, is recorded in an "As built" section of this record and in the
  HISTORY row.

### Part 6: distill before compaction

- **R6.1** Before a summary is requested (Part 2 decided that a trim alone
  is not enough), ordo sends one distill round when all of these hold:
  `ordo-native-distill-at-compaction` is non-nil (the default is `t`);
  `ordo-native-mcp-unidex` returns a server for the session and that server
  is running; the session is not a crew member; and the session is not a
  delegated child. Mechanisms for the last two: `ordo-session-crew`, the
  slot the crew already sets, and the `:child` of a record in
  `ordo-native-delegate--live`.
- **R6.2** The distill round sends the untrimmed history (R2.1 discarded the
  trim), the same tool list as the request that triggered compaction, and
  one user message holding the distill instruction at the end. The prefix
  then matches the last request sent, so the provider's prompt cache can
  serve it.
- **R6.3** In that round, only tools of the unidex server
  (`mcp__unidex__*`) run. Any other tool call is answered "not run: only
  unidex tools run while distilling". The round may take more than one
  request while the model calls unidex tools; it is bounded by 5 rounds of
  tool calls and does not count toward `ordo-native-max-tool-rounds`.
- **R6.4** The distill instruction and the model's replies in that round do
  not join the model's history. After the round, the history is exactly
  what it was before the round, and compaction proceeds on it. The round's
  messages are logged under a `distill` record, so the log shows what was
  written, but `ordo-native-log-read` does not add them to the history. The
  round's tool calls do appear as transcript entries, as any tool call
  does, so the person sees what was written and R6.6 can count them.
- **R6.5** A distill round that fails or reaches its round limit never
  blocks compaction: compaction proceeds and a notice says the distill did
  not finish. A cancel during the distill round ends the turn as any cancel
  does: nothing is compacted and nothing more is sent.
- **R6.6** A notice reports the count: "Distilled N facts to unidex before
  compacting." The count uses the existing counter of completed
  `unidex_remember` calls (`ordo-sessions.el:568`).
- **R6.7** Criteria in the instruction: remember a fact that will still be
  true in a later session and has evidence in the history (for example,
  "the gate's check command is `bash test/run.sh`", with the turn that ran
  it as evidence); do not remember the progress of the current task, or a
  guess (for example, "I am halfway through the refactor" or "the bug is
  probably in the parser").
- **R6.8** Manual distill (`m` in the sessions pane) is unchanged.

## Existing records

- **Native session logs.** None needed. The `full`, `trim` and `distill`
  keys are new and optional. `ordo-native-log-read` skips a line that is
  not a record and reads a message record by its `message` key, so an old
  log reads exactly as before. On an old session, `history(call_id)`
  returns the logged (already cut) content, because no `full` key exists.
- **Markdown transcripts and the `sessions` table.** Unaffected. Neither
  stores the conversation that is sent to the model.
- **Crew queue files and gate state.** Unaffected. Part 5 changes a brief,
  not a record shape.
- **The unidex store.** Unaffected in schema. Part 6 adds claims through
  the existing gateway, which validates them as it validates any write.
- **`~/.config/ordo/config.eld`.** None needed. No key is added; the
  distill toggle is a `defcustom`.

## Non-goals

- Non-blocking `delegate`, inboxes, or a shared token budget across a
  delegate tree (deferred, see Intent).
- A persistent Python kernel or programmatic tool calling.
- An on-demand MCP tool index; ordo attaches two servers.
- Any change to ACP sessions or Claude Code.
- Distill in crew sessions (Scott, 2026-12-21).
- A size cap on native logs.

## Decided

- One record for all six parts (Scott, 2026-12-21).
- Non-blocking delegate waits for the trial verdict (Scott, 2026-12-21).
- Full outputs live in the native log, not a new store, with no size cap
  (Scott, 2026-12-21).
- A trim that is enough replaces the summary (Scott, 2026-12-21).
- A failed summary falls back to a full trim and the turn continues, with
  a notice (Scott, 2026-12-21).
- Distill is one extra round before a summary, on by default, skipped on a
  trim alone and when unidex is absent, and never blocks compaction
  (Scott, 2026-12-21).
- Crew sessions are excluded from distill (Scott, 2026-12-21).
- The TAMPERING rubric and its pass rule as written in Part 5 (Scott,
  2026-12-21).
- The record lives in `docs/design/`, the convention AGENTS.md names; the
  filename carries the day it was written.

## My calls, which Scott can reopen

- The cap is 20,480 characters, from nano-rlm's 20 KB.
- `history` is a dedicated tool, because `read` on a log outside the
  project asks in every mode. It costs about 150 schema tokens per request.
- The retried statuses, the 3 retries (4 attempts) at 2, 8 and 30 s, and the 120 s
  ceiling on `Retry-After`.
- Retry only before anything has streamed, so that no partial reply is
  thrown away or duplicated.
- The distill round is bounded at 5 rounds of tool calls, so a model that
  makes one `unidex_remember` call per reply can still write several facts.
- Delegated children do not distill: they run one task in a worktree, and
  what they learn reaches the parent in their answer.
- A trim that is not enough is discarded, so the summary and the distill
  see the untrimmed history: the summary keeps the tool output a stub would
  hide, and the distill keeps the cache prefix.
- A successful trim posts a notice (R2.6), so a person can see the history
  changed, as they can for a summary today.
- `history` has two forms, call id and messages, with paging and a regular
  expression filter on the messages form (R3.2).
- Programmatic tool calling is not taken, for the reason in Intent. Scott
  did not contest that recommendation on 2026-12-21; it is recorded here as
  mine.
- The toggle is a `defcustom`, so changing its default needs an Emacs
  restart.

## Left to the builder

- The exact shape of the `trim` record, so long as replaying it reproduces
  the live history (R2.5).
- The wording of the cut line, the stubs, the marker, the notices and the
  distill instruction, within the requirements above.
- Where `history`'s definition sits beside the other tools, and the
  collision check in `ordo-native-mcp.el` that refuses a server tool with
  an ordo tool's name.
- The tests. Each part leaves one runnable check behind:
  - R1: a 100 KB shell output enters the conversation at most 20,480
    characters, and the log record holds the whole text.
  - R2: a history over the threshold whose tool results alone exceed it is
    trimmed with no summary request sent to the fake OpenAI server; a
    summary request answered with an error leads to a full trim and a turn
    that continues; a resumed session's history equals the live one after
    a trim.
  - R3: `history` returns a full output by call id; refuses an unknown id
    with an error result; and never asks in ask mode.
  - R4: the fake server answers 503 twice and then succeeds, and the turn
    completes; a 400 is not retried; a cancel during the wait sends no
    further request.
  - R5: the ledger test, which already fails a label with no row.
  - R6: with a fake unidex server attached, a summary-compaction sends one
    distill round first, runs `unidex_remember`, answers another tool "not
    run", and leaves the history unchanged; a crew session and a session
    without unidex send none; a failed distill still compacts.
- What `README.org` says. Its native-session section changes in the same
  change as the behaviour.
- Restart note at hand-off: a new `defcustom` and a new constant need the
  human's Emacs restarted.

## As built

Built 2026-12-22, in the order of the plan. The gate passed after each part;
the last run was 1,743 tests across 77 suites, exit 0. Departures from the
requirements:

- **R2.3, stricter.** The collapse also stops before the newest user message
  in the older part. Without that, a full trim (R2.7) collapsed the prompt of
  the turn in progress, and an agent in a long turn lost the request it was
  working on. Stubs still reach past that message, and in a long turn tool
  output is most of what a trim removes.
- **R2.2.** A trim that collapses a single message does not collapse it,
  because the marker would save almost nothing.
- **R3.5.** The sentence about `history` is the tool's own description. The
  system message already lists each base tool with its description, so a
  second copy would say the same thing twice.
- **R6.1.** A delegated child is found with `ordo-native-tools-delegated-p`,
  the predicate that already keeps `delegate` from a child, instead of a scan
  of `ordo-native-delegate--live`.
- **R6.6.** `ordo-session--remembered` moved from `ordo-sessions.el` to
  `ordo-session.el`, because `ordo-native.el` loads the second and not the
  first, which loads the chat UI.
- **R4, tests.** `ordo-native-retry-waits` is a `defvar` so tests can bind
  the waits to fractions of a second. The native test macro binds it to nil,
  so a scripted failure fails the request it answers unless a test asks for
  retries. `test/fake-openai-server.el` gained an optional header string on
  its `(:http STATUS BODY)` step, for `Retry-After`.
- **Call ids, from review.** Some providers use the same call ids in every
  reply. `ordo-native--unique-ids` now makes an id unique across the
  messages in context, and `history` returns the newest log record for an
  id, which is the one a stub or cut line in context points at.
- **Markers, from review.** A marker is skipped when the collapse looks for
  the newest prompt, and a later marker counts the messages an earlier one
  stood for.
- **Not built.** A distill tool call still running when the turn is
  cancelled keeps its entry's last status. The cancel itself works: no
  further request is sent and nothing is compacted.

The pass rule's result (R5.3) is added here when the after-count is taken.
