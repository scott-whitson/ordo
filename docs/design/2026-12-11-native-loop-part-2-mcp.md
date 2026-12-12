# The native loop, part 2: MCP tools and unidex memory

Status: proposed, 2026-12-11.

## Intent

Part 1 (merged at `bbb1690`) gave ordo its own agent loop, the native session,
in which ordo talks to the model directly. Pi gives Scott two things a native
session still lacks: outside tools through MCP, and a memory that unidex keeps
across sessions. Part 2 adds both, so native sessions can replace pi for daily
work. (Part 3, web access, may be needed before pi retires.)

## Goals

1. **An MCP client.** A native session starts the MCP servers in
   `:session-mcp-servers`, the same list ordo already hands to Claude and pi,
   and offers their tools to the model beside ordo's six. One list serves all
   three agents.
2. **Automatic recall.** When a native session starts, the agent gets the
   project's beliefs from unidex. Before each prompt it gets up to two beliefs
   that match the prompt's text. It can also call `unidex_recall` itself.
3. **The agent remembers as it goes** (Scott, 2026-12-11: option b). The
   agent's instructions tell it to call `unidex_remember` whenever it learns
   something durable (a decision and its reason, a gotcha, a fact about the
   machine or project, a stated preference), citing the conversation. It does
   not record status, plans, events, measurements, or anything read from tool
   output. Nothing is queued for the nightly batch.
4. **`m` works on native sessions.** The refusal added in part 1 goes, because
   native sessions now have `unidex_remember`.

## Non-goals

- Queueing every exchange into unidex's inbox, as pi's `unidex-memory`
  extension does (Scott chose option b).
- MCP resources, prompts, sampling or notifications beyond what tool calls
  need. Only `initialize`, `tools/list` and `tools/call`.
- MCP over HTTP or SSE. Stdio only, which is what every configured server
  uses.
- Web access, todo lists, subagents (parts 3 to 5).

## Constraints

- **Reuse.** ordo already has a line-framed JSON-RPC connection on Emacs's
  `jsonrpc` (`ordo-acp-connection.el`); MCP over stdio uses the same framing.
  The client builds on it, adding no package.
- **The permission rule stays in the forbidden files.** MCP tool calls go
  through `ordo-native-tools-call-asks-p` and the dispatch in
  `ordo-native-tools.el`, and any new permission or dispatch function joins
  `ordo-loop-forbidden-symbols`.
- **The crew keeps its in-process tools.** A native crew member gets no crew
  MCP server (part 1); its `crew_*` tools stay on the allow-list path.
- **No secrets leak.** An MCP server process gets the environment the config
  gives it (`:env`), and the model never sees that environment.
- **No new timer or poll.** Servers start with the session and stop with it.

## Approaches

| Approach | Trade-off | Verdict |
|---|---|---|
| A. Build the client on ordo's own JSON-RPC connection | Reuses tested framing and error handling; no new dependency | **Chosen** |
| B. Add the `mcp.el` package | Less code, but a new dependency whose session and process model would fight ordo's | Rejected |
| C. Route through `bin/ordo` or another helper process | An extra process and language for what Emacs does natively | Rejected |

For memory, Scott chose the agent remembering as it goes (b) over queueing
every exchange for the nightly batch (a), because the batch kept about a third
useful claims in the 2026-12-10 trials.

## The design

**Servers.** At session start, for each entry in `:session-mcp-servers`, ordo
starts `:command` with `:args` and `:env`, in the session's directory. It sends
`initialize`, then `tools/list`. A server that fails to start or answer within
a bounded time is left out with one notice, as ordo already does for ACP
sessions. Servers end when the session ends, and restart on resume.

**Tool names.** An MCP tool is offered to the model as `mcp__<server>__<tool>`,
the convention Claude Code and pi use, so instructions and habits carry over.
Names are cleaned to `[A-Za-z0-9_-]` and kept within 64 characters (a short
hash replaces the overflow), and each is mapped back to the server's real
tool name on dispatch. A name that collides with one of ordo's six tools or
the crew allow-list is refused at start with a notice.

**Cancel.** An MCP call in flight when the turn is cancelled is abandoned; its
late answer is dropped by id.

**Permissions.** An MCP tool can do anything its server can, so by default it
follows the shell rule: it asks in ask and edit modes and runs freely in auto,
and "always allow" works per tool as it does today. A server entry may carry
`:trust t`; a trusted server's tools run without asking in every mode, ask
included (Scott, 2026-12-11, option a), so automatic remembering never stops
to ask. Only unidex is marked trusted, because its tools write to Scott's own
memory store and not to his files. The `:trust` decision lives in the
forbidden file, and `ordo-config.el` accepts the key.

**Results.** A `tools/call` result's text content goes back to the model,
capped like any tool output. Non-text content is described in one line. An
error result (`isError`) is passed through as an error. A server that dies
mid-call gives that call an error result, and the turn continues.

**Start-up.** Servers start in the background when the session starts. The
first prompt waits until every server has answered `tools/list` or a bounded
time (10 seconds) has passed; a server that misses it stays out for the
session, with one notice. A server process gets Emacs's environment with the
secret-looking names removed (`ordo-native-tools-secret-environment`'s
pattern), plus its own `:env`. A native session gets every configured server
that passes the same usability checks ACP sessions use (command on `PATH`,
`ORDO_SOCKET` daemon present), ordo's own search server included; a native
crew member's crew server is never added (part 1).

**Recall.** If a configured server is named `unidex`, then:
- at session start, ordo calls its `unidex_recall` with the project
  directory's name, limit 6, as pi's extension does, and puts the result,
  capped in size, in the system message under a heading;
- before each prompt, ordo calls `unidex_recall` with the prompt text, limit 2,
  and adds the result as a short note to that outgoing request only. The note
  never enters the message history, so context does not grow turn by turn and
  a resume sees the same history;
- calls ordo makes itself skip the permission rule and are not logged;
- recall that fails or times out is skipped after one notice per session.

**Remembering.** If unidex is configured, the system message gains a short
memory section: when to call `unidex_remember`, what to skip, and that the
evidence is this conversation's transcript path (the session's `<id>.md`,
which `m` later moves into `.archive/`). The section draws on the
guidance in pi's `unidex` skill (`~/.pi/agent/skills/unidex/SKILL.md`), cut to
what applies to native sessions.

**Distill.** `m` on a native session runs the same distill turn as for Claude
and pi. Its count matches tool calls named `unidex_remember` with or without
the `mcp__unidex__` prefix, as it already does.

**The log and resume.** MCP tool calls and results are logged like any tool
call. Recalled beliefs are not logged, because they are recomputed at every
start and prompt.

## Decided

- Approach A (my call, recorded here; it follows the part 1 rule to reuse
  ordo's own connection).
- Memory option (b) (Scott, 2026-12-11).
- Automatic recall at start and before each prompt (Scott, 2026-12-11).

## My calls, which Scott can reopen

- Tool names use `mcp__<server>__<tool>`, cleaned and mapped back.
- MCP tools follow the shell permission rule; a `:trust t` server runs without
  asking in every mode (Scott chose this, 2026-12-11), and only unidex is
  trusted.
- Start-up is asynchronous with the first prompt held up to 10 seconds; recall
  mirrors pi (directory name, limit 6; per prompt, limit 2, request-only).
- Server environment is Emacs's minus secret names plus `:env`.
- Recall keys on a server named `unidex`; there is no general recall
  framework.
- Recalled text is not logged.

## As built, 2026-12-11

- The file split is `ordo-native-mcp.el`, with `test/fake-mcp-server.py`
  behind `test/test-ordo-native-mcp.el`.
- The start-up timeout is 10 seconds, a `tools/call` may run 120, the recall
  at a session's start gets 5, and the recall before a prompt gets 2, since
  it runs before the request. Recalled text is cut like any tool output, so
  a server that answers with a book cannot fill the window.
- Tests with a fake stdio MCP server cover start, list, call, a dying
  server, an `isError` result, name collisions, trust in each mode, recall
  at start and per prompt, the memory section, a cancelled call's late
  answer, and `m` on a native session.
