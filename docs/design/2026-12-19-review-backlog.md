# Review backlog, 2026-12-19

A read-only review of ordo on 2026-12-19 produced 21 findings. Commits `ca2f256`
and `0e48118` closed the memory-release findings and the exit-save bug. The rest
are below, largest first. Line numbers are from `a586ad6`. Items marked (check)
were not verified against the code.

## Memory

- A session that reaches `failed`, or `done` through the ACP no-load path, never
  gets `ended`, so it keeps its entries until someone ends it.
- Each streamed chunk copies the whole message so far (`ordo-acp.el:820`-`842`),
  `ordo-session-add-entry` copies the entry list with `append`, and
  `ordo-session-last-entry` reverses it. Keep entries newest-first, or keep a
  tail cons and an id hash in the struct. On 2026-12-19 the Lisp heap was 78 MB
  live while Emacs held about 1 GB, so allocation churn is a suspect for the
  out-of-memory kill that day; `~/.local/state/emacs-mem.log` has the readings.
- `ordo-chat--drawn` keeps a third full copy of every message as `:text`
  (`ordo-chat.el:1483`). Drop it at turn end.

## Cohesion

- A finished session refuses a prompt. Resuming from the chat buffer would let a
  typed prompt continue it; the buffer handling for that lives in
  `ordo-sessions--wake`.
- Per-session state lives in six stores: struct slots, the `state` plist behind
  three identical accessor pairs (`ordo-acp.el:85`, `ordo-native.el:138`,
  `ordo-native-mcp.el:72`), and four weak or id-keyed tables. Use one
  `ordo-session-state-get`/`-put` in `ordo-session.el` and clear it on end.
- Crew membership has three sources: the `crew` slot, `ordo-crew--members`, and
  the title pattern `ordo-sessions--crew-p`. A plain session titled `user@host`
  lands under Crews. Trust the slot and delete the pattern; rows older than the
  `crew` column need a one-off update first. (check)
- Permissions and elicitations are one queue written twice
  (`ordo-session.el:546`-`636`, `ordo-acp.el:616`-`742`, two chat queues). They
  have drifted: `answer` guards `:entry-id` and `answer-elicitation` does not.
- The distill state machine (about 280 lines) and `ordo-session-new` sit in
  `ordo-sessions.el`, and it reads ACP private state. Move it to
  `ordo-session-distill.el` behind a backend generic.
- The resume protocol is written twice (`ordo-acp.el:479`-`518`,
  `ordo-native.el:1108`-`1122`). Add `ordo-session-begin-replay` and
  `-end-replay`.

## Dead code

- `ordo-shell.el` is a 1,334-line vendored shell with one consumer; about 50
  symbols are unused outside the file. Strip it to what chat calls. (check)
- `ordo-retrieval-max-distance` (`ordo.el:146`) is a defcustom no code reads.
- `ordo-chat--queue-confirm-kill-buffer` (`ordo-chat-queue.el:481`) is never
  added to the hook its docstring names.
- `ordo--retrieve-ids` (`ordo.el:480`) has no caller.
  `ordo-session-set-thought-level` and `ordo-crew-session-member` are called
  only from tests.
- `ordo-crew--live-p` (`ordo-crew.el:211`) is `ordo-session-running-p` under
  another name.

## Docs and tests

- `docs/crew-design.md` describes the agent-shell layer for about 800 lines, and
  `AGENTS.md` lists it as the live crew document.
- `README.org:47` and `:560` still name pi and agent-shell. About 240 comments
  cite "as agent-shell" as the behaviour specification.
- Four absence suites (`test-ordo-no-*.el`, 290 lines) each walk the files with
  their own pattern. One table of forbidden names would replace them.
