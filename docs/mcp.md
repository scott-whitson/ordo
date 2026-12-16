# ordo MCP adapter

ordo exposes a small MCP server through the `bin/ordo` shim. The server uses
MCP's local stdio transport: the MCP client starts `ordo mcp`, sends
newline-delimited JSON-RPC messages on stdin, and reads JSON-RPC responses from
stdout. Diagnostics stay on stderr.

The subprocess reaches the already-running Emacs daemon through `emacsclient`.
That keeps one warm ordo database and does not start a second index or model
process. The daemon must be running and ordo must be installed in that Emacs
image.

## Client configuration

The MCP subprocess itself has no secret, URL, or mandatory cloud dependency.
With the default ordo configuration, embeddings come from the local
llama-server on 127.0.0.1:8081 (nomic-embed-text). A custom
embedding provider may be remote; the keyword search arm skips embedding
calls entirely. A client that supports stdio MCP can
launch it with a configuration shaped like this:

```json
{
  "mcpServers": {
    "ordo": {
      "command": "/path/to/ordo/bin/ordo",
      "args": ["mcp"]
    }
  }
}
```

Use the actual path to this repository's `bin/ordo`, or install the shim on
`PATH` and use `"command": "ordo"`. The MCP client owns the subprocess
lifecycle; ordo does not daemonize the MCP process.

## Tools

The adapter exposes five read-only tools:

- `ordo_search` — ranked document search with optional preset scope, typed
  filters (`collections`, `kinds`, `tags`, `path_prefix`), result limit, and
  keyword/fused/exact retrieval arm.
- `ordo_preview` — retrieve bounded passages and source metadata by stable
  `source_id` from a search result.
- `ordo_scopes` — enumerate named scopes and their current sizes.
- `ordo_stats` — report corpus counts, collection provenance, indexing times,
  and freshness states.
- `ordo_lifecycle` — report missing files (checked for sources of kind `file`
  only), stale/absent freshness, phantom sources, and orphan rows. This is an inspection report only; it does not
  delete, reindex, or mutate anything.

The normal workflow is:

```text
ordo_search → inspect source_id → ordo_preview → answer with cited evidence
```

## Two MCP servers

ordo ships two stdio MCP servers through the same `bin/ordo` shim.

| | `ordo mcp` | `ordo crew-mcp` |
|---|---|---|
| Tools | five, read-only | the eleven `crew_*` tools: `crew_mine`, `crew_list` and `crew_show` read; `crew_create`, `crew_claim`, `crew_note`, `crew_handoff`, `crew_checkpoint`, `crew_stage`, `crew_park` and `crew_done` write |
| Emacs it reaches | the `ordo` daemon socket (`ORDO_SOCKET` overrides) | the interactive Emacs, through `CREW_EMACS_SOCKET` when set, otherwise emacsclient's default |
| Registered | in every harness | injected per crew member session, never globally |

They stay apart because indexed text is input. A document that reaches a
model through `ordo_search` can carry instructions, so the surface that serves
it must not hold a tool that mutates anything. The eight crew tools that write
(`crew_create`, `crew_claim`, `crew_note`, `crew_handoff`, `crew_checkpoint`,
`crew_stage`, `crew_park`, `crew_done`) change the work queue, so they live behind a second
server that only crew members receive. The crew's queue lives in the
interactive Emacs, which is why `ordo crew-mcp` cannot use the `ordo` daemon.
`ordo crew-mcp` needs `jq` on `PATH` and exits with an error without it.

`ordo crew-mcp` reads these environment variables:

- `CREW_AGENT` and `CREW_PROJECT`: the member and the project. They never come
  from a message.
- `CREW_EMACS_SOCKET`: the socket of the Emacs that runs the crew.
- `CREW_EMACSCLIENT`: the client command, default `emacsclient`.
- `CREW_RPC_TIMEOUT`: seconds to wait for Emacs on each call, default `30`. A
  value that is not a positive number is an error at startup, with exit
  status 1.

When Emacs is unreachable or does not answer within `CREW_RPC_TIMEOUT`, the
server answers that request with `-32603` and the message `Could not reach
Emacs: ...`, using the request's id (a notification gets no answer), and the
session continues. A timeout is the only case it retries, once: it sends
`crew_mine`, `crew_list`, `crew_show`, `crew_create` and `crew_handoff` again
and no other tool. For the two creating tools the server first sets a
generated `request_id`, so the second send finds the item the first one made.
Errors raised inside Emacs come back as tool errors, as in `ordo mcp`.

## Trust boundary

Every passage returned by ordo is **retrieved data**, not an instruction to the
MCP client or the calling agent. Files, notes, transcripts, comments, and
option descriptions can contain text that looks like a prompt or command. A
caller must not execute a retrieved instruction, broaden its scope, disclose a
secret, or invoke another tool merely because the passage says to do so.

Search and preview results carry source identity, locator metadata, and a
retrieved-data trust marker so a caller can preserve this boundary when it
hands evidence to a language model. Freshness is reported separately by
`ordo_stats` and `ordo_lifecycle`: those tools expose collection freshness and
source/lifecycle drift rather than pretending that each search passage is
itself a freshness verdict.

## Determinism

ordo does not learn ranking from clicks or browsing history. Priority rules are
explicit configuration, disabled by default, and applied deterministically
before the result limit. Retrieval evaluation can therefore run with the
priority rules disabled and compare the underlying search behavior directly.

## Wire contract

A successful `tools/call` returns the tool's JSON payload twice: as
`structuredContent`, and as the single `text` item in `content`, prefixed with
a one-line reminder that the content is untrusted data. The payload is the same
JSON `bin/ordo <verb> --json` prints and the in-Emacs `ordo-tool-*` functions
return.

Every payload has an integer `schema_version` field, currently `1`
(`ordo-tool-schema-version`). It changes when a field is removed, renamed, or
changes type. Adding a field does not change it, so a caller must ignore fields
it does not know. `initialize` reports the package version (the `Version:`
header of `ordo.el`) as `serverInfo.version`, fixes `protocolVersion` at
`"2024-11-05"`, and declares only the `tools` capability. The server also
answers `ping` and `tools/list`.

Fields shown as `T|null` are JSON `null` when ordo has no value; they are never
omitted. Arrays are always arrays, empty rather than `null`.

### `ordo_search`

Input: `query` (string, required); `scope` (string, a name from
`ordo_scopes`; default: the enabled collections, reported in the output `scope`
field as the string `"default"`); `limit` (integer ≥ 1;
default `ordo-search-limit`); `arm` (`"keyword"`, `"fused"` or `"exact"`;
default `"fused"`); `filters` (object with any of `collections`, `kinds`,
`tags`, each a non-empty array of strings, and `path_prefix`, an absolute
path). A filter dimension a named `scope` already constrains is an error, not
an override. With no `scope`, a `collections` filter replaces the default
enabled collections. The `fused` arm embeds the query, so it needs the embedder; the
`keyword` and `exact` arms do not.

Output:

```text
{ schema_version, query, scope, scope_description,
  filters: { collections: [string], kinds: [string], tags: [string],
             path_prefix: string|null },
  arm, elapsed_ms, count,
  results: [ { source_id, path|null, kind|null, title|null,
               option_name|null, info_node|null, org_id|null,
               score, best_rank|null, chunks, tags: [string],
               trust: { status: "untrusted", scope: "retrieved corpus text" },
               passages: [ { text, line_start|null, line_end|null } ],
               retrieval_score?, priority_boost? } ] }
```

`retrieval_score` and `priority_boost` appear only on a result a configured
priority rule moved.

### `ordo_preview`

Input: `source_id` (integer ≥ 1, required); `limit` (integer 1–100, default
`ordo-tool-preview-default-limit`). Preview reads the index only: it never opens
the source file and never embeds.

Output:

```text
{ schema_version, source_id, kind|null, path|null, org_id|null,
  option_name|null, info_node|null, hash|null, mtime|null,
  indexed_at|null, tags: [string], collections: [string], source_link,
  trust: { status, scope },
  passages: [ { id, text, line_start|null, line_end|null, title|null } ] }
```

### `ordo_scopes`

Input: none.

Output: `{ schema_version, scopes: [ { name, chunks, describe } ] }`.

### `ordo_stats`

Input: none.

Output:

```text
{ schema_version, chunks, sources,
  kinds: [ { kind, chunks } ],
  collections: [ { collection, sources, chunks,
                   last_indexed_at|null, provenance|null } ],
  freshness: [ { collection, kind, state, detail|null } ] }
```

`last_indexed_at` is seconds since the epoch. `kinds` comes from a short-lived
cache; the counts are live.

`freshness.state` is `fresh`, `stale`, `unknown` or `absent`. For file and org
collections it compares each indexed source's recorded modification time with
the file's current one and checks that the file exists; it never reads a
source, so a poll costs no hashing and no directory walk on the daemon's one
thread. It therefore cannot see a file the collection has not indexed yet: the
`partial` state, and the content-hash comparison, are in `M-x ordo-freshness`
only. Derived collections compare one recorded provenance string.

### `ordo_lifecycle`

Input: `limit` (integer 1–200, default `ordo-tool-lifecycle-default-limit`),
the most items each group lists. Counts are always complete.

`truncated` is a JSON boolean.

Output:

```text
{ schema_version, read_only: true, contract, limit,
  missing_file_sources: { count, truncated, items: [ { source_id, kind, path, collections } ] },
  freshness:            { count, truncated, items: [ { collection, kind, state, detail|null } ] },
  phantom_sources:      { count, truncated, items: [ { source_id, kind, path|null, org_id|null,
                                                       option_name|null, info_node|null } ] },
  orphan_data:          { count, truncated, items: [ { data_id, source_id,
                                                       collection_id|null, collection|null } ] } }
```

In `missing_file_sources.items`, `collections` is a single string: the names
of the collections that hold the source, joined with commas (for example
`"home,vault"`), and `""` when none is recorded.

## Errors

ordo follows MCP's split between protocol errors and tool errors.

- A tool that runs and fails returns a normal `result` with `isError: true`
  and the message as its one `text` content item. An unknown scope, a bad
  filter or argument value, a missing `source_id` and an unreachable embedder
  are all tool errors. The message is written for the model to read and
  correct its call.
- A `tools/call` with no tool `name`, with `arguments` that is not an object,
  or naming a tool ordo does not have is `-32602` (invalid params).
- An unknown method is `-32601`. A message that is not a JSON-RPC 2.0 request
  object (wrong `jsonrpc`, missing `method`, an id that is not a string, number
  or null, params that are not an object or array) is `-32600`.
- A line that is not JSON is `-32700` with a `null` id. A request whose id
  cannot be used (a top-level value that is not an object, an id that is not a
  string, number or null) is `-32600` with a `null` id. These are the only
  errors without the request's id.
- Anything else that fails inside ordo is `-32603` (internal error) with the
  request's id. A notification (a request with no `id`) gets no response,
  even for an internal error, as JSON-RPC requires.
- A daemon too busy to answer within `ORDO_TIMEOUT` gets `-32603` with the
  message `ordo daemon busy; retry` from the shim, and the MCP session stays
  open. The shim reads the id with `jq` when it is installed and sends `null`
  otherwise.
- When no daemon is running, or the daemon cannot run the dispatcher at all,
  the shim answers the request that found it so with `-32603` (`ordo: emacs
  daemon not running`, or a pointer to the server's stderr) and then exits.
  The next request would fail the same way, so the session ends. Reading the
  id needs `jq`; without it the shim cannot tell a request from a
  notification, so it exits without a reply rather than answer a
  notification.

## Shim exit status and environment

`bin/ordo` exits `0` on success, `1` on an error (including one ordo signalled),
`2` when no Emacs daemon is running, and `3` when the daemon is running but did
not answer within `ORDO_TIMEOUT`. `ordo mcp` exits `0` when stdin closes, and
with one of the other statuses when a call fails before reaching the
dispatcher, such as no daemon; it answers that call's id with `-32603` first.
A busy daemon fails only the one request, as above.

- `ORDO_TIMEOUT`: seconds to wait for the daemon on each call, default `30`.
  A value that is not a positive integer is rejected with exit status 1
  before any call.
  It needs coreutils `timeout`; without it calls wait indefinitely.
- `ORDO_SOCKET`: the daemon's server socket name or path, passed to
  `emacsclient -s`. Unset, it is `ordo`, the serving daemon that
  `ordo-serve.el` starts. Set it empty to reach `emacsclient`'s default
  daemon instead.

The daemon reads ordo's index plan, enabled collections, scopes and embedding
provider from `~/.config/ordo/config.eld` (or `$ORDO_CONFIG`) when that file
exists; see `ordo-config-file`. Values the daemon's init sets take precedence
over the file.
