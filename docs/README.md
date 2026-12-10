# ordo — documentation

ordo is a local, offline, config-aware retrieval engine for Emacs. It indexes
this machine's configuration and notes, returns ranked source records, and
keeps citations navigable. It is a hard fork of ELISA by Sergey Kostyaev.

The package README is the current behavior guide. This directory contains the
live documents listed below and historical records.

## Live documentation

- [`../AGENTS.md`](../AGENTS.md) — the working rules for every agent that
  changes this repository.
- [`crew-design.md`](crew-design.md) — the crew work queue, its tools, the gate
  and the stages. It carries dated notes that mark which parts predate the move
  into ordo.
- [`mcp.md`](mcp.md) — local stdio MCP configuration, the five read-only tools,
  source preview workflow, and the retrieved-data trust boundary.
- [`drift/`](drift/) — dated reports that compare these documents with the
  code.

## Historical design records

The dated files under `design/` and the dated `2026-*` files directly in this
directory record decisions, plans and first-test notes at the time they were
written. They are intentionally not rewritten to match today's implementation:
some describe the former prose-answer surface or rejected alternatives. Use
`README.org` and `mcp.md` for current behavior.
