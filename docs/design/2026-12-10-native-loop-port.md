# Native loop, part 1: the port record

Date: 2026-12-10. Status: tasks 1 to 3 ported and tasks 4 to 12 built on branch `native-loop` (commits in the table below). Scott's own `config.eld` (Task 12, step 4) is not changed yet.

Before ordo was renamed from ARC, the branch `feat/native-loop` on rafik
(`~/projects/ordo`, never pushed) held the design and a 12-task plan for the
native loop, part 1, and finished tasks 1 to 3. That branch shares no history
with today's main, which was re-rooted at `a95abfd`. This record carries the
2026-12-05 design and plan forward with the renames from `arc` to `ordo`, so
the builder of tasks 4 to 12 needs no other document. The design and plan
below are the 2026-12-05 text. Where the port changes them, the change is
written into the task's text and marked "Port (2026-12-10)", and the rulings
in the next section win over anything older.

## Rulings for the port (2026-12-10)

- The branch is copied file by file, not rebased (no shared history).
- `plz` is re-declared in Package-Requires as `(plz "0.9")`: the client needs
  plz's stdin headers (key kept out of argv), its streaming filter, its error
  structs and --no-buffer; it is installed through llm.
- Model lists are fetched when a session starts, not on an idle timer (Task 4
  changes accordingly).
- Before a provider's model list has been fetched once, the picker offers
  "<provider> · default", as for ACP agents (Scott, 2026-12-10).
- `m` (distill) refuses a native session with a clear message until part 2
  adds the MCP client; part 2 follows part 1 directly (Scott, 2026-12-10).
- The native permission code (the rule that paths outside the project always
  ask, and the mode logic) is added to the self-improvement gate's forbidden
  targets (`ordo-loop-forbidden-targets`) (Scott, 2026-12-10).
- `ordo-native.el` is a forbidden target too, next to `ordo-native-tools.el`:
  a self-improvement proposal cannot change the native backend at all. The
  mode that decides and the `always` list are kept only in
  `ordo-native-tools.el` (controller ruling, 2026-12-10, completing Scott's
  decision above).
- `ordo-loop-forbidden-symbols` also holds the permission and mode code that
  every backend shares, ACP's included: `ordo-session-request-permission`,
  `ordo-session--show-permission`, `ordo-session-answer`,
  `ordo-session-set-mode`, `ordo-session-default-modes`, `ordo-backend-answer`
  and `ordo-backend-set-mode`. The gate refuses a proposal that names them. A
  symbol name built at run time still passes it, so reading the diff before a
  proposal is applied remains the control against a hostile one (Scott,
  2026-12-11, option a).
- `d` and `m` move a native session's resume log together with its
  transcript, so neither is orphaned.
- A native resume starts in the session's starting mode with an empty
  `always` list: an `always` answer does not outlive the run it was given in
  (controller ruling, 2026-12-11; see Task 7).
- The native backend never writes session status itself: status changes go
  through ordo-session's transition table; permissions go through the shared
  `ordo-session-request-permission` / `ordo-session-answer` path; steer must
  not add its own user entry (`ordo-session-steer` adds it).
- Restart class: new defcustoms, a struct slot or a schema column each need an
  Emacs restart the first time; say so in the README when they land.

## Where the work stands

The review fixes after the port (2026-12-10) changed the code of tasks 1 to 3
as follows. The task text below already says so.

- Task 1: a provider name that appears twice, or that is also an agent name in
  `:session-backends`, is refused when `config.eld` is read. Without
  `:session-backends` in the file, the names are checked against
  `ordo-config-default-session-backends`, the default of
  `ordo-session-backends`.
- Task 2: no callback runs after ON-ERROR or a cancel, even for later lines of
  the same chunk. An error chunk whose `code` is not an integer gives `:code
  stream`, because it is the server's error and not a transport failure.
- Task 3: `ordo-backend-set-config-option` refuses a value outside the option's
  `:options` with a `user-error`. An empty model list, one not loaded yet,
  refuses nothing.

The port works on branch `native-loop` in `~/projects/ordo`. The directory is
named `ordo`, which `package-get-version` reads. The gate is `bash test/run.sh`,
and its last line is the result to report.

| Task | Subject | State |
|---|---|---|
| 1 | Providers in `config.eld`, and the key source | Done in `a090497` |
| 2 | A fake OpenAI server, and the streaming client on plz | Done in `35e929d` |
| 3 | The backend, and a turn without tools | Done in `3c3011d` |
| 4 | Choosing a native agent, model lists at session start, the model column | Done in the commit `feat(native): pick a provider and model, with model lists fetched at session start` |
| 5 | The six tools, and the forbidden target | Done in the commit `feat(native): read, write, edit, shell, grep and find` |
| 6 | Tool calls in the turn: permissions, cancel and steering | Done in the commit `feat(native): tool calls with permissions by mode, cancel and steering` |
| 7 | The message log, resume, and the log's move with the transcript | Done in the commit `feat(native): a message log per session, and resume from it` |
| 8 | Instructions, and the window | Done in the commit `feat(native): ordo's system prompt with the global and project instructions` |
| 9 | Compaction | Done in the commit `feat(native): compact the history when it nears the window` |
| 10 | Native crew members | Done in the commit `feat(native): crew members on a provider, with the crew tools in process` |
| 11 | Native scenarios in the chat goldens | Done in the commit `test(native): native scenarios in the chat goldens` |
| 12 | The live test, the README, and Scott's configuration | Done in the commit `test(native): live sessions on Gonk, and the provider example in the README`, except step 4 (Scott's `config.eld`), left to Scott |

What the port changed in tasks 1 to 3:

- Task 1: the `arc-` names became `ordo-` names. `:providers` is documented in
  README.org's "Configuration" section, because `ordo-session-providers` is a
  new `defcustom` and needs a restart the first time.
- Task 2: `(plz "0.9")` is back in `ordo.el`'s Package-Requires. `test/run.sh`
  needs no change: `plz` is on the batch `load-path` wherever `llm` is,
  because `llm` requires it. `.github/workflows/melpa.yml` installs `plz` by
  name with the rest of the Package-Requires.
- Task 3: the backend defines `ordo-backend-answer-elicitation`, which today's
  `ordo-session.el` declares with no default method. A native session never
  asks for an elicitation, so the method drops the call.

Line numbers in the 2026-12-05 text of tasks 1 to 3 refer to the ARC code of
that date. Tasks 4 to 12 cite main at `14fb5d0`.

## Design (2026-12-05)

Date: 2026-12-05. Status: approved by Scott on 2026-12-05, after a builder check whose questions are answered below.

### Intent

Scott decided on 2026-12-05 that ordo itself contains the agent harness, as
autolith, pi and Claude Code each do. ordo runs the model loop: it sends the
conversation to a model, runs the tools the model asks for, and returns the
results until the turn ends. This reverses the earlier boundary "harness
internals stay out of ordo" (`docs/2026-11-29-next-steps.md`). It is the
"option 2, the native loop" that the 2026-11-30 sessions design (`2026-11-30-arc-sessions-design.md`, which is not in this repository) deferred
until after step 6, the removals, which landed on 2026-12-05.

In Scott's words, ordo "takes everything pi used to have". pi-bolt and
`~/.pi/agent` retire once ordo covers what he uses from them.

### The one exception: Claude

Claude stays Claude Code, driven over ACP by `ordo-acp.el` through
`claude-agent-acp`, exactly as today. Scott must use his Claude login for
Claude, and a Claude subscription login works only in Anthropic's own
clients. A loop ordo runs itself would need an API key billed per token.
Every other model, the local Gonk server and OpenRouter, runs through the
native loop.

### The work, in parts

The whole is several projects. This document designs part 1 in full. The
other parts are listed so part 1 leaves room for them, and each gets its own
design.

1. **The loop and the core tools** (this document). It replaces pi for daily
   use with Gonk and OpenRouter.
2. **MCP client**, the `unidex` skill and the unidex-memory recall. MCP servers
   to carry over: `unidex` only. The `ordo` server is ordo itself and goes, and
   `reopenscad` was never used.
3. **Web access:** search, fetch and PDF text, replacing `pi-web-access`.
4. **Todo list and ask-user-question**, drawn in the chat buffer, replacing
   `rpiv-todo` and `rpiv-ask-user-question`.
5. **Subagents**, built on ordo sessions and the crew, replacing `pi-subagents`.
6. **Lens** through eglot and flymake, replacing `pi-lens`, and **intercom**
   through the crew queue, replacing `pi-intercom`. ordo's header line already
   covers pi's condensed footer.

pi-bolt is removed after part 2 or part 3, whichever Scott finds he needs
before he stops reaching for pi.

### Goals of part 1

- A Gonk or OpenRouter session in ordo works like a Claude session does: the
  sessions pane, the chat buffer, cancel, steering, the prompt queue,
  permissions, resume and the crew all behave the same.
- The model can read, write, edit and search files and run shell commands in
  the session's project.
- Any model on either provider can be picked from the `C-u` picker, and a
  new model on the Gonk server needs no ordo change.
- The loop works whatever the model's context window is.
- The code reads as a lesson in Elisp: processes, `plz`, buffers, timers.

### Non-goals of part 1

- MCP, web access, todo, ask-user-question, subagents, lens and intercom
  (parts 2 to 6).
- Claude through the native loop (see the exception above).
- Choosing or tuning Gonk's model. Scott has a new local model (Qwen at
  35B total, 3B active) in view. Serving it is a Gonk task, and ordo picks it up
  with no code change.
- Removing pi-bolt. That waits for part 2 or 3.

### Anti-goals

- The chat buffer, pane or crew learning which backend a session uses. They
  stay on the `ordo-backend-*` generics and the session events.
- A dependency layer between ordo and the model API, such as `llm.el`'s chat
  and tool API. The sessions design rejected the same risk for acp.el.
- A loop that works only with large windows and fails on a small one.

### Constraints

- Emacs 30.1 is the floor, as for the rest of ordo.
- `plz` is already an ordo dependency and is the HTTP client. No new package.
- Gonk today serves Qwen3-30B-A3B through llama.cpp at
  `http://127.0.0.1:8080/v1`, with `--jinja` (so tool calls work) and
  `-c 8192`. The context limit may change at any time.
- OpenRouter needs an API key. pi keeps it in `~/.pi/agent/auth.json` today.
- The name `ordo-loop` is taken by the self-improvement gate, so the backend
  needs another name. Proposed: `ordo-native.el`.

### Approaches

**A. A native Elisp loop over `plz` (chosen by Scott).** It is a new backend
next to `ordo-acp.el`, with a small client for the OpenAI chat-completions API
and tools written as Elisp functions. Scott can read every line, it teaches
Elisp, and the self-improvement gate guards it. Tools can use Emacs directly:
eglot for lens, buffers for edits, the crew for intercom. The cost is writing
each tool, because pi's npm packages cannot be reused.

**B. An ordo-owned helper process over ACP.** This is a small loop in
TypeScript or Python in the ordo repository, driven by `ordo-acp.el`. It would
reuse the ACP code and get easy concurrency. It was rejected because it adds a
second language and runtime and teaches no Elisp, and pi's extensions still
could not be reused outside pi.

**C. The loop on `llm.el`'s chat and tool calling.** It would mean less code
at first. It was rejected because streaming, tool calls and thinking levels
would then follow a library's abstractions, which is the risk the anti-goals
name.

### Design of part 1

#### Providers

`config.eld` gains a `:providers` list. Each entry has a name, a base URL, an
optional key source, and an optional context size:

```elisp
:providers (("gonk" :url "http://127.0.0.1:8080/v1")
            ("openrouter" :url "https://openrouter.ai/api/v1"
             :key (:file "~/.pi/agent/auth.json" :path ("openrouter" "key"))
             :models ("deepseek/deepseek-v4.1-flash" "openai/gpt-5.4-mini")))
```

The exact key-source shape is the builder's call. It must read a secret
without the secret ever appearing in `config.eld`, which is synced and
readable. A provider without `:models` lists what `GET /models` returns.
OpenRouter keeps an explicit list, because its `/models` returns hundreds.

**The provider is the backend, and the model is a session setting** (my
call). Today `ordo-session-backends` maps a name to a command, and
`ordo-session-make-backend`, `ordo-session--installed-p` and
`ordo-session-backend-resolver` all assume an ACP program on `PATH`. Part 1
teaches them that a name in `:providers` makes an `ordo-native` backend, which
counts as installed when its provider is configured. The `sessions` table
gains a `model` column, so a resumed native session knows which model to
call. `ordo-session-default-backend` stays `"pi"` until pi is removed.

The `C-u` picker then shows entries such as `gonk · qwen3-30b-a3b` and
`openrouter · deepseek/deepseek-v4.1-flash`, and the last-used rule of
`ordo-session-new` applies unchanged. **Model lists are fetched in the
background** (my call): at Emacs start and at each native session start, each
provider's list goes into the agent cache that the picker already reads. The
picker never waits on the network, and a new Gonk model appears once the list
has refreshed.

#### The backend

`ordo-native.el` implements the `ordo-backend-*` generics:

- **start:** builds the system prompt and becomes `idle`. No process starts.
- **prompt:** adds the user message and runs a turn.
- **cancel:** stops the HTTP request and any running tool, and ends the turn.
- **answer:** resolves a pending permission request and continues the turn.
- **stop:** cancels, then marks the session `done`.
- **resume:** reloads the session's message log (see "Sessions and the
  crew") and continues where it stopped.
- **set-mode, set-model, set-config-option:** apply at once; there is no
  agent to ask. The backend fills `ordo-session-modes` and a config option of
  category `thought_level` in the shapes ACP uses, and its permission
  options carry the ACP kinds `allow_once`, `allow_always` and
  `reject_once`. The chat buffer reads modes, thinking and the `y`, `!` and
  `n` keys from those shapes, so `ordo-chat.el` does not change (my call).
- **steer:** returns non-nil and appends the text as a user message before
  the next model request in the running turn. That keeps the sessions
  design's guarantee that steering arrives before the agent's next action.
  A running tool finishes first. An open permission prompt is answered with
  deny, and then the message is delivered (my call).

**After a cancel** (my call), the message list keeps the partial reply text,
and every tool call without a result gets the result "cancelled by the user".
The OpenAI API rejects a history in which a tool call has no result, so this
keeps a cancelled session resumable.

#### A turn

1. Send the messages, the tool definitions and the reasoning setting to
   `POST /chat/completions` with `stream: true`.
2. Read the server-sent events through `plz`, add text as an agent message
   entry and reasoning as a thought entry, updating each as chunks arrive.
3. If the reply ends with tool calls, run each in order. Each call is a tool
   entry whose status goes from pending to running to completed or failed.
   A call that needs permission adds a permission entry and sets the
   session to `needs-you` until it is answered.
4. Append the tool results and go back to step 1.
5. When a reply ends with no tool calls, the turn ends and the session is
   `idle`. A provider error ends the turn with an error entry and `idle`;
   the session does not fail, so the next prompt can retry.

The entries use the same shapes `ordo-acp.el` produces (documented at the top
of `ordo-session.el`), so the chat buffer draws them unchanged. An edit's tool
entry carries a diff, so the chat buffer shows it as it does for Claude.

#### Tools

| Tool | Does | Permission |
|---|---|---|
| `read` | Reads a file, optionally a line range, with line numbers | never asks |
| `write` | Creates or replaces a file | asks unless the mode allows edits |
| `edit` | Replaces one exact string in a file, failing if it is absent or not unique | asks unless the mode allows edits |
| `shell` | Runs a command in the project with a timeout and returns output and exit code | asks unless the mode allows everything |
| `grep` | Searches file contents in the project (ripgrep when present) | never asks |
| `find` | Lists files matching a glob in the project | never asks |

**Paths outside the project (Scott's decision).** Every tool asks before it
touches a path outside the session's project, in every mode, Auto included.
Inside the project, `read`, `grep` and `find` never ask, and `write`, `edit`
and `shell` follow the mode. This keeps cross-project work possible, and a
model reading a secret such as `~/.ssh` or the OpenRouter key file always
reaches Scott first. `shell` cannot be confined to a directory, so a command
run in Auto can still reach anywhere. Claude Code has the same limit.
`ordo-acp-fs-resolve` allows absolute paths anywhere, so the native tools need
their own check.

Paths resolve against the session's project. `write` and `edit` go through a
buffer when the file is visited and to disk when it is not, so an open buffer
never goes stale and the existing conflict entry covers a buffer with unsaved
changes, as `ordo-acp-fs.el` does for Claude. Long tool output is cut to a
size that fits the window (see below).

#### Modes

There are three modes, with ids `ask`, `edit` and `auto`, switched with
`C-c C-m` and shown in the header:

- **Ask** (the default): asks before `write`, `edit` and `shell`.
- **Edit**: edits run without asking, and `shell` asks.
- **Auto**: nothing asks.

`config.eld`'s `:session-default-modes` sets the default per provider, as it
does for Claude now. `!` in the permission menu allows that tool for the rest
of the session.

#### Thinking level

`C-c C-t` offers off, low, medium and high. OpenRouter receives it as
`reasoning.effort`. llama.cpp serving Qwen has only on and off, through
`chat_template_kwargs.enable_thinking`: off turns thinking off, and low,
medium and high all turn it on (my call). On a provider that ignores the
setting, nothing breaks.

#### Instructions

The system prompt is ordo's own: who the agent is, the tools, and the rules
for editing. After it come, in order: Scott's global instructions, then the
project's `AGENTS.md` or `CLAUDE.md` if one exists. `~/.claude/CLAUDE.md` and
`~/.pi/agent/AGENTS.md` both resolve to
`~/dotfiles/home/scott/agent-rules.md`. Part 1 reads that file through a
setting in `config.eld`, so the pi copy can go with pi.

#### Context

The loop learns the window from the provider entry's `:context`, else from
the server (llama.cpp reports it at `/props`), else from a default of 8,192.
Before each request it estimates the size of the messages. When they pass
about 80 % of the window, it asks the same model to summarize the older
history and replaces it with that summary (my calls follow):

- The instructions are never trimmed. If the system prompt, tool definitions
  and instructions alone do not fit, the turn stops with an error entry that
  says so. Today's global rules are about 3,500 tokens, so an 8,192 window
  leaves room for little else.
- The unit kept whole is the newest model reply with its tool results. One
  user turn can hold many replies, and older replies inside that turn may be
  summarized too.
- History larger than the window is summarized in pieces that each fit, and
  the piece summaries are then combined. Tool output over a fixed share of the window is cut, keeping its
start and end, with a note saying how much was cut. The thresholds are the
builder's call. A summary is added as a notice entry, so Scott sees that it
happened.

#### Sessions and the crew

**The message log** (my call). ordo stores no entries today: an ACP agent
replays its own history through `session/load`, and ordo keeps only a
`sessions` row and a markdown transcript. A native session has no agent to
replay it, so each one gets a log of its raw API messages under
`ordo-session-directory`, appended after every model reply and every tool
result. Resume reads the log, rebuilds the entries from it with the
`:replayed` flag ACP replay uses, and continues. Because the log is written
during the turn, a crash loses at most the reply in flight.

**The crew** (my calls). The crew can run a native member like any session.
Crew tools reach Claude members through `ordo crew-mcp`, which learns the
member from the server entry's environment (`CREW_AGENT`, `CREW_PROJECT`). A
native member gets the same tools as Elisp functions that call
`ordo-crew--mcp-call` in process, with the identity set in an explicit session
slot. That path keeps the crew's validation and fires
`ordo-crew-rpc-heard-function`, so stuck detection works. The backend fills
`ordo-session-usage` (`:used`, `:size`, and `:cost` where OpenRouter reports
it; Gonk reports none), so the crew's cost per item works. Part 2 does not
have to change this.

### Testing

- A fake OpenAI-compatible server, in the style of `test/fake-acp-agent.el`,
  plays scripted streamed replies with tool calls. The tests drive turns,
  permissions, cancel, steering, resume and compaction against it.
- Each tool has unit tests for paths outside the project, missing files, a
  non-unique `edit`, a shell timeout and output cutting.
- The chat parity goldens get native scenarios, so the native backend draws
  the same blocks as ACP.
- One live test, skipped when Gonk is not running, runs a short read and edit
  turn against the real server.

### Left to the builder

- File and function names inside `ordo-native.el`, and whether the HTTP
  client is its own file.
- Whether to read server-sent events with `plz-event-source`, which is
  already installed as an `llm` dependency, or parse them directly.
- The message log's file format.
- The key-source shape, within the rule above.
- Compaction thresholds, the size estimate, and the output-cutting share.
- The wording of ordo's system prompt.
- How ripgrep's absence is handled in `grep`.

## Plan (2026-12-05, adapted 2026-12-10)

**Goal:** A Gonk or OpenRouter session runs in ordo through a model loop written in Elisp. The loop has six core tools, permissions by mode, cancel, steering, resume from a message log, context compaction and crew membership. The chat buffer, the sessions pane and the crew do not learn which backend a session uses.

**Architecture:** A provider in `config.eld`'s `:providers` is a backend, and the model is a session setting stored in a new `model` column. `ordo-native-api.el` is a small OpenAI chat-completions client on `plz`, and it parses the server-sent events itself. `ordo-native-tools.el` holds the tools and the rule for paths outside the project. `ordo-native-context.el` holds the size estimate and the compaction split. `ordo-native.el` implements the `ordo-backend-*` generics and runs the turn. It writes the entry shapes, modes, `thought_level` option and permission kinds that `ordo-acp.el` writes, so `ordo-chat.el` does not change. Every test talks to an in-process fake OpenAI server, never to a live model, except one opt-in live test.

**Tech Stack:** Emacs Lisp, Emacs 30.1 floor; `plz` 0.9 (curl), `make-process`, `make-network-process` (the test server), `sqlite`, `cl-generic`; ERT.

**Spec:** the design section of this document, part 1 only. Parts 2 to 6 (MCP client, web access, todo and ask-user-question, subagents, lens and intercom) get their own plans.

### Rulings

Each settles a point the spec left to the builder, or a conflict between the spec and the code. Each can be reopened.

- **Ruling: four files.** `ordo-native-api.el` (HTTP), `ordo-native-tools.el` (tools), `ordo-native-context.el` (window arithmetic) and `ordo-native.el` (the backend). None requires `ordo-sessions`, `ordo-chat` or any `ordo-crew*` feature.
- **Ruling: server-sent events are parsed directly, in a `plz` `:filter`.** `plz-event-source` is installed only as a dependency of `llm`, and ordo's `Package-Requires` does not list it. Using it would add a package, which the spec forbids. The filter inserts every chunk into the process buffer, as `plz` requires, and reads complete `data:` lines after the header block.
- **Ruling: the provider list lives in `ordo-session.el` as `ordo-session-providers`** (config key `:providers`), next to `ordo-session-backends`. `ordo-session-make-backend` must see it without loading `ordo-native`. It then calls `(require 'ordo-native)` only for a provider name.
- **Ruling: the key source is `(:file FILE :path (KEY ...))`**, a JSON file and the keys down to the secret. This is the spec's own example, and it reads `~/.pi/agent/auth.json` (shape `{"openrouter": {"type": ..., "key": ...}}`) unchanged. A string `:key` is refused at config read time, so a secret cannot be pasted into `config.eld`. The key is read at each request, never cached in a variable and never logged.
- **Ruling: a native session's `backend-id` is its own session id.** `ordo-chat--check-session` (`ordo-chat.el:2150`) refuses `C-c C-m` and `C-c C-t` on a session with no `backend-id`. The message log is named after it.
- **Ruling: the message log is JSON lines at `ORDO-SESSION-DIRECTORY/.native/ID.jsonl`.** Each line is `{"message": MSG}` (an API message as sent) or `{"compact": N, "summary": TEXT}`, which means that the first N messages after the system prompt were replaced by TEXT. The dotted directory keeps the indexer out (`ordo-source-file.el`, `ordo--directory-descendable-p`).
- **Ruling: a llama.cpp model id that is an absolute file path is cached as its file base name.** Gonk's `GET /v1/models` returns the id `/home/…/Qwen_Qwen3-30B-A3B-IQ4_XS.gguf`, which the spec's picker example shows as `qwen3-30b-a3b`. A single-model llama-server ignores the `model` field, so the base name is sent as it is. Other ids, OpenRouter's `vendor/name` among them, are kept verbatim.
- **Ruling: both thinking dialects go in every request.** The spec maps the level to OpenRouter's `reasoning` and llama.cpp's `chat_template_kwargs`, and gives a provider no dialect key. Each server ignores the other's field. `off` sends `reasoning: {enabled: false}` and `enable_thinking: false`. `low`, `medium` and `high` send `reasoning: {effort: LEVEL}` and `enable_thinking: true`. The default level is `medium`. The live test in Task 12 proves that llama.cpp accepts the request, and it also sends one request with both fields to OpenRouter when a key is configured. OpenRouter forwards unknown fields to the upstream provider, and some reject them. If OpenRouter refuses, a provider entry gains `:thinking` (`openrouter` or `llama`) and only that dialect is sent.
- **Ruling: usage is asked for with `stream_options: {include_usage: true}` and `usage: {include: true}`.** The second is OpenRouter's usage accounting, which adds `cost`. `:used` is the last reply's `prompt_tokens + completion_tokens`. `:size` is the window. `:cost` is `(:amount SUM :currency "USD")`, summed over the session's replies, because the crew subtracts a baseline from a running total.
- **Ruling: a permission for a path outside the project offers only `allow_once` and `reject_once`.** `!` (`allow_always`) allows a tool for the rest of the session inside the project. It must never turn the outside-the-project prompt off, which the spec requires in every mode.
- **Ruling: the tool entry's running status is ACP's `"in_progress"`.** The spec says "pending to running". The chat buffer draws ACP's strings: `"pending"`, `"in_progress"`, `"completed"` and `"failed"`.
- **Ruling: the tools' argument names are `path` and `command`.** `ordo-chat--raw-input-file-path` and `ordo-chat--raw-input-command` (`ordo-chat.el:183-192`) read exactly those from `:rawInput`. Tool kinds are `read`, `edit`, `execute` and `search`.
- **Ruling: crew tools never ask.** They are the crew's own validated verbs, and `ordo-crew--mcp-call` checks the identity and the arguments.
- **Ruling: the crew identity slot is `crew` on `ordo-session`, holding `(MEMBER . ROOT)`.** `ordo-crew--start-member` sets it. The native backend offers the crew tools only when the slot is set and `ordo-crew-rpc` is loaded.
- **Ruling: thresholds.** The size estimate is `ceiling (length (json-serialize X)) 3` tokens. Compaction starts when an estimate passes 80 % of the window. One summary piece is at most 50 % of the window. A tool output is cut to 25 % of the window, at 3 characters a token. When the fixed part (system prompt with instructions plus tool definitions) passes 80 % of the window, the turn stops with an error entry.
- **Ruling: no "· default" picker entry for a provider.** Port (2026-12-10): superseded. Before a provider's model list has been fetched once, the picker offers "<provider> · default", as for ACP agents (Scott, 2026-12-10). A native session started with no model resolves one at start: the provider's first `:models` entry, else the first id the server's `GET /models` returns. llama-server ignores `model`, so `gonk · default` works with whatever it serves. With neither, start fails with a notice that names the provider and says the model list could not be loaded.
- **Ruling: "at Emacs start" means when `ordo-sessions.el` loads.** Port (2026-12-10): superseded. There is no idle timer: the model list is fetched when a native session starts (Task 4). The recent designs (crew gate and sleep, 2026-12-09) name a new timer as a non-goal.
- **Ruling: the live test needs `ORDO_LIVE_AGENTS=1` as well as a running Gonk**, as the other live tests in `test/test-ordo-agents-live.el` do. A Gonk-only check would run a live model inside `bash test/run.sh` on rafik.

### Global Constraints

- **Emacs 30.1 minimum.** `plz` 0.9 is the HTTP client, declared in `ordo.el`'s Package-Requires since Task 2 of the port. No new package: not `plz-event-source`, `plz-media-type` or `llm`'s chat API.
- **The byte-compile gate treats any `Warning:` as a failure** (`test/run.sh`).
- **No test needs a live model**, except `alive-gonk-reads-and-edits` (Task 12), which skips unless `ORDO_LIVE_AGENTS=1` is set and Gonk answers.
- **The chat buffer, the pane and the crew do not change to learn the backend.** No edit to `ordo-chat*.el`. `ordo-sessions.el` and `ordo-crew.el` change only where a task names the change.
- **ordo's core loads without the crew.** `ordo-native*.el` never `require`s an `ordo-crew*` feature. It uses `declare-function` and checks `(featurep 'ordo-crew-rpc)`.
- **No secret in `config.eld`, in a log, in a notice or in an error message.**
- **Paths outside the session's project always ask, in every mode, Auto included.**
- **Mode ids are `ask`, `edit` and `auto`.** Thought levels are `off`, `low`, `medium` and `high`.
- **No hardcoded home paths or private content in code, tests or docs.** The repo is public. `~/dotfiles/home/scott/agent-rules.md` appears only in Scott's `config.eld` (Task 12, not committed).
- **`ordo-session-default-backend` stays `"pi"`.**
- **Commit messages follow the repo: `type(scope): summary`, with no `Co-Authored-By` or AI-attribution trailer.** Commit after every task.
- **Branch `native-loop`, in a checkout whose directory is named `ordo`** (`package-get-version` reads the directory name). Port (2026-12-10): the port works in `~/projects/ordo` itself, on branch `native-loop` cut from main at `14fb5d0`.
- **The single status writer.** The native backend never sets `status` itself. Every change goes through `ordo-session-set-status`, which refuses a move outside `ordo-session--transitions`, or through `ordo-session-turn-ended`. Permissions go through `ordo-session-request-permission` and `ordo-session-answer`, so the session reaches `needs-you` and leaves it through `ordo-session--settle` and `asked-from`. Resume enters through `starting`, because `done` to `starting` is the only way back from `done`.
- **Restart classes.** A new `defcustom` (`ordo-session-providers`, `ordo-native-global-instructions`, `ordo-native-tools-shell-timeout`), the `crew` struct slot (Task 10) and the schema column `model` (Task 4) each need an Emacs restart the first time. The README says so in the task that adds them, and the handoff names the restart class. New files and changed functions reload in place.
- Run one suite: `ORDO_CONFIG=/nonexistent emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/<file>.el -f ert-run-tests-batch-and-exit`. Run all: `bash test/run.sh`. Each new test file starts with `(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))` so it can require `fake-openai-server`.
- Before Task 1, run `bash test/run.sh` on `main` and record its failures in the Task 1 report. "Expected: exit 0" below means no failure beyond those.

### Review Focus

These conditions are likely in real use, and no feature test covers them. Each gets its own test in the task that owns the code.

1. **Emacs crashes or is killed mid-turn, after the model asked for tools and before their results were logged.** The log ends in an assistant message whose tool calls have no results, and the API rejects that history. Expected: resume adds a result "interrupted: Emacs stopped before this tool finished" for each one, and the next prompt works. Owned by Task 7: `anr-a-log-ending-in-tool-calls-resumes`.
2. **A symlink inside the project points outside it** (`project/secrets -> ~/.ssh`), or a path such as `project/../other` is used. Expected: both count as outside, so `read` asks even in Auto mode. Owned by Task 5: `ant-a-symlink-out-of-the-project-is-outside`, `ant-dotdot-out-of-the-project-is-outside`.
3. **A small local model sends malformed tool-call arguments or names a tool that does not exist.** Expected: the call's tool entry is `failed`, the model gets an error result that says what was wrong, the turn continues, and no Lisp error escapes. Owned by Task 6: `anl-malformed-tool-arguments-become-an-error-result`, `anl-an-unknown-tool-becomes-an-error-result`.
4. **Gonk is down, or the stream drops halfway.** Expected: an error notice with the cause, any partial text kept as a reply, the session `idle` (it does not fail), and the next prompt is sent normally. Owned by Task 3: `anl-a-refused-connection-ends-the-turn-idle`, `anl-a-dropped-stream-keeps-the-partial-reply`.
5. **The person ends the session while `shell` runs a long command.** Expected: the shell process and the request are killed, the session stays `done`, the queue is not sent, and no late callback brings it back to `idle`. Owned by Task 6: `anl-ending-mid-shell-kills-it-and-stays-done`.

---

#### Task 1: Providers in the configuration, and the key source

**Files:**
- Modify: `ordo-config.el:57-66` (`ordo-config--keys`), `ordo-config.el:76-117` (`ordo-config--check`), and the commentary's example
- Modify: `ordo-session.el`, the "Choosing a backend" section after `ordo-session-default-modes` (line 141)
- Create: `ordo-native-api.el` (provider and key functions only in this task)
- Test: `test/test-ordo-config.el`, `test/test-ordo-native-api.el` (create)

**Interfaces:**
- Produces: `defcustom ordo-session-providers` (nil default), with config key `:providers`. Each element is `(NAME :url URL [:key (:file FILE :path (KEY ...))] [:models (ID ...)] [:context N])`.
- Produces: `(ordo-native-api-provider NAME)`, which returns the plist `(:name NAME :url URL :key … :models … :context …)` or nil.
- Produces: `(ordo-native-api-key PROVIDER)`, which returns the secret string, or nil when the provider has no `:key`. When the file is missing, is not JSON, or lacks the path, it signals `user-error` naming the file and the path, never the value.
- Produces: `(ordo-native-api--root-url PROVIDER)`, which returns the URL with a trailing `/v1` removed, for `/props`.

- [x] **Step 1: Write the failing tests.**
  - `acf-providers-set-their-variable`: `(:providers (("gonk" :url "http://127.0.0.1:8080/v1") ("or" :url "https://x/api/v1" :key (:file "/k.json" :path ("or" "key")) :models ("a/b") :context 32000)))` reads to `ordo-session-providers` `equal` to the same list.
  - `acf-a-literal-provider-key-is-refused`: `:key "sk-123"` signals an error whose message contains `:providers` and `:file`, and does not contain `sk-123`.
  - `acf-a-provider-without-url-is-refused`; `acf-an-unknown-provider-key-is-refused` (`:urll`).
  - `ana-a-key-is-read-from-its-json-file`: a temp file `{"or":{"type":"api","key":"SECRET"}}` returns `"SECRET"`.
  - `ana-a-missing-key-names-the-file-not-the-secret`: the path `("or" "nokey")` signals `user-error` whose message contains the file name and `nokey`, and does not contain `SECRET`.
  - `ana-the-root-url-drops-v1`: `"http://h:8080/v1"` becomes `"http://h:8080"`, and `"http://h:8080/v1/"` does too.

- [x] **Step 2: Run** both suites. Expected: FAIL, unknown key `:providers` and `ordo-native-api-key` undefined.

- [x] **Step 3: Implement.** Add `(:providers . ordo-session-providers)` to `ordo-config--keys`, and a `:providers` branch to `ordo-config--check`. Each entry must be a cons with a non-empty string car and a plist cdr whose keys are only `:url :key :models :context`. `:url` must be a string starting with `http`. `:key` must be a plist with a string `:file` and a non-empty string-list `:path`. `:models` must satisfy `ordo-config--string-list-p`. `:context` must be a positive integer. A string `:key` gets its own message: "keep the secret out of config.eld; use :key (:file FILE :path (KEY ...))". Define `ordo-session-providers` with a docstring that shows the shape. In `ordo-native-api.el`, read the key with `json-parse-buffer :object-type 'plist` and walk `:path` with `intern`ed keywords.

- [x] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 5: Commit** `feat(native): providers in config.eld, and a key source that keeps the secret out`.

---

#### Task 2: A fake OpenAI server, and the streaming client

**Files:**
- Create: `test/fake-openai-server.el`
- Modify: `ordo-native-api.el`
- Test: `test/test-ordo-native-api.el`

**Interfaces:**
- Consumes: `ordo-native-api-provider`, `ordo-native-api-key`, `ordo-native-api--root-url` (Task 1).
- Produces, in `test/fake-openai-server.el` (`(provide 'fake-openai-server)`):
  - `(fake-openai-start SCENARIO)` returns a server handle. It is an in-process `make-network-process :server t :service t` on 127.0.0.1. SCENARIO is a plist:
    ```elisp
    (:replies                      ; one list of steps per POST /v1/chat/completions, in order
     (((:reasoning "hmm") (:text "Hel") (:text "lo")
       (:tool-call 0 "call-1" "read" "{\"pa") (:tool-call 0 nil nil "th\":\"a.el\"}")
       (:usage (:prompt_tokens 10 :completion_tokens 5 :cost 0.001))
       (:split "{\"choices\":[{\"delta\":{\"content\":\"a—b\"}}]}") ; one data line written in two halves, cut inside "—"
       (:pause 0.2)                ; a timer, never a blocking sleep
       (:http 500 "{\"error\":{\"message\":\"boom\"}}") ; answer with this status and body instead
       (:drop)                     ; close the connection without [DONE]
       (:finish "tool_calls")))    ; finish_reason, then data: [DONE]
     :models ("m1" "/x/Qwen.gguf") ; GET /v1/models
     :props (:n_ctx 4096))         ; GET /props, as default_generation_settings.n_ctx
    ```
  - `(fake-openai-url SERVER)` returns `"http://127.0.0.1:PORT/v1"`.
  - `(fake-openai-requests SERVER)` returns each chat request body, parsed to a plist, oldest first.
  - `(fake-openai-stop SERVER)`.
  - `(fake-openai-with (SERVER SCENARIO) &rest BODY)`: a macro that starts the server and binds `ordo-session-providers` to `(("fake" :url URL))`. It also binds a temp `ordo-session-directory`, a temp project directory `fake-openai-project` and `ordo-session-events-functions` to nil, inside `ordo-test-with-temp-db`. It stops the server and deletes the temp directories after BODY.
- Produces, in `ordo-native-api.el`:
  - `(cl-defun ordo-native-api-chat (provider body &key on-text on-reasoning on-done on-error))` returns the curl process. BODY is a plist for `json-serialize`, sent with `stream: true`. ON-TEXT and ON-REASONING get each delta string. Reasoning comes from `delta.reasoning` (OpenRouter) or `delta.reasoning_content` (llama.cpp). ON-DONE gets one reply plist: `(:content TEXT :reasoning TEXT :tool-calls ((:id ID :name NAME :arguments STRING) ...) :finish REASON :usage PLIST-OR-NIL)`. Tool calls are assembled by `index` across deltas. A missing id becomes `call_N`. ON-ERROR gets `(:code CODE :message MESSAGE :partial REPLY)`. CODE is the HTTP status, `curl` for a transport failure, or `stream` for an error chunk in the stream whose `code` is not an integer (an integer `code` is passed through). MESSAGE is the body's `error.message` when present. PARTIAL is what arrived before the failure. Exactly one of ON-DONE and ON-ERROR is called. No callback runs after it, even for later lines of the same chunk.
  - `(ordo-native-api-cancel PROCESS)` ends a request on purpose: it marks the process and deletes it, and then no callback runs. Port (2026-12-10): this replaces the 2026-12-05 text's "neither is called after `delete-process`". A curl that dies any other way, such as a bare `delete-process` or a kill from outside, calls ON-ERROR once.
  - `(ordo-native-api-models PROVIDER CALLBACK)` calls CALLBACK with a list of id strings, or nil on failure. A provider with `:models` answers with them, without a request. Absolute-path ids become their `file-name-base`, as the Rulings say.
  - `(ordo-native-api-context PROVIDER CALLBACK)` calls CALLBACK with the window in tokens or nil. It uses `:context` if set, else `GET ROOT/props` (`default_generation_settings.n_ctx`, else the top-level `n_ctx`).

- [x] **Step 1: Write the failing tests** in `test/test-ordo-native-api.el`. Each uses `fake-openai-with` and `ordo-test-wait-until`.
  - `ana-text-and-reasoning-stream-in-order`: replies `(:reasoning "r1") (:text "He") (:text "llo") (:finish "stop")`. ON-TEXT gets `"He"` then `"llo"`, ON-REASONING `"r1"`, and ON-DONE's `:content` is `"Hello"` with `:finish` `"stop"`.
  - `ana-a-tool-call-is-assembled-across-deltas`: the two `:tool-call` steps above give `:tool-calls` `((:id "call-1" :name "read" :arguments "{\"path\":\"a.el\"}"))`.
  - `ana-a-character-split-across-chunks-decodes`: the `:split` step gives `:content` `"a—b"`.
  - `ana-usage-is-returned`: `:usage` comes back with `:cost` `0.001`.
  - `ana-the-request-carries-auth-and-stream`: with a provider `:key` file, the fake records `Authorization: Bearer SECRET`. The body has `:stream t` and `:stream_options (:include_usage t)`.
  - `ana-an-http-error-calls-on-error-with-the-message`: `(:http 500 …)` gives `:code 500 :message "boom"`, and ON-DONE is not called.
  - `ana-a-dropped-stream-is-an-error-with-the-partial`: `(:text "par") (:drop)` gives ON-ERROR with `:partial` whose `:content` is `"par"`.
  - `ana-a-refused-connection-is-an-error`: a provider URL on a closed port gives ON-ERROR with `:code` `curl`.
  - `ana-llama-reasoning-content-is-reasoning`: llama.cpp's `reasoning_content`, split inside a multibyte character, gives `:reasoning`.
  - `ana-a-delta-arrives-before-the-stream-ends`: ON-TEXT runs before ON-DONE while the stream pauses.
  - `ana-cancelling-calls-nothing`: `(:pause 1) (:text "x") (:finish "stop")`; `ordo-native-api-cancel` on the returned process; after 1.5 s no callback has run.
  - `ana-cancelling-after-curl-exits-calls-nothing`: a cancel from inside the sentinel, after curl exited and before plz's queued answer runs, calls neither ON-DONE nor ON-ERROR.
  - `ana-a-curl-killed-from-outside-is-an-error-once`: SIGKILL to curl mid-stream gives one ON-ERROR with the partial text.
  - `ana-an-error-chunk-in-the-stream-is-an-error`: a `data:` line holding `{"error":{"code":502,...}}` after a 200 header gives `:code 502` and the message, once.
  - `ana-nothing-streams-after-an-error-chunk`: an error chunk and a text line in one write call ON-ERROR once and never ON-TEXT.
  - `ana-an-error-chunk-without-a-numeric-code-is-a-stream-error`: `"code":"rate_limited"` gives `:code stream`.
  - `ana-models-fail-to-nil`: a server with no `/models` gives nil.
  - `ana-models-come-from-the-server-and-paths-shorten`: `:models ("m1" "/x/Qwen.gguf")` gives `("m1" "Qwen")`. `ana-configured-models-need-no-request`: the fake records no `/models` request.
  - `ana-the-context-comes-from-props`: `:props (:n_ctx 4096)` gives 4096. `ana-a-configured-context-wins`: `:context 32000` gives 32000.

- [x] **Step 2: Run** the suite. Expected: FAIL, `fake-openai-start` and `ordo-native-api-chat` undefined.

- [x] **Step 3: Write `test/fake-openai-server.el`.** It parses each HTTP request from the accumulated bytes, using `Content-Length`. It answers chat requests with `HTTP/1.1 200`, `Content-Type: text/event-stream` and `Connection: close`, and writes each step as `data: {"choices":[{"index":0,"delta":…,"finish_reason":…}]}\n\n`. Steps run on a chain of `run-at-time` timers, so the test's Emacs never blocks. A scenario without `:props` or `:models` answers those paths with 404, as does any other path. Replies beyond the scripted ones answer `(:text "ok") (:finish "stop")`.

- [x] **Step 4: Implement the client.** Use `plz 'post` with `:as 'string`, `:then`, `:else`, `:noquery t`, no `:timeout` (a turn runs as long as it runs), and a `:filter`. The filter inserts the chunk at the process mark in the process buffer, as plz's default does. Once the header block ends, it decodes and handles each complete `data:` line after a marker kept in a buffer-local variable. Bytes are decoded as UTF-8 only per complete line. `data: [DONE]` ends nothing by itself: `:then` calls ON-DONE. `:else` turns the `plz-error` into ON-ERROR. The file commentary explains why ordo parses the events itself.

- [x] **Step 5: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 6: Commit** `feat(native): a streaming chat-completions client on plz, and a fake server`.

---

#### Task 3: The backend, and a turn without tools

**Files:**
- Create: `ordo-native.el`
- Test: `test/test-ordo-native.el` (create)

**Interfaces:**
- Consumes: `ordo-native-api-chat`, `ordo-native-api-context`, `ordo-native-api-provider` (Tasks 1 and 2).
- Produces: `(cl-defstruct ordo-native-backend name)` and its constructor `make-ordo-native-backend`.
- Produces: methods for `ordo-backend-name`, `start`, `prompt`, `cancel`, `answer`, `stop`, `mode`, `set-mode`, `set-model` and `set-config-option`. `steer` and `resume` come in Tasks 6 and 7; until then the defaults apply.
- Produces, set at start in the public slots:
  - `modes` is `(:currentModeId ID :availableModes [(:id "ask" :name "Ask" :description …) (:id "edit" :name "Edit" …) (:id "auto" :name "Auto" …)])`. ID is the provider's entry in `ordo-session-default-modes`, else `"ask"`.
  - `config-options` holds two `select` options. The first is `(:id "model" :name "Model" :category "model" :type "select" :currentValue MODEL :options [(:value ID :name ID) ...])`, from the provider's `:models` or the agent cache. The second is `(:id "thinking" :name "Thinking" :category "thought_level" :type "select" :currentValue "medium" :options [off low medium high])`, each value with `:name` `Off`, `Low`, `Medium` or `High`.
  - `model` and `backend-id`, which is the session id.
- Produces: `(ordo-native--state S KEY)` and `(ordo-native--put S KEY VALUE)`, which read and write the backend's own keys in `state`: `:messages` (the API messages, oldest first, the system message first), `:request` (the curl process), `:window`, `:turn` (non-nil while a turn runs) and `:steer`, `:always` and `:tool-process`, which later tasks add.
- Produces: `(ordo-native--request-body S MESSAGES TOOLS)`, which returns the plist sent. It holds `:model`, `:messages`, `:tools` (left out when empty), `:stream t`, `:stream_options (:include_usage t)`, `:usage (:include t)`, and the thinking fields from the Rulings.
- Produces: `(ordo-native--send S)`, which runs one model request for the current turn. Tasks 6, 8 and 9 extend what happens around it.

- [x] **Step 1: Write the failing tests.** Each starts a session with `(ordo-session-create (make-ordo-native-backend :name "fake") fake-openai-project "t")`, then calls `ordo-backend-start` and `ordo-session-send`.
  - `anl-start-is-idle-with-modes-model-and-thinking`: after start, the status is `idle`. `ordo-backend-mode` is `"ask"`. `ordo-session-set-thought-level` has a `thought_level` option to find. `backend-id` equals the session id. No request was made.
  - `anl-a-default-mode-applies`: with `ordo-session-default-modes` `(("fake" . "edit"))`, the mode is `"edit"`.
  - `anl-a-reply-streams-into-agent-and-thought-entries`: replies `(:reasoning "think") (:text "Hi") (:text " there") (:finish "stop")`. The entries are `user`, `thought` `"think"` and `agent` `"Hi there"`, and the status ends `idle` with `stop-reason` `"end_turn"`.
  - `anl-the-request-holds-system-user-and-thinking`: the recorded body's first message has role `"system"`, the last is `(:role "user" :content "hello")`, and there is `:chat_template_kwargs (:enable_thinking t)` and `:reasoning (:effort "medium")`.
  - `anl-thinking-off-maps-to-both-dialects`: `ordo-session-set-thought-level` `"off"` gives `:enable_thinking :false` and `:reasoning (:enabled :false)` in the next body. THEN is called, and `info-changed` runs.
  - `anl-set-mode-applies-at-once-and-says-mode`: `ordo-session-set-mode` `"auto"` sets `:currentModeId`, runs `info-changed` with ENTRY `mode`, and calls THEN.
  - `anl-set-model-changes-the-next-request`: `ordo-session-set-config-option` `"model"` `"m2"` updates `model` and the option's `:currentValue`, and the next body has `:model "m2"`.
  - `anl-usage-fills-used-size-and-cost`: two turns with usage `(:prompt_tokens 100 :completion_tokens 20 :cost 0.001)` then `(:prompt_tokens 200 :completion_tokens 30 :cost 0.002)`. `ordo-session-usage-summary` gives `:used 230`, `:size 8192` and `:cost 0.003`.
  - `anl-a-refused-connection-ends-the-turn-idle` (Review Focus 4): with a closed port, a `notice` entry has `:error` and text naming the failure, the status is `idle`, `stop-reason` is `"error"`, and the session is not `failed`. A second prompt then reaches a working server: rebind the provider URL and check the server records the request.
  - `anl-a-dropped-stream-keeps-the-partial-reply` (Review Focus 4): `(:text "par") (:drop)`. The `agent` entry reads `"par"`, the next request's messages hold `(:role "assistant" :content "par")`, and the status is `idle`.
  - `anl-cancel-mid-stream-keeps-partial-text`: `(:text "par") (:pause 2) (:text "t") (:finish "stop")`. `ordo-session-cancel` after `"par"` arrives leaves the status `idle`, `stop-reason` `"cancelled"`, and the messages end with an assistant `"par"`. The curl process is dead.
  - `anl-no-model-fails-with-a-notice`: a provider with no `:models`, an empty agent cache and a nil `model` makes start set `failed` with a notice naming the provider.

- [x] **Step 2: Run** the suite. Expected: FAIL, `make-ordo-native-backend` undefined.

- [x] **Step 3: Implement.**
  - Start calls `ordo-session-startup-step` `(:ready t)` and then `(ordo-session-turn-ended s nil)`, as `ordo-acp--ready` does, so prompts queued while it was starting are sent. It also asks `ordo-native-api-context` for the window (default 8192) and stores it under `:window`. The system message is a placeholder string until Task 8.
  - A prompt appends the user message, sets `:turn`, and calls `ordo-native--send`.
  - The first text or reasoning delta of a reply adds an entry, and later deltas `ordo-session-update-entry` it. A reply that ends with no tool calls appends the assistant message, clears `:turn`, and calls `ordo-session-turn-ended` `"end_turn"`.
  - An error appends the partial text, if any, as an assistant message. It adds a `notice` with `:text` "The model request failed: MESSAGE" and `:error (:code :message)`, then calls `ordo-session-turn-ended` `"error"`.
  - Cancel calls `ordo-native--abort` and then `ordo-session-turn-ended` `"cancelled"`, and only when `:turn` is set. Stop calls `ordo-native--abort` only, because `ordo-session-end` sets `done`. `ordo-native--abort` deletes the request process, keeps the partial reply as an assistant message, and clears `:turn`.
  - Usage merges into the `usage` slot and runs `ordo-session-info-changed`.

- [x] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 5: Commit** `feat(native): a session backend that streams a model's reply`.

---

#### Task 4: Choosing a native agent, model lists at session start, and the model column

Port (2026-12-10): rewritten from the 2026-12-05 text. There is no idle timer, the picker offers "<provider> · default" until a list has been fetched, `m` refuses a native session, and the agent cache is filled through `ordo-session--note-agent`. Line numbers cite main at `14fb5d0`.

**Files:**
- Modify: `ordo-session.el:160-165` (`ordo-session-make-backend`), `ordo-session.el:784` (`ordo-session-save`), `ordo-session.el:1039-1058` (`ordo-session-load-stored`)
- Modify: `ordo-db.el:107` (`ordo-db-schema-version` 7 and its docstring), `ordo-db.el:239-270` (`ordo--migrate-db`, the `sessions` table at line 258)
- Modify: `ordo-sessions.el:58` (`ordo-session--choose-backend`), `ordo-sessions.el:97-121` (`ordo-session--installed-p`, `ordo-session--pick-agent`), `ordo-sessions.el:150` (the not-on-PATH error in `ordo-session-new`), `ordo-sessions.el:576` (`ordo-session-distill`)
- Modify: `ordo-native.el` (start fetches the provider's model list and resolves a missing model)
- Modify: `README.org` ("Configuration": picking a provider and model; the schema column needs a restart)
- Test: `test/test-ordo-migration.el`, `test/test-ordo-session-store.el`, `test/test-ordo-sessions.el`, `test/test-ordo-native.el`

**Interfaces:**
- Consumes: `ordo-native-api-models` (Task 2), `make-ordo-native-backend` (Task 3), `ordo-session--note-agent` (`ordo-session.el:1016`), which caches the models of a session's `config-options` on every `info-changed`.
- Produces: `ordo-session-make-backend` returns an `ordo-native-backend` for a name in `ordo-session-providers`, which is checked before `ordo-session-backends`. Its callers, `ordo-session-load-stored`, `ordo-session-adopt-transcript`, `ordo-crew--start-member` and `ordo-self`, then all get native backends with no change of their own.
- Produces: `ordo-session--installed-p` is non-nil for a configured provider.
- Produces: native start calls `ordo-native-api-models` for its provider. When the list arrives, start fills the `model` option of `config-options` and runs `ordo-session-info-changed`, so `ordo-session--note-agent` writes the cache. The backend writes no cache entry itself. A session with no model takes the provider's first `:models` entry, else the first served id, before it becomes `idle`. A failed fetch leaves the cache alone. When the session has no model and the fetch fails, start fails with a notice naming the provider, through `ordo-session-set-status` (`starting` to `failed` is in the transition table).
- Produces: the `sessions` table gains `model TEXT`. `ordo-session-save` writes `(ordo-session-model s)`, and `ordo-session-load-stored` restores it.
- Produces: `ordo-session-distill` signals a `user-error` for a session whose backend is an `ordo-native-backend`: "Distill needs MCP, which native sessions get in part 2". Part 2 follows part 1 directly and lifts the refusal.

- [ ] **Step 1: Write the failing tests.**
  - `am-a-v6-database-gains-the-model-column`: drop nothing and set `user_version` to 6. After `ordo--migrate-db`, `ordo--column-exists-p db "sessions" "model"` is true and the version is 7. Update `am-a-v5-database-gains-the-sessions-table`'s expected column list to end in `"model"`.
  - `ass-the-model-survives-the-store`: a session with model `"m1"` is saved, cleared and loaded, and `ordo-session-model` is `"m1"`.
  - `asn-a-provider-makes-a-native-backend`: with `ordo-session-providers` `(("gonk" :url "http://x/v1"))`, `(ordo-session-make-backend "gonk")` is an `ordo-native-backend` named `"gonk"`, and `ordo-session--installed-p "gonk"` is non-nil with no `gonk` program on `PATH`.
  - `asn-the-picker-offers-a-provider-default-until-its-list-is-known`: with an empty cache, the picker's choices include `"gonk · default"`. With the cache holding `("gonk" "qwen")`, they include `"gonk · qwen"`. Stub `completing-read` to capture the collection.
  - `asn-choose-backend-offers-providers`: the `completing-read` collection of `ordo-session--choose-backend` with ASK contains `"gonk"`.
  - `asn-distill-refuses-a-native-session`: `ordo-session-distill` on a native session signals a `user-error` that names part 2, and starts no session.
  - `anl-starting-a-session-fetches-the-models`: after `ordo-backend-start`, the fake records a `/v1/models` request, and `ordo-test-wait-until` sees `(plist-get (ordo-session--agents) :models)` contain `("fake" "m1")`.
  - `anl-a-default-session-takes-the-first-served-model`: a session with a nil model on a fake whose `:models` is `("m1" "m2")` becomes `idle` with model `"m1"`, and the first chat request carries `:model "m1"`.
  - `anl-a-failed-fetch-keeps-the-cache`: a closed port leaves a cached `("fake" "old")` unchanged, and a session that has a model still starts.
  - `anl-no-model-and-no-list-fails-with-a-notice`: a closed port and a nil model make start set `failed` with a notice naming the provider.

- [ ] **Step 2: Run** the four suites. Expected: FAIL.

- [ ] **Step 3: Implement.** Use `ordo--ensure-column db "sessions" "model" "TEXT"` after the `CREATE TABLE`. `ordo-session-make-backend` calls `(require 'ordo-native)` and `(make-ordo-native-backend :name name)` for a provider, with a `declare-function`. The picker loops over `ordo-session-backends` for ACP agents (default plus cached models), then over `ordo-session-providers` (a default entry, plus cached models or the provider's `:models`). The not-on-PATH error is kept for ACP names. No timer and no load-time fetch.

- [ ] **Step 4: Run** the four suites, then `bash test/run.sh`. Expected: PASS, then exit 0. The schema column needs an Emacs restart the first time; the README and the handoff say so.

- [ ] **Step 5: Commit** `feat(native): pick a provider and model, with model lists fetched at session start`.

Built on 2026-12-10. What the build settled:

- The picker shows "<provider> · default" only while neither the cache nor `:models` names a model for the provider. Once a list is known, it shows the models.
- A session that has a model is `idle` at once, and its list arrives later. A session without one stays `starting` until the list arrives, and a list that arrives after the session ended is ignored.
- `ordo-session-load-stored` restores the model for every backend, ACP ones included. An ACP resume then asks the agent for the stored model, as a crew start does.
- Two tests changed with the code: `asn-a-prefix-argument-asks` reads the backend collection as strings, because it now holds provider names too, and `anl-no-model-fails-with-a-notice` waits for `failed`, because the model list is fetched asynchronously.

---

#### Task 5: The six tools

Port (2026-12-10): `ordo-native-tools.el` holds the whole permission rule, the outside-the-project check and the mode table in `ordo-native-tools-asks-p`, and it joins `ordo-loop-forbidden-targets` in this task (Scott, 2026-12-10), so a self-improvement proposal cannot loosen it. `ordo-native.el` only calls `ordo-native-tools-asks-p` and never decides by mode itself. Line numbers cite main at `14fb5d0`.

**Files:**
- Create: `ordo-native-tools.el`
- Modify: `ordo-loop.el:78` (`ordo-loop-forbidden-targets` gains `"ordo-native-tools.el"`, and its docstring says why)
- Modify: `README.org` ("Self-improvement": the list of files a proposal may not change)
- Test: `test/test-ordo-native-tools.el` (create), `test/test-ordo-loop.el`

**Interfaces:**
- Consumes: `ordo-acp-fs-read` and `ordo-acp-fs-write` (`ordo-acp-fs.el:93`, `:181`; the second is `(ordo-acp-fs-write SESSION PARAMS REPLY)`), and `ordo-session-project`.
- Produces: `ordo-native-tools-definitions`, a function of no arguments that returns the vector of six OpenAI tool plists, `(:type "function" :function (:name :description :parameters JSON-SCHEMA))`. The arguments are:
  - `read`: `path`, optional `offset` (1-based line) and `limit`.
  - `write`: `path` and `content`.
  - `edit`: `path`, `old_string` and `new_string`.
  - `shell`: `command` and optional `timeout` in seconds.
  - `grep`: `pattern`, optional `path` and `glob`.
  - `find`: `glob` and optional `path`.
- Produces: `(ordo-native-tools-resolve SESSION PATH)` returns an absolute file name; a relative PATH is taken from the project.
- Produces: `(ordo-native-tools-outside-p SESSION FILE)` is non-nil when `file-truename` of FILE is not under `file-truename` of the project. For a file that does not exist yet, the check uses its nearest existing parent.
- Produces: `(ordo-native-tools-paths TOOL ARGS)` returns the paths the call touches. `grep` and `find` without `path` give the project, and `shell` gives none.
- Produces: `(ordo-native-tools-asks-p TOOL MODE OUTSIDE)` returns non-nil when the call must ask.
- Produces: `(ordo-native-tools-entry TOOL ARGS SESSION)` returns the tool entry's fields `(:title :kind :rawInput :locations)`. `:rawInput` is ARGS.
- Produces: `(ordo-native-tools-run SESSION TOOL ARGS LIMIT DONE)` returns a process for `shell`, `grep` and `find`, else nil. It calls DONE once with `(:text STRING :failed BOOL :content ITEMS)`. ITEMS are ACP content items: `edit` and `write` give a `diff` item `(:type "diff" :path :oldText :newText)`, and the others give `(:type "content" :content (:type "text" :text TEXT))`. LIMIT is the most characters TEXT may hold.
- Produces: `(ordo-native-tools-cut TEXT LIMIT)` returns TEXT when it fits. Otherwise it keeps the first and last LIMIT/2 characters around the line `[... N characters cut ...]`.
- Produces: `defcustom ordo-native-tools-shell-timeout`, 120 seconds, and `defvar ordo-native-tools-rg-program` `"rg"`.

The permission table is exactly the spec's. `ordo-native-tools-asks-p` returns:

| TOOL | `ask` | `edit` | `auto` | OUTSIDE non-nil |
|---|---|---|---|---|
| `read` `grep` `find` | nil | nil | nil | t |
| `write` `edit` | t | nil | nil | t |
| `shell` | t | t | nil | t |
| any `crew_*` | nil | nil | nil | nil |

- [ ] **Step 1: Write the failing tests.** Use a temp project and an `ordo-session` on an `ordo-test-backend`.
  - `ant-the-permission-table`: every cell of the table above, as a `dolist` over `(TOOL MODE OUTSIDE EXPECTED)` rows.
  - `ant-a-symlink-out-of-the-project-is-outside` (Review Focus 2): `project/link` pointing to a temp dir outside is outside, and so is `link/x`.
  - `ant-dotdot-out-of-the-project-is-outside` (Review Focus 2): `"../other/x"` and an absolute path under the project's parent are outside. `"src/../a.el"` is inside.
  - `ant-a-new-file-inside-is-inside`: `"new/dir/f.el"`, which does not exist yet, is inside.
  - `ant-read-numbers-lines-and-honours-a-range`: a file `"a\nb\nc\n"` with `offset` 2 and `limit` 1 gives text containing `"2\tb"` and not `"a"`.
  - `ant-read-sees-an-unsaved-buffer`: a visiting buffer edited and not saved is what `read` returns.
  - `ant-read-of-a-missing-file-fails`: `:failed t`, and the text names the path.
  - `ant-read-of-a-binary-file-says-so`: a file holding a NUL byte gives `:failed t` with text containing `binary`.
  - `ant-edit-replaces-one-exact-string`: the file changes, and `:content` is a `diff` item with the old and new text.
  - `ant-edit-fails-when-absent` and `ant-edit-fails-when-not-unique`: `:failed t`. The second's text says the string occurs 2 times. The file is unchanged.
  - `ant-edit-goes-through-a-visiting-buffer`: with the file visited and unmodified, the buffer shows the new text and is unmodified afterwards.
  - `ant-a-write-over-unsaved-edits-raises-a-conflict`: the buffer is modified. `write` adds a `conflict` entry, the session goes `needs-you`, and DONE has not been called. `ordo-session-resolve-conflict` with `keep` calls DONE with `:failed t`.
  - `ant-shell-returns-output-and-exit-code`: `"echo hi; exit 3"` gives text containing `hi` and `exit code 3`, with `:failed t`.
  - `ant-shell-times-out`: `"sleep 5"` with `timeout` 1 gives `:failed t` and text containing `timed out after 1`, and the process is dead.
  - `ant-shell-runs-in-the-project`: `"pwd"` prints the project.
  - `ant-grep-finds-with-and-without-ripgrep`: run once as is (skip when `rg` is absent) and once with `ordo-native-tools-rg-program` bound to nil. Both find `"needle"` in `a.el` and report `a.el:1:`.
  - `ant-find-matches-a-glob`: `"*.el"` lists `a.el` and not `b.txt`, with and without `rg`.
  - `ant-output-is-cut-keeping-start-and-end`: a text of 1000 `x`s, then `END`, cut to 100, starts with `x`, ends with `END`, contains `characters cut`, and is at most 100 plus the note's length.
  - `alo-the-native-permission-rule-is-a-forbidden-target` (in `test/test-ordo-loop.el`): a proposal whose diff touches `ordo-native-tools.el` is refused with a reason naming the file.
  - `ant-tool-output-is-cut-to-the-limit`: `shell` `"seq 1 100000"` with LIMIT 200 gives text that contains `"1\n"`, `"100000"` and `characters cut`.

- [ ] **Step 2: Run** the suite. Expected: FAIL.

- [ ] **Step 3: Implement.**
  - `read`, `write` and `edit` call `ordo-acp-fs-read` and `ordo-acp-fs-write` with a resolved `:path`. The test for a missing path is the tool's own, so `ordo-acp-fs-resolve` is not used. A `jsonrpc-error` becomes `:failed t` with its message. `write` and `edit` report DONE from the `ordo-acp-fs-write` REPLY callback.
  - `shell` runs `(make-process :command (list shell-file-name shell-command-switch COMMAND) :connection-type 'pipe :noquery t)` with `default-directory` at the project, stderr merged. A timer deletes the process at the timeout.
  - `grep` runs `rg --line-number --no-heading --color never -e PATTERN [-g GLOB] PATH` when `(executable-find ordo-native-tools-rg-program)` finds it, else `grep -rnE -e PATTERN [--include=GLOB] PATH`.
  - `find` runs `rg --files -g GLOB PATH`, else filters `directory-files-recursively` with `wildcard-to-regexp`. A glob with no `/` matches the file name, and one with `/` matches the relative path.
  - Paths in the output are made relative to the project.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): read, write, edit, shell, grep and find`.

Built on 2026-12-10. What the build settled:

- `ordo-native-tools-definitions` returns a list; the request body turns it into a vector.
- An unknown mode asks as `ask` does.
- Every tool process gets end-of-file on its input at once, so `cat`, or ripgrep given no path, never waits for the timeout. ripgrep is always given a path.
- `grep` exit code 1 is "No matches.", not a failure. `find` without ripgrep runs in Emacs and returns no process.
- A `shell` result shows `[exit code N]` only for a non-zero exit.
- The security review of Task 5 (2026-12-10) changed the rule. A dangling symlink resolves to its target, so it counts as outside when it points out. A remote (TRAMP) path is refused in `ordo-native-tools-resolve` before anything touches it. A write or edit of a guarded path (`ordo-native-tools-guarded`: under `.git` or `.githooks`, or named `.envrc`, `.dir-locals.el` or `.dir-locals-2.el`) asks in every mode but Auto. A tool process is killed once its output passes four times the limit, and the model's `timeout` is capped by `ordo-native-tools-shell-timeout` and ignored unless it is a positive number. Malformed arguments are an error result. Only the crew's own tool names skip the ask. The mode list and its check (`ordo-native-tools-modes`, `ordo-native-tools-check-mode`) moved into the forbidden file, and the permission symbols joined `ordo-loop-forbidden-symbols`. `ant-tool-output-is-cut-to-the-limit` now prints 150 lines instead of 100000, because output past four times the limit stops the command.
- The re-review (2026-12-10) closed three more escapes. Guarded names match in any case, because drvfs and macOS write `.GIT/config` to `.git/config`. A guarded directory name is guarded as the last component too, because `.git` is a file in a worktree or a submodule. Every definition of the permission section, and the helpers that bound a run, are in `ordo-loop-forbidden-symbols`, which a test checks. `.gitmodules` and `.env` stay unguarded: neither makes git or Emacs run code.
- Tests added beyond the list: `ant-an-unknown-mode-asks`, `ant-paths-name-what-a-call-touches`, `ant-the-definitions-name-six-tools`, `ant-the-entry-uses-acp-kinds-and-raw-input`, `ant-write-creates-a-file-with-a-diff`, `ant-shell-input-is-closed`, `ant-grep-with-no-match-is-not-a-failure`.

---

#### Task 6: Tool calls in the turn: permissions, cancel and steering

Port (2026-12-10, after the security review of Task 5):

- The tool dispatch lives in `ordo-native-tools.el`, the forbidden file. It takes a call, decides with `ordo-native-tools-call-asks-p` (outside paths, guarded paths and the mode table, in one place), and runs it with `ordo-native-tools-run`. `ordo-native.el` only hands it the calls and the session's mode, and never decides by itself whether a call asks. Its symbols join `ordo-loop-forbidden-symbols`.
- `crew_*` calls go to the crew only for the names in `ordo-native-tools-crew-tools`, the tools `ordo-crew--mcp-tools` registers. Any other `crew_` name is an unknown tool.
- `always` (allow_always) never covers a call that is outside the project or that writes a guarded path (`ordo-native-tools-guarded`); those ask each time, and their prompt offers no `always`.
- A call whose path is remote, or whose arguments are malformed, is answered with the error result of `ordo-native-tools-run` and never asks.

**Files:**
- Modify: `ordo-native.el`, `ordo-native-tools.el` (the dispatch)
- Test: `test/test-ordo-native.el`, `test/test-ordo-native-tools.el`

**Interfaces:**
- Consumes: everything Task 5 produces; `ordo-session-request-permission`, `ordo-session-answer` and `ordo-session-pending-conflicts` (`ordo-session.el`).
- Produces: `ordo-backend-steer` for `ordo-native-backend`, which returns t.
- Produces: `ordo-backend-answer` for `ordo-native-backend`. REQUEST is `(:call CALL :outside BOOL)`, and CHOICE `always` adds the tool name to `:always`.
- Produces: permission options `[(:optionId "allow" :name "Allow" :kind "allow_once") (:optionId "always" :name "Always allow" :kind "allow_always") (:optionId "deny" :name "Deny" :kind "reject_once")]`. The `always` option is left out when OUTSIDE.
- Produces: `(ordo-native--run-calls S CALLS)`, which runs CALLS in order and then calls `ordo-native--send`. Task 10 adds crew tools to the same dispatch.
- Port (2026-12-10): three rules from today's `ordo-session.el`.
  - A call that must ask goes through `ordo-session-request-permission` (`ordo-session.el:533`), the shared queue, which sets `needs-you` and records `asked-from`. The backend never sets `needs-you` or any other status itself, and the answer returns through `ordo-session-answer` (`:545`), which settles the session.
  - `ordo-session-steer` (`ordo-session.el:381`) adds the user entry for a steer. The native `ordo-backend-steer` only queues the text for the next request and never adds an entry.
  - Steer at an open permission prompt denies it through `(ordo-session-answer s 'deny)`, never by a status write, so the session settles through `ordo-session--settle` and `asked-from`.

- [ ] **Step 1: Write the failing tests.** Each scripts two or more replies. The first ends with tool calls and the next with text.
  - `anl-a-read-runs-without-asking-and-continues`: the call `read {"path":"a.el"}` in `ask` mode. A `tool` entry goes `pending`, then `in_progress`, then `completed`, with `:kind "read"` and `:rawInput (:path "a.el")`. The second request's messages hold the assistant's `tool_calls` and `(:role "tool" :tool_call_id "call-1" :content …)` with the file text. The turn ends `idle`.
  - `anl-an-edit-in-ask-mode-asks`: the session goes `needs-you`, and the permission entry has the three options and `:toolCall` with `:kind "edit"`. `ordo-session-answer` `allow` runs it, and the tool entry has a `diff` item.
  - `anl-a-denied-call-tells-the-model`: `deny` makes the tool result say "denied by the user". The file is unchanged and the turn continues.
  - `anl-always-allows-that-tool-for-the-session`: `always` on the first `edit`. A second `edit` in a later reply does not ask, and a `shell` call still asks.
  - `anl-edit-mode-edits-but-shell-asks` and `anl-auto-mode-asks-nothing-inside`.
  - `anl-outside-the-project-asks-in-auto-without-always`: in `auto`, `read {"path":"/tmp/…"}` asks, and the options have no `allow_always`.
  - `anl-malformed-tool-arguments-become-an-error-result` (Review Focus 3): the arguments `"{\"path\":"` give a `failed` tool entry. The tool message says the arguments are not valid JSON, the next request is sent, and the status ends `idle`.
  - `anl-an-unknown-tool-becomes-an-error-result` (Review Focus 3): the name `"browse"` gives a `failed` entry and a result naming the known tools.
  - `anl-cancel-adds-cancelled-results`: a reply asks for two `shell` calls in `auto`. The first is `"sleep 5"`. Cancel while it runs leaves both calls with tool messages `"cancelled by the user"`, the shell process dead, the status `idle` and `stop-reason` `"cancelled"`. A new prompt's request is accepted: check that every `tool_calls` id in it has a `tool` message.
  - `anl-cancel-at-a-permission-prompt-ends-the-turn`: `ordo-session-cancel` while `needs-you` leaves the permission entry `:answer deny`, the call's result `"cancelled by the user"`, and the status `idle`.
  - `anl-steer-during-a-stream-arrives-before-the-next-request`: `ordo-session-steer` `"use b.el"` while reply 1 streams. Request 2's messages end with the tool results and then `(:role "user" :content "use b.el")`.
  - `anl-steer-during-the-last-reply-runs-another-request`: steer while a reply with no tool calls streams. The turn does not end. A further request carries the steer text, and the turn ends after its reply.
  - `anl-steer-waits-for-a-running-tool`: steer while `shell` `"sleep 0.5"` runs. The tool completes with its real output, and the steer text follows its result.
  - `anl-steer-at-a-permission-prompt-denies-then-delivers`: the pending call's result is "denied by the user", and the steer text follows it in the next request.
  - `anl-steer-adds-one-user-entry`: one steer during a stream gives exactly one `user` entry with its text, the one `ordo-session-steer` adds.
  - `anl-a-permission-sets-asked-from`: while a call asks, `asked-from` is `working`, and after `allow` the status is `working` again, then `idle` at the turn's end.
  - `anl-ending-mid-shell-kills-it-and-stays-done` (Review Focus 5): `ordo-session-end` while `"sleep 5"` runs. The process is dead, the status is `done`, and after 0.5 s it is still `done`, with no new request and the queue unsent.

- [ ] **Step 2: Run** the suite. Expected: FAIL.

- [ ] **Step 3: Implement.**
  - Each call adds its `tool` entry `pending` from `ordo-native-tools-entry`. It is checked against `ordo-native-tools-asks-p` with the current mode, `:always` and OUTSIDE (any path from `ordo-native-tools-paths` outside). An allowed call is set `in_progress` and run. Its DONE appends the tool message, updates the entry to `completed` or `failed` with `:content`, and runs the next call.
  - Tool output is cut to 25 % of the window (Rulings).
  - Steering appends to `:steer` and adds no entry. Before every request, `:steer` is drained into user messages. A reply with no tool calls continues the loop instead of ending while `:steer` is non-empty. When a permission is open, steer pushes the text first and then calls `(ordo-session-answer s 'deny)`.
  - `ordo-native--abort` kills `:tool-process`, resolves pending conflicts with `cancelled` (as `ordo-acp--cancel-conflicts` does), and gives every call of the last assistant message that has no result a `"cancelled by the user"` result.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [ ] **Step 5: Commit** `feat(native): tool calls with permissions by mode, cancel and steering`.

Built on 2026-12-10. What the build settled:

- The dispatch is `ordo-native-tools-dispatch` (SESSION CALL MODE &key LIMIT ASK RUN DONE). It parses the call (`ordo-native-tools-parse`), refuses an unknown name or arguments that are not a JSON object with an error result, decides with `ordo-native-tools-call-asks-p`, and runs the tool. The session's `always` list (`:always` in the session state) is read and written only there. `always` covers a call only when `ordo-native-tools-always-covers-p` holds: inside the project and touching no guarded path. An `always` answer to a prompt that did not offer it (the chat's `!` sends it regardless) allows that call once. Every definition of the dispatch section is in `ordo-loop-forbidden-symbols`, and `ant-every-permission-definition-is-a-forbidden-symbol` now reads that section too.
- REQUEST is `(:call CALL :answer FN)`, not `(:call CALL :outside BOOL)`: FN is the dispatch's answer, so `ordo-backend-answer` only calls it and the always list stays in the forbidden file.
- A `crew_*` name in `ordo-native-tools-crew-tools` gives the error result "is a crew tool, and this session is not a crew member" until Task 10 sends it to the crew. Any other name, `crew_`-prefixed or not, is an unknown tool.
- Steering skips the calls not yet started: once `:steer` holds text, each remaining call of the reply gets the result "not run: the user sent a new message first", and the next request carries the steer. A running tool finishes first, and an open prompt is denied through `ordo-session-answer`. This is how steering arrives before the agent's next action.
- Steering text that never reached a request, because the turn was cancelled or failed, is kept in the messages as user messages, since `ordo-session-steer` has already shown it.
- Cancel at a prompt leaves the card answered `deny`, which `ordo-session-cancel` writes before the backend sees the cancel. Ending the session at a prompt answers it `cancelled` (the backend's stop drops the requests).
- The tool-round cap is `ordo-native-max-tool-rounds`, a `defvar` of 50. A reply past it has each call answered "not run: the turn reached its limit of N rounds of tool calls", a notice says so, and the turn ends with stop reason `max_turn_requests`, which keeps the queue as any short stop does.
- `ordo-session-answer` shows the next request only when it is not shown yet. The native answer can run a call and reach the next one, which asks through `ordo-session-request-permission` before `ordo-session-answer` returns; without the check its card was shown twice. Test: `anl-a-second-call-asks-once-after-an-answer`.
- `ordo-native-tools-run` calls DONE once: an error raised after DONE ran comes from DONE's own work and is passed on.
- An assistant message with tool calls has `content` null when the reply had no text. Tool entries carry `:content` as a vector, as ACP's do.
- The review of Task 6 (2026-12-10) changed five things:
  - Ruling (controller, 2026-12-10, accepting the builder's call over the review's first proposal): a path whose symlinks cannot be followed counts as outside and guarded. A cycle makes `file-truename` signal a plain `error`, so such a call asks in every mode and is never covered by `always`. Any other error in the rule makes `ordo-native-tools-call-asks-p` ask. An error in the loop no longer leaves a session `working`. An error before a call's result becomes that call's result. An error after it, including one from a tool's sentinel, answers every open call with the error and fails the turn (`ordo-native--internal-error`).
  - The dispatch reads the mode from the session and queues the permission request itself. It is `ordo-native-tools-dispatch` (SESSION CALL &key LIMIT LIVE DISPLAY RUN PROCESS DONE). ordo-native.el gives it only the `toolCall` display fields and a LIVE predicate, and `ordo-backend-answer` forwards to `ordo-native-tools-answer`, so a proposal that changes that line names a forbidden symbol.
  - Error results cut the model's echoed name and arguments to 200 characters.
  - Ids repeated within one reply get a suffix (`dup_2`), so each call gets its own result.
  - Ruling (controller, 2026-12-10): a tool process does not inherit an environment variable whose name ends in `_API_KEY`, `_TOKEN` or `_SECRET`, or contains `PASSWORD`, in any case (widened by the next ruling below). The pattern is `ordo-native-tools-secret-environment`, in the forbidden file and in `ordo-loop-forbidden-symbols`.
- Ruling (controller, 2026-12-10, completing Scott's decision that proposals cannot loosen native permissions): the mode that decides and the `always` list live only in `ordo-native-tools--store`, a weak hash keyed by session in the forbidden file, behind `ordo-native-tools--mode`, `--set-mode`, `--always` and `--allow-always`. Dispatch and `ordo-backend-mode` read through them, and `set-mode` and start write through the setter. The session's `modes` object is for display only, rebuilt from the kept mode, and `:always` is no longer in the session state. `ordo-native.el` joins `ordo-loop-forbidden-targets`, so a proposal cannot change the native backend at all. An error while running a call after `allow` is that call's result. The environment pattern is widened to names ending in `_KEY` or `_PAT`, or containing `SECRET`, `TOKEN`, `PASSW` or `CREDENTIAL`, in any case.
- Ruling (controller, 2026-12-10): the starting mode is chosen in the forbidden file. `ordo-native-tools-starting-mode` reads the backend's entry in `ordo-session-default-modes`, checks it with `ordo-native-tools-check-mode`, and falls back to `ask` when the entry is missing or invalid. ordo-native.el only calls it, on one line that names it, and it is in `ordo-loop-forbidden-symbols`.
- Tests added beyond the list: `anl-always-never-covers-a-guarded-write`, `anl-a-second-call-asks-once-after-an-answer`, `anl-ending-at-a-permission-prompt-answers-it-cancelled` and `anl-tool-rounds-are-capped`. `anl-the-request-holds-system-user-and-thinking` now expects the six tools in the request.

---

#### Task 7: The message log, and resume

Port (2026-12-10): the log is a second file per session, so `d` and `m` move it together with the transcript. Both reach `ordo-session-delete` (`ordo-session.el:869`): `d` with the dated trash directory and `m` with `ordo-session-archive-directory` (`ordo-sessions.el:516`). The move goes in that one shared path. Resume enters through `starting`. A transcript adopted without a database row has no log and cannot resume natively; it stays a read-only record, as an ACP session without `session/load` does.

**Files:**
- Modify: `ordo-native.el`
- Modify: `ordo-session.el:869` (`ordo-session-delete` moves the session's log beside its transcript)
- Test: `test/test-ordo-native.el`, `test/test-ordo-session-store.el`

**Interfaces:**
- Consumes: Tasks 3 and 6.
- Produces: `(ordo-native-log-file S)` returns `ORDO-SESSION-DIRECTORY/.native/BACKEND-ID.jsonl`.
- Produces: `(ordo-native--log S RECORD)` appends RECORD, `(:message MSG)` or `(:compact N :summary TEXT)`, as one JSON line, with `write-region` APPEND, `utf-8-unix` and the directory made first. A failed write adds one notice per session and does not stop the turn.
- Produces: `(ordo-native-log-read FILE)` returns `(MESSAGES . HISTORY)`. MESSAGES are every logged message, for the entries. HISTORY is the messages after the compactions are applied, for the model. A malformed line is skipped.
- Produces: `(ordo-native--entries MESSAGES)` returns entry plists as Task 3 and 6 make them live: user, agent and thought (when the message has reasoning), and tool with status and content from its result. Each has `:replayed t`.
- Produces: `ordo-backend-resume` for `ordo-native-backend`.
- Produces: `ordo-session-delete` moves `ORDO-SESSION-DIRECTORY/.native/BACKEND-ID.jsonl`, when it exists, into a `.native/` directory under the same DIR the transcript goes to, under the same overwrite rule. `ordo-session.el` computes that path itself and does not `require` `ordo-native`.

- [x] **Step 1: Write the failing tests.**
  - `anr-every-reply-and-result-is-logged-in-turn`: after a turn of user, an assistant tool call, a tool result and an assistant text, the log has four `message` lines in that order. The system message is not logged; it is rebuilt.
  - `anr-the-log-is-written-during-the-turn`: while the second reply is paused, the log already holds the tool result.
  - `anr-resume-rebuilds-entries-as-replayed`: save, clear the registry, `ordo-session-load-stored`, and `ordo-backend-resume`. The entries are `user`, `tool` (`completed`) and `agent`, each `:replayed t`. The status is `idle`, `stale` is nil, and the model is the stored one.
  - `anr-resume-continues-the-conversation`: a prompt after resume sends a request whose messages are the system message, the logged history and the new user message.
  - `anr-a-log-ending-in-tool-calls-resumes` (Review Focus 1): a log whose last line is an assistant message with `tool_calls` and no results. After resume, the next request has one `tool` message per call, reading "interrupted: Emacs stopped before this tool finished", and the fake accepts it.
  - `anr-a-malformed-line-is-skipped`: a junk line between two messages leaves both messages.
  - `ass-delete-moves-the-native-log-with-the-transcript`: a session with a transcript and a log, deleted to a temp DIR, leaves neither file in `ordo-session-directory`, and both are under DIR.
  - `ass-an-archive-moves-the-native-log-too`: the same with `ordo-session-archive-directory` as DIR, the path `m` uses.
  - `anr-resume-enters-through-starting`: the status events of a resume are `starting` then `idle`, and no `set-status` call is refused.
  - `anr-resume-without-a-log-says-so`: a missing log gives a notice, the status `idle`, and an empty history.

- [x] **Step 2: Run** the suite. Expected: FAIL.

- [x] **Step 3: Implement.** Log the user message when sent, each assistant message when its reply ends (cancel and error included), each tool message when DONE fires, and each steer message when drained. Resume sets `entries` nil and `stale` t as `ordo-acp--load-session` does (`ordo-acp.el:417-419`). It adds the rebuilt entries, then clears `stale` when any `user`, `agent`, `tool` or `thought` entry exists, else sets `appended`. It applies the default mode, adds the startup steps `(:resumed ID)` and `(:ready t)`, and ends with `(ordo-session-turn-ended s nil)`.

- [x] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 5: Commit** `feat(native): a message log per session, and resume from it`.

What the build settled (2026-12-11):

- **The log is named after the session id**, `ordo-session-native-log` in `ordo-session.el` (`ORDO-SESSION-DIRECTORY/.native/ID.jsonl`, or under DIR), and `ordo-native.el` uses the same function, so the two paths cannot drift. A native session's `backend-id` is its id, so this is the record's `BACKEND-ID.jsonl`; naming it after the id also lets a transcript adopted without its row find its log. `ordo-native-log-file` is not defined.
- **Every message is logged where it joins the conversation**, in `ordo-native--append`: the user message, each assistant message (cancel and error included), each tool result, each drained steer message and every "cancelled", "not run" or "interrupted" result. The system message is never logged.
- **Appending is the write; there is no temp-and-rename.** A rewrite per message would cost the whole log each time. An append never touches earlier lines, so a crash loses at most the line being written. The first write of each run checks the file's last byte and, when a crash left a line without its newline, starts a new line first, so the half line spoils only itself and `ordo-native-log-read` skips it.
- **A failed tool result is logged as `{"message": MSG, "failed": true}`**, so a resume rebuilds its entry as `failed`; MSG stays exactly what the model was sent. `ordo-native-log-read` returns `(RECORDS . HISTORY)`, where RECORDS are the message records with that flag, and `ordo-native--entries` takes `(S RECORDS)`, because a tool entry's locations resolve against the session's project.
- **No thought entry is rebuilt.** The log holds the messages as sent, and reasoning is never sent back to the model. A replayed edit shows its result text, not its diff.
- `ordo-native--summary-message` builds the user message that stands for a compaction's summary. `ordo-native-log-read` applies `compact` records with it, and Task 9 uses it too.
- **The repair of Review Focus 1 is made at every read, anywhere in the log, and never logged** (review fix, 2026-12-11). `ordo-native-log-read` gives each call without a result "interrupted: Emacs stopped before this tool finished", as a failed result, before the next message that is not a result and at the end. A call can lack its result mid-log when one log write failed during a session. The repair adds one message per call, as the live result did, so a `compact` count still matches the history it was made on.
- **The log is private:** its directory is made 0700 and the file written 0600, because it holds whole tool outputs.
- **Resume reuses start** (`ordo-native--open`) with a restore step, so the model offered is the stored `model` column and the model list is fetched as at a start. The transcript is rewritten only when the rebuilt entries hold all it does (`ordo-session-replay-whole-p`, moved from `ordo-acp.el`); otherwise the session stays stale and appends.
- **Without a log:** a session with a `backend-id` (it ran natively) resumes `idle` with a notice and no history, and its transcript is kept by appending. A transcript adopted with neither a row nor a log stays a read-only record: a notice, `done`, and the transcript opened in `view-mode` (`ordo-session-show-transcript`, moved from `ordo-acp.el`). A log whose every line is malformed counts as no log.
- **Ruling: an `always` answer does not survive a resume, and the mode returns to the starting mode** (controller ruling, 2026-12-11). `always` means "for the rest of the session", and a resume is a new run that the person may start long after; the safe default is to ask again. Start and resume both call `ordo-native-tools-begin`, which resets the permission state in `ordo-native-tools--store` to `(:mode STARTING-MODE)`. It is in the permission section and in `ordo-loop-forbidden-symbols`.
- **`ordo-session-delete` moves the log first** (review fix, 2026-12-11). When the log cannot move (a log already in `DIR/.native/`, `DIR/.native` a file, permissions), nothing has moved. When the transcript then cannot follow, the log is moved back. Either way the error is signalled before a row goes. A `quit` between the two moves still moves the log back. If the move back fails, a message says so, and the first error is still the one signalled. The read-time repair skips a call that has no id.
- Tests added beyond the list: `anr-a-compaction-replaces-the-older-history`, `anr-a-half-written-line-spoils-only-itself`, `anr-a-failed-log-write-is-one-notice`, `anr-an-adopted-transcript-without-a-log-is-read-only`, `anr-resume-forgets-always-and-takes-the-default-mode`, `ass-the-trash-moves-the-native-log-too` and `ass-a-log-already-in-dir-moves-nothing`.

---

#### Task 8: Instructions, and the window

Port (2026-12-10): `ordo-native-global-instructions` is a new `defcustom`, so it needs an Emacs restart the first time, and the README says so when the key lands. The stop when the instructions do not fit ends the turn through `ordo-session-turn-ended`, never by a status write.

**Files:**
- Modify: `ordo-native.el`, `ordo-config.el` (`ordo-config--keys` and `ordo-config--check`)
- Modify: `README.org` ("Configuration": `:global-instructions`)
- Create: `ordo-native-context.el` (the estimate only in this task)
- Test: `test/test-ordo-native.el`, `test/test-ordo-config.el`, `test/test-ordo-native-context.el` (create)

**Interfaces:**
- Produces: `defcustom ordo-native-global-instructions` (nil, or a file name), set by the config key `:global-instructions` (a string; checked as a non-empty string).
- Produces: `(ordo-native-system-prompt S)` returns the system message text. That is ordo's own prompt (`ordo-native--prompt`, a constant the builder words: who the agent is, the six tools, edit rules, the project path), then the global instructions file's text, then the project's `AGENTS.md`, else `CLAUDE.md`, from the project root. Each part is under a heading naming its source. A missing file is skipped without error.
- Produces: `(ordo-native-context-estimate X)` returns `(ceiling (length (json-serialize X)) 3)`.
- Produces: `(ordo-native--fixed-size S)` returns the estimate of the system message plus the tool definitions.

- [x] **Step 1: Write the failing tests.**
  - `acf-global-instructions-set-their-variable`.
  - `anl-the-system-prompt-has-ordo-global-then-project`: with a global file holding `GLOBAL` and the project's `AGENTS.md` holding `PROJECT`, the system message contains ordo's prompt, `GLOBAL` and `PROJECT` in that order.
  - `anl-agents-md-wins-over-claude-md`: with both present, only the `AGENTS.md` text appears.
  - `anl-missing-instruction-files-are-skipped`.
  - `anl-instructions-that-do-not-fit-stop-the-turn`: with the fake's `:props (:n_ctx 500)` and a 4000-character global file, a prompt makes no chat request. A `notice` with `:error` says the instructions and tools alone need N tokens of a 500-token window, and the status is `idle`.
  - `anl-the-window-comes-from-the-server`: `:props (:n_ctx 4096)` gives `:size 4096` in the usage summary after a turn. With no props, it is 8192.
  - `anx-the-estimate-grows-with-the-text`: the estimate of a 300-character message is at least 100.

- [x] **Step 2: Run** the three suites. Expected: FAIL.

- [x] **Step 3: Implement.** Build the system message at start and at resume, never from the log, so an edited `AGENTS.md` applies on the next resume. Check the fixed part before each request.

- [x] **Step 4: Run** the three suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 5: Commit** `feat(native): ordo's system prompt with the global and project instructions`.

What the build settled (2026-12-11):

- `ordo-native-global-instructions` is defined in `ordo-native.el`. `ordo-config-load` binds it before the file loads, and the `defcustom` keeps that value, as for every other key. `:global-instructions` must be a non-empty string; the file itself is read at each start and resume, and a missing one is skipped.
- `ordo-native--prompt` is a format string with the project's path. Each instruction file comes under `# Instructions from FILE`, with FILE abbreviated (`~/...`). A file that is missing, unreadable or a directory is left out. AGENTS.md wins over CLAUDE.md; an empty AGENTS.md still wins.
- The system message is built in `ordo-native--open`, so at start and resume, and it is still never logged.
- **Ruling: the fit check uses the window known when the request is made** (builder, 2026-12-11). The window comes from `:context`, else `/props`, which is asked at start without waiting. Until `/props` answers, the default of 8,192 applies, so a first prompt sent within moments of a start on a small llama.cpp window is checked against 8,192. The tests wait for the window. Waiting at start would make every start on a provider without `/props` wait for its 404.
- The check runs before every request of a turn, the ones after tool results included. A stop goes through `ordo-native--failed` with code `context`: the turn ends with stop reason `error`, the session is `idle`, and steering text is kept. Only the notice's text differs, which names the tokens needed and the window.
- **Review fixes (2026-12-11):**
  - **A project instruction file is read only when it resolves inside the project** (controller ruling). An untrusted repository could otherwise ship `AGENTS.md -> ~/.ssh/id_ed25519` and have the key sent to the provider with no model involved. The check is `ordo-native-tools-outside-p`, the tools' own rule. An error resolving the file counts as outside. A link inside the project is read. One that leads out is skipped with a notice naming it, and CLAUDE.md is then tried. The global instructions file is the person's own and stays trusted.
  - Instruction files are read as UTF-8, and a byte that is not UTF-8 becomes U+FFFD, because `json-serialize` refuses raw bytes.
  - Each file is read up to four times the window in bytes. The window is set before the system message is built, so a provider's `:context` applies. A cut file's heading says `(cut to its first N of M bytes)`.
  - The size step runs inside the request's error handling. An error there fails the turn as a failed request does.
  - A tool command that exits before its end-of-file is sent is no longer a failure. `process-send-eof` to a process that has already exited signals "not running", and that error became the call's result. This flaked `ant-grep-with-no-match-is-not-a-failure` (Task 5 code). The send is now `ignore-errors`, and the sentinel reports the exit.
- `anl-the-window-comes-from-the-server` passed before any change: Task 3 already took the window from `/props` into `:size`. `anl-missing-instruction-files-are-skipped` passed too, because the placeholder prompt read no file. Both stay as guards.

---

#### Task 9: Compaction

Port (2026-12-10): a failed summary ends the turn through `ordo-session-turn-ended` with `"error"`, as a provider error does, and the backend never writes the status. The `compact` record goes to the log of Task 7, so a log moved by `d` or `m` keeps it.

**Files:**
- Modify: `ordo-native-context.el`, `ordo-native.el`
- Test: `test/test-ordo-native-context.el`, `test/test-ordo-native.el`

**Interfaces:**
- Consumes: `ordo-native-context-estimate` (Task 8), `ordo-native-api-chat` (Task 2), `ordo-native--log` (Task 7).
- Produces: `(ordo-native-context-split HISTORY)` returns `(OLDER . NEWEST)`. HISTORY excludes the system message. NEWEST starts at the last assistant message, or at the last user message when no assistant message follows it, and runs to the end, so it holds the newest reply with its tool results and any steer messages.
- Produces: `(ordo-native-context-pieces MESSAGES LIMIT)` returns MESSAGES split in order into lists whose estimates are each at most LIMIT tokens. A single message over LIMIT is cut with `ordo-native-tools-cut` and gets a piece of its own.
- Produces: `(ordo-native--compact S THEN)` summarizes OLDER. It makes one request per piece, with no tools, thinking `off`, and the prompt `ordo-native--summary-prompt`. That prompt keeps the person's requests, the decisions, the files touched and the open work. With more than one piece, a final request combines the piece summaries. OLDER is then replaced by one user message, "Summary of the earlier conversation:\n\nTEXT". The function logs `(:compact (length OLDER) :summary TEXT)`, adds a `notice` "Compacted N earlier messages into a summary (A → B tokens)", and calls THEN. A failed summary request ends the turn as a provider error does.

The trigger runs before each request, in `ordo-native--send`. When the estimate of the system message, tools and history passes 80 % of the window, compact first. When compaction cannot bring it under the window (NEWEST alone is too large), the turn stops with an error notice that names the size.

- [x] **Step 1: Write the failing tests.**
  - `anx-split-keeps-the-newest-reply-with-its-results`: in `[u1 a1 u2 a2(tool_calls) t1 t2]`, NEWEST is `(a2 t1 t2)`.
  - `anx-split-at-turn-start-keeps-the-user-message`: in `[u1 a1 u2]`, NEWEST is `(u2)`.
  - `anx-split-keeps-a-steer-with-its-reply`: in `[u1 a1(tool_calls) t1 s1]`, NEWEST is `(a1 t1 s1)`.
  - `anx-pieces-each-fit`: 10 messages of about 100 tokens each with LIMIT 250 give pieces whose estimates are each at most 250. Concatenated, they are the input.
  - `anx-an-oversized-message-is-cut-into-its-own-piece`.
  - `anl-a-long-history-is-compacted-before-the-request`: `:props (:n_ctx 2000)` and a history built with turns that read a large file. The fake scripts the summary reply. The request after it has the system message, then the summary user message, then NEWEST. A `notice` mentions `Compacted`, and the log has a `compact` line.
  - `anl-history-bigger-than-the-window-is-summarized-in-pieces`: with 3 pieces, the fake sees 3 summary requests and 1 combining request, each smaller than the window.
  - `anl-the-instructions-are-never-in-a-summary`: no summary request's messages contain the global instructions text.
  - `anr-resume-after-compaction-sends-the-summary`: after compaction and resume, the next request's history starts with the summary, and the replayed entries still show the whole conversation.
  - `anl-a-failed-summary-ends-the-turn-idle`.

- [x] **Step 2: Run** both suites. Expected: FAIL.

- [x] **Step 3: Implement.** The summary requests are asynchronous. While they run, `:request` holds the current one, so cancel kills it and steer waits for the next request.

- [x] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0.

- [x] **Step 5: Commit** `feat(native): compact the history when it nears the window`.

What the build settled (2026-12-11):

- **The split, as the tests define it.** NEWEST starts at the last assistant message when that message asked for tools, so its results and any steering after them stay with it. When the last reply asked for no tool, NEWEST is the user messages after that reply, which start the new turn. A history with no assistant message is all NEWEST, and then nothing is compacted. The interface text's "last user message when no assistant message follows it" would split `[u1 a1(tool_calls) t1 s1]` at `s1`, which its own test refuses.
- **A piece is sent as plain text, not as API messages** (`ordo-native--render`: "Person:", "Agent:" with its calls, "Result of ID:"). A piece may hold a tool result whose call is in another piece, which the API would refuse as a history. The summary request is `[system: ordo-native--summary-prompt, user: TEXT]`, with no tools and thinking `off`, so the instructions are never in it. The combining request is the same, holding the piece summaries oldest first.
- **An oversized message** has its string content cut by `ordo-native-tools-cut` to two characters a token of LIMIT, which leaves room for JSON escapes and the message's keys. A message whose bulk is not its content (a tool call's arguments) is not cut. This is a `ponytail:` comment in `ordo-native-context-pieces`.
- **Compaction runs only when the older part is worth it** (review fix). Older history that is only an earlier summary, or that is estimated under 1,000 tokens (`ordo-native--compact-minimum`), is not summarized, so the over-the-window stop applies instead. Without this rule, a newest reply that alone passed 80 % would re-summarize the last summary at every request.
- **Compaction runs at most once per request.**
  - After it, a request between 80 % and 100 % of the window is sent.
  - One still over the window stops the turn through `ordo-native--failed`, code `context`, with a notice that names the tokens and the window.
  - With nothing older to compact, an oversized request stops in the same way; one between 80 % and 100 % is sent.
- **The `compact` count matches the read-time repair.** N is the length of OLDER in the live history. Every message of the live history was logged, and the read inserts one "interrupted" result per call that lacks one, where the live history had the real result. The read also closes open calls before it applies a `compact` record, so the history a record applies to has the length N counted.
- **A failed, cancelled, empty or truncated summary changes nothing** (review fix): no `compact` record, and the history stays whole. A summary request has its own error path (`ordo-native--summary-failed`), which keeps none of the text streamed before a failure. A summary that is blank, or whose `finish_reason` is `length`, ends the turn in the same way, with a notice. The summary request holds `:request`, so cancel kills it; steering during it waits for the request that follows.
- **A summary adds only its cost to the usage** (review fix). Its tokens are not the conversation's, so `:used` and `:size` keep the last reply's.
- **The system message is rebuilt when the server reports its window** (review fix). `/props` answers after the start, and the instruction cap is four times the window. The rebuild is quiet, so a notice about an instruction file that leads out of the project is not repeated. The system message is now built after the restore of a resume. Before, the restore cleared the entries, which lost that notice.
- The tests set the window in the backend state (`anc-fit-window`), instead of `:props (:n_ctx 2000)`. A fixed window would make them depend on the size of ordo's prompt and tool definitions.
- Tests added beyond the list: `anx-split-with-no-reply-keeps-everything`, `anl-a-newest-reply-too-big-for-the-window-stops-the-turn` and `anl-cancel-during-a-summary-stops-it`. `anl-a-failed-summary-ends-the-turn-idle` passed before the code, because the scripted 500 fails the request either way. It now also checks that the failed request was a summary request.

---

#### Task 10: Native crew members

Port (2026-12-10): the `crew` slot is a new struct slot, so it needs an Emacs restart the first time, and the README and the handoff say so. Crew sleep and the context restart (2026-12-09) read `(ordo-session-usage-summary s) :used`, which the native backend fills with the last reply's prompt plus completion tokens. Compaction keeps `:used` under the window, so a member's context-restart threshold above its window never fires on a native member; that is expected, and the README says so. A wake restarts a member with the spec's `:backend` and `:model`, and `ordo-crew--start-member` sets `ordo-session-model` before start (`ordo-crew.el:1096`), which native start honours. Line numbers cite main at `14fb5d0`.

**Files:**
- Modify: `ordo-session.el:85-107` (add the slot `crew` to `ordo-session`, documented in the struct comment)
- Modify: `ordo-crew.el:1045` (`ordo-crew--start-member` sets `(ordo-session-crew session)` to `(cons member root)`)
- Modify: `ordo-native.el`
- Modify: `README.org` ("Crew": native members, the restart, thresholds)
- Test: `test/test-ordo-crew.el`, `test/test-ordo-native-crew.el` (create)

**Interfaces:**
- Consumes: `ordo-crew--mcp-call (actor root params)` (`ordo-crew-rpc.el:407`), where PARAMS is the alist `((name . "crew_x") (arguments . ALIST))`; `ordo-crew--mcp-tools` (`ordo-crew-rpc.el:331`, a `defconst`), plists `(:name :description :inputSchema)`; `ordo-crew-rpc-heard-function`, which `ordo-crew--mcp-call` fires itself.
- Produces: `ordo-session-crew`, `(MEMBER . ROOT)` or nil.
- Produces: for a session with `crew` set and `(featurep 'ordo-crew-rpc)`, the request's `:tools` also hold each crew tool as `(:type "function" :function (:name NAME :description D :parameters SCHEMA))`. A `crew_*` call parses its arguments with `json-parse-string :object-type 'alist`, calls `ordo-crew--mcp-call` with the slot's MEMBER and ROOT, and turns `:isError` into a `failed` entry. The result text is the result's first content item's `:text`.

- [ ] **Step 1: Write the failing tests.**
  - `crew-start-sets-the-crew-slot`, in `test/test-ordo-crew.el` with its `crew-main-test--with` macro: after `ordo-crew--start-member`, `(ordo-session-crew session)` is `(MEMBER . ROOT)`.
  - `anc-a-native-member-calls-crew-tools-in-process`: the test requires `ordo-crew-rpc`, binds `ordo-crew-directory` to a temp dir and `ordo-crew-rpc-heard-function` to a recorder, and sets the session's `crew` slot. The fake scripts a call `crew_list {}` and then `(:text "done")`. The recorder got `(MEMBER ROOT nil)`. The tool entry is `completed`, request 2's tool message parses as JSON, and the first request's `:tools` names include `crew_list`.
  - `anc-a-crew-error-is-a-failed-entry`: `crew_show {"id":"nope"}` gives a `failed` entry, and the tool message carries the crew's error text.
  - `anc-no-crew-slot-means-no-crew-tools`: the request's `:tools` names are exactly the six.
  - `anc-crew-tools-never-ask`: in `ask` mode no permission entry appears.
  - `anc-usage-feeds-the-crew-cost`: after a turn with usage `:cost 0.004`, `(plist-get (ordo-session-usage-summary s) :cost)` is `0.004`, which `ordo-crew--item-closed` reads.

- [ ] **Step 2: Run** both suites. Expected: FAIL.

- [ ] **Step 3: Implement.** Use `declare-function` for `ordo-crew--mcp-call` and `(defvar ordo-crew--mcp-tools)` in `ordo-native.el`. Do not `require` the crew.

- [ ] **Step 4: Run** both suites, then `bash test/run.sh`. Expected: PASS, then exit 0. The byte-compile gate must show that `ordo-native.el` compiles without the crew loaded.

- [ ] **Step 5: Commit** `feat(crew): native members call the crew tools in process`.

Port (2026-12-11), settled when Task 10 was built. These win over the Task 10
text above and over the plan's ruling on the `crew` slot.

- **No `crew` slot.** The identity is the crew's own record of the session,
  `ordo-crew--members`, read through the new `ordo-crew-session-identity`,
  which returns `(MEMBER . ROOT)`. They are the values `ordo-crew--mcp-server`
  puts in `CREW_AGENT` and `CREW_PROJECT`. A slot would copy them, and it would
  need an Emacs restart; the change adds only functions and reloads in place.
  `crew-start-sets-the-crew-slot` is therefore not written.
- **Dispatch.** `ordo-native-tools--call` sends a `crew_*` name only on the
  allow-list `ordo-native-tools-crew-tools` to `ordo-native-tools--crew`. That
  function calls `ordo-crew--mcp-call` with the identity. The arguments are
  converted from the plist that dispatch parses into the alist the MCP server
  passes, so the crew's own checks run unchanged: `ordo-crew--mcp-args` drops
  keys outside the tool's schema, such as `actor`. A session that is not a
  member still gets the "not a crew member" error result.
- **Tools offered.** `ordo-native-tools-definitions` takes the session. For a
  member it appends the allow-listed tools, built from `ordo-crew--mcp-tools`
  with their descriptions and schemas. The fixed-size estimate counts them.
- **Heard at start.** An ACP member is "heard" when its MCP program lists its
  tools. A native member's tools are in Emacs, so `ordo-native--open` calls
  `ordo-native-tools-crew-heard` at each start. Without it, a member with
  nothing to do would never sleep and would show "its crew tools never
  answered".
- **Crew tools never ask**, as the plan's ruling says. They act on the queue,
  never on the file system.
- **Forbidden symbols.** The four new functions of the dispatch section
  (`ordo-native-tools-crew-identity`, `ordo-native-tools--crew-definitions`,
  `ordo-native-tools-crew-heard` and `ordo-native-tools--crew`) are in
  `ordo-loop-forbidden-symbols`. `ordo-crew-session-identity` lives in
  `ordo-crew.el`, which a proposal may change, as it may change
  `ordo-crew--mcp-call`.
- **Brief and protocol.** No change: `ordo-crew--introduce` sends the intro as
  the first prompt at the member's first `idle`, whatever the backend.
- **Sleep, wake, refresh and context.** No change: they start the member again
  through `ordo-crew--start-spec`, which keeps `:backend` and `:model`.
  `:max-awake` counts member sessions, of any backend. The gate acts on
  `crew_done` and `crew_handoff`, which reach the same queue functions.
- **Tests.** `test/test-ordo-native-crew.el` starts a member on the fake server
  through `ordo-crew--start-member`:
  - `anc-a-native-member-works-its-item-as-itself`: claim, note and done as
    `dev@my-app`. A note with `"actor": "human"` on another member's item is
    refused, and so is `crew_show` of a missing id. The intro is the first
    prompt, and no permission is asked in `ask` mode.
  - `anc-a-member-is-heard-before-its-first-tool-call`
  - `anc-a-fresh-native-member-sleeps-and-wakes-on-its-provider`
  - `anc-a-fresh-native-member-is-refreshed-with-what-it-still-owns`
  - `anc-used-tokens-past-fresh-at-context-ask-for-a-checkpoint`
- **Review fixes (2026-12-11).**
  - A member whose backend is a provider gets no crew MCP server entry, so
    part 2's MCP client will not offer the crew tools twice
    (`crew-a-native-member-gets-no-crew-mcp-server`).
  - `ordo-crew-start` and `ordo-crew-start-profile` ask for the Emacs server
    socket only when some member's backend is not a provider
    (`ordo-crew--provider-p`; `crew-an-all-native-crew-needs-no-emacs-server`).
  - Compaction keeps the system message that is current when the summary
    ends, so a window answer during the summary is not lost (Task 9;
    `anl-a-window-answer-during-a-summary-keeps-its-system-message`, with the
    fake server's new `:props-delay`).
  The plan's `anc-usage-feeds-the-crew-cost` was already covered by Task 3's
  `anl-usage-fills-used-size-and-cost`. Its "no crew slot" case is
  `anl-the-request-holds-system-user-and-thinking`, which expects exactly the
  six tools.

---

#### Task 11: Native scenarios in the chat goldens

Port (2026-12-10): the scenario runner today is `ordo-chat-parity-ordo` (`test/ordo-chat-parity.el:225`), with `ordo-chat-parity-scenarios` at line 40.

**Files:**
- Modify: `test/ordo-chat-parity.el`
- Create: `test/fixtures/chat/native-message.eld`, `native-tools.eld`, `native-edit-diff.eld`, `native-permission.eld`, and their goldens in `test/golden/chat/`
- Modify: `test/test-ordo-chat-parity.el`

**Interfaces:**
- Consumes: `fake-openai-start` (Task 2), `make-ordo-native-backend` (Task 3).
- Produces: a scenario key `:native t`. Such a scenario is a `fake-openai-server` scenario plus `:prompt` and the parity keys. `ordo-chat-parity-ordo` plays it against a fake server with a provider named `"fake"`, so the prompt reads `Fake>` as in the ACP goldens. For `native-permission` it answers with `ordo-chat-allow`, as for `permission`.
- Produces: `(ordo-chat-parity-turn VALUE)` returns the part of a normalized value's `:text` from the end-of-prompt marker to the last prompt, with its faces shifted to start at 0.

- [ ] **Step 1: Write the scenarios and the failing tests.**
  - The fixtures:
    - `native-message` streams the three text chunks of `message.eld` as one reply.
    - `native-tools` reads a file and then answers.
    - `native-edit-diff` edits `src/main.el` from `;;; main.el\n(provide 'main)\n` to `(provide 'core)` in `auto` mode, then says `Edited.`
    - `native-permission` asks for `shell` in `ask` mode.
  - Add the four names to `ordo-chat-parity-scenarios`, which gives `atcp-ordo-matches-golden/native-*`.
  - `atcp-native-draws-a-reply-as-acp-does`: `(ordo-chat-parity-turn (ordo-chat-parity-ordo "native-message"))` and the same for the `message` golden have `equal` text and faces.
  - `atcp-native-draws-an-edit-diff-as-acp-does`: the diff block's lines and faces in `native-edit-diff` equal those in the `edit-diff` golden. Compare from the first `diff` face to the end of the block.

- [ ] **Step 2: Run** `test/test-ordo-chat-parity.el`. Expected: FAIL, no goldens for `native-*`.

- [ ] **Step 3: Write the goldens** with `ordo-chat-parity-write-goldens`. Then check with `git diff --stat test/golden/chat/` that no existing golden changed. Read each new golden: the text must show the reply, the tool block and the permission as the ACP goldens do.

- [ ] **Step 4: Run** the suite, then `bash test/run.sh`. Expected: PASS, then exit 0. If a cross-check fails, `ordo-native.el`'s entry shapes are what to fix, never `ordo-chat.el`.

- [ ] **Step 5: Commit** `test(chat): native scenarios in the chat goldens`.

Port (2026-12-11), settled when Task 11 was built. These win over the Task 11
text above.

- **Scenario keys.** A `:native t` scenario is a `fake-openai-server`
  scenario plus `:prompt`, `:default-mode` and `:files`, an alist of
  `(PATH . TEXT)` written into the capture's project before the session
  starts. The session is on provider `fake` with model `m1`, so the header
  reads `Fake ➤ m1`.
- **Six scenarios, not four.** The four in the plan, plus `native-thought`
  (the reasoning chunks of `thought`) and `native-error` (a stream that
  drops after "Starting..."; the partial reply stays and an error card
  follows). `native-permission` also gets the golden
  `native-permission-pending`, the buffer before the answer, as
  `permission` has `permission-pending`. Its card offers Allow, Deny and
  Always allow, with no View: there is no diff for `shell`.
- **The reply cross-check plays `message` as one message.** `message.eld`
  sends its chunks as two ACP messages (`msg-1`, `msg-2`), and a new
  message starts a new block, one line lower. A native reply is one
  message, so `atcp-native-draws-a-reply-as-acp-does` compares against
  `message.eld` played with every `messageId` set to `msg-1`.
- **The diff cross-check starts at the hunk header.** The file box above
  the hunks names `/project/src/main.el` in `edit-diff.eld`, a path outside
  the capture's project, so ACP draws it absolute, while the native edit's
  path is inside the project and drawn relative. The comparison runs from
  the first `diff-hunk-header` run to the last diff face.
- **`atcp-native-draws-a-thought-as-acp-does`** compares `native-thought`
  with the `thought` golden.
- No `ordo-native.el` entry shape needed a change, and no existing golden
  changed.

---

#### Task 12: The live test, the README, and Scott's configuration

Port (2026-12-10): Scott's configuration is `~/.config/ordo/config.eld` on rafik. The live test runs only on rafik, where Gonk runs, and only when Scott asks for it. pi and pi-bolt stay in place until this task is live. After it, Scott's crew profiles and `personal.el` roles move from `:backend "pi" :model "openrouter/VENDOR/NAME"` to `:backend "openrouter" :model "VENDOR/NAME"`, one profile at a time; that move is outside this plan.

**Files:**
- Modify: `test/test-ordo-agents-live.el`
- Modify: `README.org`, the "Configuration" subsection of "Sessions" (`README.org:257`)
- Modify: `docs/2026-11-29-next-steps.md` (status: native loop part 1 done)
- Outside the repository, not committed: `~/.config/ordo/config.eld`

**Interfaces:** none new.

- [ ] **Step 1: Write the opt-in test** `alive-gonk-reads-and-edits`. It skips unless `ORDO_LIVE_AGENTS=1` is set and `GET http://127.0.0.1:8080/v1/models` answers within 2 seconds. In a temp project holding `notes.txt` with `colour: red`, it starts a session on provider `("gonk" :url "http://127.0.0.1:8080/v1")` in `auto` mode, with the first model from the server. It sends "Read notes.txt, then change red to blue in it with the edit tool. Reply done." It waits up to 300 seconds for `idle`, then expects `notes.txt` to contain `blue`, a `completed` tool entry of kind `edit`, and no `notice` with `:error`.

- [ ] **Step 2: Run** `ORDO_LIVE_AGENTS=1 ORDO_CONFIG=/nonexistent emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize))" -l test/test-ordo-agents-live.el --eval '(ert-run-tests-batch-and-exit "alive-gonk")'` on rafik. Expected: PASS. Record the output, the request that llama.cpp accepted with both thinking fields, and the time taken in the task report. If llama.cpp refuses a field, stop and report: the Rulings' choice of sending both dialects is then wrong.

- [ ] **Step 3: Write the README.** Document the keys `:providers` and `:global-instructions` with this example and its explanation: the key source, `:models`, `:context`, the window fallback, and that a model is picked with `C-u M-x ordo-session-new`.
  ```elisp
  :providers (("gonk" :url "http://127.0.0.1:8080/v1")
              ("openrouter" :url "https://openrouter.ai/api/v1"
               :key (:file "~/.pi/agent/auth.json" :path ("openrouter" "key"))
               :models ("deepseek/deepseek-v4.1-flash" "openai/gpt-5.4-mini")))
  ```
  Also document the modes Ask, Edit and Auto with the permission table, the rule for paths outside the project, the thinking levels, and where the message log lives. Update the next-steps status table.

- [ ] **Step 4: Scott's configuration.** Add the `:providers` above to `~/.config/ordo/config.eld`, with `:global-instructions "~/dotfiles/home/scott/agent-rules.md"`. Check that the file still reads: `emacs -Q -batch -L . --eval "(progn (require 'package) (package-initialize) (require 'ordo-config) (print (ordo-config-read ordo-config-file)))"` prints the providers. Do not commit this file. Say in the report that it was changed.

- [ ] **Step 5: Run** `bash test/run.sh`. Expected: exit 0.

- [ ] **Step 6: Commit** `docs(native): providers, modes and the native loop in the README`.

Settled (2026-12-11):

- The live tests are `alive-gonk-reads-and-edits` (the plan's, in Auto mode) and
  `alive-gonk-a-session-from-start-to-compaction`, in
  `test/test-ordo-agents-live.el`. Both skip unless `ORDO_LIVE_AGENTS=1` is set
  and `GET http://127.0.0.1:8080/v1/models` answers within 2 seconds. Each
  prints a `GONK REPORT` with each step's time, the usage ordo recorded and the
  reply in brief.
- The second test drives one session through six steps in a scratch project
  (`AGENTS.md`, `notes.txt`, a padded `src/util.el`): a plain reply; a grep then
  a read; an edit in Ask mode, allowed through `ordo-session-answer`; a cancel
  while the reply streams; an end, a reload from the store and a resume from the
  log; and a resume with `:context` set so that the next request passes 80 % of
  the window, which compacts first.
- Run on rafik on 2026-12-11 from a clone of the branch, with ORDO_CONFIG, the
  database, session, crew and shell directories in scratch directories. The
  model server was `model-server@qwen4` (Qwen4-35B-A3B UD-IQ4_XS, CPU only); it
  was healthy 20 s after its start and was stopped after the run. Both tests
  passed in 160 s:

  | Step | Time | Usage recorded (used of window) | Reply, in brief |
  |---|---|---|---|
  | Plan's test: read, then edit in Auto | 13.4 s | 1,143 of 32,768 | "done"; `notes.txt` says blue |
  | 1 Plain reply | 13.6 s | 1,020 of 32,768 | "pong" |
  | 2 grep then read | 30.2 s | 2,911 of 32,768 | "`src/util.el` — `frobnicate` returns `x * 7`" |
  | 3 Edit in Ask, allowed | 6.5 s | 3,058 of 32,768 | "done"; one ask, kind `edit` |
  | 4 Cancel 1.3 s into the turn | 2.3 s | unchanged | stop reason `cancelled`, idle, no request or curl left |
  | 5 End, reload, resume, next turn | 22.1 s | 3,371 of 32,768 | "blue"; 17 messages sent, the first prompt among them |
  | 6 Resume at a 4,629-token window, compaction, reply | 71.6 s | 1,249 of 4,629 | "Compacted 17 earlier messages into a summary (3935 → 1416 tokens)."; the reply names `src/util.el` and blue |

- The window came from `/props` (`default_generation_settings.n_ctx` 32,768;
  the server has 4 slots). The model id from `/v1/models` is a file path, shown
  as `Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002`.
- llama.cpp accepted every request with both thinking fields
  (`chat_template_kwargs: {enable_thinking: true}` and
  `reasoning: {effort: "medium"}`), so the Rulings' choice stands for it.
  OpenRouter was not tried: Scott declined a remote endpoint for this run, so
  that half of the ruling's check is still open.
- Step 4 (Scott's `~/.config/ordo/config.eld` on rafik) was not done: the run
  was told not to touch that file. The README's Gonk example is the entry to
  add.
- No defect was found.
- The clone's suite on rafik ended `exit 1`, with 2 failures in
  `test/test-ordo-shim.el` (`ash-shim-accepts-an-absolute---path-prefix` and
  `ash-shim-reports-a-dead-socket-as-exit-2`: a dead socket gives exit 1, not
  2). The branch does not change the shim or its tests, and rafik's `emacs` is
  a Neomacs build whose `emacsclient` reports a dead socket differently; the
  same tests pass on whistle.

---

### What this plan does not do

- **Parts 2 to 6 of the spec:** the MCP client and unidex, web access, todo and ask-user-question, subagents, lens and intercom. The native backend ignores `ordo-session-mcp-servers` until part 2.
- **Claude through the native loop.** Claude stays on `ordo-acp.el`.
- **Choosing or serving Gonk's model**, and removing pi-bolt or `~/.pi/agent`.
- **Changing `ordo-session-default-backend`** from `"pi"`.
