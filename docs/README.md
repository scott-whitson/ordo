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

## Design records

The dated files under `design/` are the designs a source file or the README
cites for why the code is the way it is. They record decisions at the time
they were written and are not rewritten to match today's implementation. Use
`README.org` and `mcp.md` for current behavior. Executed plans and other dated
records were deleted; git history keeps them.

## Dated records

- [`2026-11-29-next-steps.md`](2026-11-29-next-steps.md) — the phase plan
  from 2026-11-29 and its status table as of 2026-12-12. It is not kept
  current.
