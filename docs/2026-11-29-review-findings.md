# ordo review findings (2026-11-29)

This is the record of a project and code review of ordo, made while deciding how
ordo should unify the agentic workflows on rafik and whistle. The plan that
follows from it is in [`2026-11-29-next-steps.md`](2026-11-29-next-steps.md).

The review was read-only. No file was changed and the full suite was not run.

## How to read the provenance tags

Three readers produced these findings, and they did not all check to the same
depth.

- **[own]** I read the code myself: `ordo-agent.el` in full, the gate, driver,
  run and install paths of `ordo-loop.el`, and the loop spec.
- **[core]** A fresh reviewer read the retrieval core. Its report marks each
  finding verified or suspected, and I repeat that mark. I did not re-trace
  these.
- **[map]** A fresh reviewer mapped the sibling systems from their code, docs
  and the dotfiles checkout. Items it inferred are marked "(inferred)".

## Summary

ordo is a carefully built retrieval library. The dependency graph is acyclic,
writes are atomic per source, the shim has no injection hole, and the eval
discipline is stronger than most projects of this size have.

ordo is not yet a hub. Three facts decide that.

1. Every external call is an `emacsclient -e` eval with no timeout, on the main
   thread of the Emacs that also runs agent-shell sessions and the crew.
2. The JSON and MCP surface has no version and reports errors with the wrong
   codes, so a non-Emacs caller has no contract to depend on.
3. CI skips the suites that cover the index, the search and the tool surface.

`ordo-agent.el` and `ordo-loop.el` are a self-tuning loop for ordo's own retrieval
settings. They are not an agent runtime, and the loop spec says so. The spec's
section "Bringing over the rest of the machine" already states the right
unification rule: text becomes a collection, beliefs stay in unidex, and policy
is indexed and never applied.

## The systems to unify [map]

| System | Job | State store | Model path | Interfaces |
|---|---|---|---|---|
| pi | Coding harness | `~/.pi/agent` (sessions, `run-history.jsonl`, missions, intercom) | OpenRouter, default `deepseek/deepseek-v4.1-flash`; local `gonk` and `datacore-ollama` providers | CLI, pi-acp, extensions, prompts, agents, `mcp.json` |
| Pi-Bolt | Ahead-of-time build of pi, rafik only | None of its own (inferred); shares `~/.pi/agent` | Same as pi | `PI_ACP_PI_COMMAND=pi-bolt`, set in `personal.el:802-803` |
| Claude Code | Coding harness | `~/.claude` (projects, auto-memory) | Anthropic cloud | CLI, `claude-agent-acp`, plugins, hooks, skills |
| agent-shell with the emanix glue | ACP sessions as Emacs buffers | `~/.agent-shell/` transcripts | Delegates to pi or Claude | `C-c p`, ACP; `emanix-agent-shell.el` (469 lines) |
| agent-shell-crew | Work queue for several agent sessions: one owner per item, recorded hand-offs, decisions parked on the human | One Org file per project in `~/docs/org/work/agents/` | Per role: Sonnet or pi, set in `crew-profiles.el` | 11 `crew_*` MCP tools, about 10 `M-x` commands, role briefs |
| unidex | Correctable belief store: typed claims with evidence, tombstones, bi-temporal validity, hybrid recall | `~/.unidex/<host>.sqlite`, merged with `unidex merge` | None in the engine; Ollama for `distill.py` | `unidex` CLI, `unidex-mcp` (about 20 tools), pi extension and skill |
| gonk and Ollama | Local model serving | GGUF files | See the endpoint table | systemd units, `scott/gonk-*` |
| dotfiles | Deploys everything above | git, agenix | n/a | nix modules, `dot-doctor` |

Two names in the original request are not separate systems. Rafik and whistle
are hosts: rafik is the ThinkPad and whistle is an 11 GB WSL machine. Pi-Bolt is
a build of pi.

### What runs on which host [map]

| | rafik | whistle |
|---|---|---|
| Harness | pi and Pi-Bolt | Claude Code through a `claude-agent-acp` wrapper in `agents.slice` |
| Crew | minne, all pi | pearl, Sonnet, about 14 sessions; it has run the machine out of memory |
| Local models | gonk and a full Ollama | Ollama for embeddings only (`nomic-embed-text`, CPU) |
| unidex distill | `qwen3.5:9b` | Auto-distill off; merges to rafik |

### Local model endpoints on rafik [map]

| Endpoint | Server | Model | Consumers |
|---|---|---|---|
| `:11434` | Ollama system service (Vulkan), `modules/ollama.nix` | `nomic-embed-text`, `qwen2.5-coder:3b`, `qwen2.5:7b` declared | ordo embeddings today (768 dimensions), unidex distill |
| `:8080` | gonk `ik_llama.cpp` `llama-server` | Qwen3-30B-A3B IQ4_XS, context 8192 | `ordo-agent.el:46`, pi's `gonk` provider |
| `:8081` | gonk `llama.cpp --embedding` | Qwen3-Embedding-0.6B (1024 dimensions) | ordo, after the swap held in `emanix-ordo.el:59-70` |
| `:11435` | `ollama-shim.service`, which speaks Ollama's `/api/chat` over `:8080` | Same as `:8080` | Built for unidex distill; nothing in dotfiles points unidex at it |

unidex's `qwen3.5` models are absent from the declared Ollama list, and whether
they are pulled was not confirmed.

### What is duplicated between pi and Claude Code [map]

The rules file is already shared: `~/dotfiles/home/scott/agent-rules.md`
(292 lines) becomes `~/.pi/agent/AGENTS.md` and `~/.claude/CLAUDE.md`. The
`agent-commands/` directory is both pi's `prompts/` and Claude's `commands/`.
These remain duplicated.

| Thing | pi | Claude Code |
|---|---|---|
| `spec-trace` agent | `pi/agent/agents/spec-trace.md` (45 lines) | `claude/agents/spec-trace.md` (40 lines) |
| Review agents | Four `review-*` agents | Plugins (code-review, superpowers) |
| Skills | `unidex` | ecomms, weekly-report |
| MCP registration | Hand-edited `~/.pi/agent/mcp.json` | Hand-edited `~/.claude.json` |
| Ambient recall | `unidex-memory.ts` on session start and per prompt | None |

Neither MCP file is managed by nix. The hand-off line format
(`ITEM <id> | DONE | branch | sha | tests | next`) is defined in the crew's
`briefs/protocol.md` and again in `agent-rules.md`.

### Existing links to ordo [map]

- Both harnesses register `~/.local/bin/ordo mcp`.
- Dotfiles package ordo, set `ARC_VEC0_PATH`, and run `checks/ordo-elisp.nix`.
- unidex's `docs/DESIGN.md:619-622,661` names ordo as a planned host and records
  the adapter as not started.
- agent-shell-crew has no reference to ordo or unidex in its code.

## Structural findings

### 1. The Emacs daemon is a single point of contention

- `bin/ordo:46` calls `emacsclient -e` with no timeout. A daemon that is
  reindexing synchronously, waiting at a minibuffer prompt, or in the debugger
  hangs every CLI call and the MCP handshake. [core, verified]
- `ordo.el:364` calls the blocking `llm-embedding` inside the daemon for the
  default `fused` arm. Each agent search freezes the Emacs UI for one embedding
  round trip, and agents queue one behind another. [core, verified]
- `ordo-agent-step` blocks on `url-retrieve-synchronously` for up to
  `ordo-agent-timeout`, which is 900 seconds (`ordo-agent.el:121`). It then runs
  the test suite and two batch evals with `call-process`. A cold arm cache costs
  155 to 158 seconds per build by the loop's own measurement. [own]
- The crew's MCP server also reaches Emacs through `emacsclient`
  (`bin/agent-shell-crew-mcp:92`), so crew traffic and ordo traffic share the
  thread. [own]
- The loop spec already records the worst case: a quadratic SQL statement held
  the daemon at 100% of a core for hours, and `emacsclient`'s timeout abandoned
  the client while the work continued.

Search, preview, stats and lifecycle are SQL plus a small rollup. The UI, the
Org and Info parsers and the save-hook watcher are the parts that need Emacs.
[core]

### 2. The external contract is implicit

- `ordo-tool.el:816`: payloads carry no schema version, and `serverInfo` is a
  hard-coded `0.1.0`. Scope and collection names come from defcustoms in the
  operator's init. [core, verified]
- `ordo-tool.el:741`: a tool failure returns JSON-RPC `-32602` where MCP expects
  a result with `isError: true`. Line 826 reports any internal error as `-32700`
  (parse error) with a null id. [core, verified]
- `ordo-db.el:332`: no `busy_timeout` pragma. A second process receives
  `database is locked` at once, and `test/run.sh:27-35` records that this has
  already happened. [core, verified absent]
- `ordo-tool.el:325`: the docstring says the `fused` arm never embeds. It embeds
  at `ordo.el:362-364`, and it is the MCP default. [core, verified]
- `bin/ordo:134`: no `--` terminator, so a query that starts with `-` cannot be
  searched. [core, verified]

### 3. CI does not exercise the core

- `.github/workflows/melpa.yml:52`: the job has no sqlite-vec. 29 of 51 suites
  depend on the vec0 helpers and exit 0 with SKIP, so the index, search and tool
  suites do not run. [core, verified from the workflow and the helper; CI was
  not run]
- The shim is tested only against a fake `emacsclient`. The loop spec records
  the result: the `mcp` branch built an unbalanced form and had never worked.
- Nothing runs on Emacs 29, the declared floor.

The suite is otherwise strong: 605 ERT tests in 51 files and 9,125 lines, one
command (`test/run.sh`), a byte-compile gate that treats warnings as failures,
and a check that no suite opens the operator's database. [core]

### 4. `ordo-agent` is named above what it does

`ordo-agent.el` asks a local model for one change to ordo's retrieval settings or
code, and hands it to the gate. The reusable part is the gate in `ordo-loop.el`:
candidate, static gate, test gate, score gate, verdict, journal row. That
sequence is the mechanised form of the review loop written as prose in
`agent-rules.md`. It is tied to ordo's eval set today, and it has one caller.
[own]

## Bugs in `ordo-agent.el` and `ordo-loop.el` [own]

1. **A patch that fails the suite is offered for applying.**
   `ordo-agent.el:292` computes `passed` from `:static-gate` alone, and
   `ordo-agent.el:384` sets `ordo-agent--last-code` on the same condition. A patch
   that compiles and then fails `test/run.sh` has `:static-gate "pass"`, so it
   gets the "[apply into the repo]" button. The test
   `aag-a-gate-failed-code-row-gets-no-apply-button` covers only a static
   failure.
2. **The model writes code proposals blind.** `ordo-agent.el:150` puts only the
   path of each retrieved source in the prompt. The system prompt requires a
   unified diff "with real context lines" against a file whose content the model
   never received.
3. **A multi-line fenced reply is refused.** In `ordo-agent.el:211` the group
   `\\(.*?\\)` cannot cross a newline, because `.` excludes it in Emacs regular
   expressions. A reply of the form "```json", several lines of JSON, "```"
   fails to match, keeps its fence, and is rejected by the `{` prefix test. I
   confirmed this in batch Emacs. The existing fenced test passes because its
   JSON is one line.
4. **The settings allow-list is advisory.** `ordo-agent-settings` is shown to the
   model and never checked. `ordo-agent.el:244` interns whatever `target` holds,
   and a proposal with no `target` signals a type error there.
   `ordo-loop.el:718` and `:767` then build `(setq SYMBOL VALUE)` with the value
   unquoted. A string or a number evaluates to itself, and a JSON object arrives
   as an alist that signals `invalid-function` in the gate process. I found no
   way to run chosen code through it, and it is still an eval of model output.
5. **Model-written code runs unsandboxed against the live database.** The static
   gate byte-compiles the patched file, which runs its macros and
   `eval-when-compile` forms. The test gate runs the patched suite. The score
   gate loads the patched package in a batch Emacs whose driver sets
   `ordo-db-directory` to the operator's real one (`ordo-loop.el:492`). All three
   run as the user with the whole home directory writable. The forbidden-symbol
   guard is a regular expression over the diff text, and a patch that builds a
   name with `(intern (concat ...))` passes it.
6. **The advertised undo discards unrelated work.** `ordo-agent-apply-last`
   tells the operator to undo with `git checkout -- FILE`. That restores the
   committed file, which also removes any uncommitted edits made before the
   patch. The working tree had 88 changed lines in `ordo-loop.el` during this
   review, so a dirty tree is the normal state.
7. **A dead variable and a loose pattern.** At `ordo-agent.el:354`, `kind` feeds
   one status message and never reaches the prompt. In its pattern `\\<` binds
   to `setting` alone and `\\>` to `pool` alone, so "carpool" matches.

Two smaller observations.

- `ordo-agent-ask` documents that it signals on a non-200 answer. It never reads
  the status line. A 500 with a JSON body surfaces as "no choices", and one with
  a non-JSON body as a JSON parse error.
- `ordo-loop--repo-root` is the directory `ordo` was loaded from. When ordo is
  loaded from a nix store path that directory is read-only and is not the git
  checkout, so `ordo-agent-apply-last` cannot work there. I did not check how
  rafik loads it.

## Retrieval core findings [core]

### Risks to data and correctness

- `ordo.el:946`: `ordo-recalculate-embeddings` drops `data_embeddings` before it
  re-embeds, and loads every chunk into memory. An embedding failure midway
  leaves semantic search empty until a rerun completes. The pending change from
  a 768-dimension to a 1024-dimension embedder goes through this function.
  (verified)
- `ordo-index.el:1105`: the async reindex and the watcher ignore
  `ordo-embed-locator`. The sync path honours it at lines 291 to 301, so vectors
  differ by the path that wrote them. Latent while the default is nil.
  (verified)
- `ordo-index.el:271`: the package declares Emacs 29.2. The reviewer recalled
  that `with-sqlite-transaction` in 29 commits on error, which would commit a
  half-replaced source after `ordo--delete-data-for-source`. The local Emacs is
  31.1.50 and rolls back. (suspected; the Emacs 29 source was not checked)
- `ordo-watch.el:143`: watcher runs are not deduplicated against each other or
  against `ordo--reindex-async-active`. Two embeds of one file finish in
  arbitrary order, so older content can win until the next sweep. (verified by
  reading)
- `ordo-source-org.el:174`: `(org-mode)` runs on every indexed Org file with only
  `org-inhibit-startup`, so the operator's `org-mode-hook` functions run per
  file. A `#+SETUPFILE:` line may be read or may prompt from a timer. (hooks
  verified; SETUPFILE suspected)
- `ordo-source-nixopt.el:32`: a blocking `call-process "nix" build` on the main
  thread during plan enumeration (`ordo-index.el:934`), with no bound when the
  binary cache misses. (verified)
- `ordo-source.el:80`: `grep -rl OPTION` passes link text as a pattern with no
  `-e` or `-F`, so an option that starts with `-` is read as a flag. (verified,
  low severity)
- `ordo-index.el:1395`: the `ordo-reindex-cancel` docstring says the async path
  never prunes. The `ordo-reindex-all` docstring at line 782 and the code say it
  does. (verified)

### Code that can be deleted

The reviewer estimated 300 removable lines before any docstring is trimmed.

- `ordo.el:423`: `ordo-find-similar` has no caller outside the tests. Without it,
  `ordo--async-do` (lines 784 to 861), the `async` dependency and
  `test-ordo-async-injection.el` serve only `ordo-async-recalculate-embeddings`.
  (verified)
- `ordo.el:505`: `ordo-split-semantically` and its helpers have no callers: lines
  145 to 153, 208 to 236, 434 to 537, and `ordo-tar-executable` at line 102.
  (verified)
- `ordo-db.el:88`: the `kinds` table is created and filled and never queried, and
  `ordo-kinds` wraps a constant. (verified)
- `ordo-tool.el:329`: `ordo-tool-search` and `ordo-tool--legacy-arm` have no caller
  in the repository's non-test sources. Check the dotfiles before deleting.
  (not verified outside the repository)

### Architecture

- The `require` graph is acyclic: `ordo-db`, then `ordo-chunk`, then the source
  modules, then `ordo-index` and `ordo-scope`, then `ordo.el`, then `ordo-search`,
  with `ordo-search-ui`, `ordo-tool`, `ordo-watch` and `ordo-eval` on top.
- `ordo.el` is not the root its name suggests. It holds the retrieval SQL
  (`ordo--find-similar`, line 325), the reranker, the async helper and leftover
  ELISA code, so every consumer loads `async`, `plz`, `llm`, `info` and all four
  chunkers.
- Private symbols cross files: `ordo-eval` uses six from `ordo.el`, `ordo-index`
  five from `ordo-source-file`, and `ordo-watch` four from `ordo-index`.
  `ordo-db.el:27-28` forward-declares caches owned by `ordo-index` so that it can
  clear them, which inverts the layering.
- `ordo-index.el` (1,722 lines) holds five responsibilities: the write path
  (93-337), the stats cache (339-412), the plan and sync reindex (414-860), the
  async reindex state machine (862-1418) and freshness (1420-1722), with the
  census at 963-1080. About half the file is docstring narrative.

### What is sound

- `bin/ordo` has no injection hole the reviewer could find. Every free string
  passes through `elisp_string` (lines 139 to 142). `--limit`, the preview id,
  `--arm` and `--kind` are whitelisted, and filters are wrapped in `quote`.
- SQL is built by interpolation and consistently through `ordo--sql-quote` or
  `%d`.
- No file content reaches `eval` or a shell. All three `call-process` calls use
  argument lists.
- The external surface converges on one path: `bin/ordo`, then `emacsclient -e`,
  then `ordo-tool-*`, then `ordo-search-documents`.

## Facts recorded in the loop spec that matter here

- The `agent-shell` collection holds 0 chunks while `~/.agent-shell/transcripts`
  holds 152 Markdown files.
- unidex's dense arm runs on `HashedEmbedder` because the `fastembed` extra is
  not installed, so its recall is lexical in effect.
- `ordo-loop--corpus-generation` has a stated gap: `ordo-recalculate-embeddings`
  replaces every vector without moving the fingerprint.

## What the review did not cover

- The full suite was not run, and CI was not run.
- `ordo-eval.el` was read only where the loop calls into it.
- The dotfiles packaging of ordo and `emanix-ordo.el` were not reviewed.
- Whether crew members work in git worktrees was not checked.
- No benchmark of Ollama against `ik_llama.cpp` was made.
