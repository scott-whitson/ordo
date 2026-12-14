# The native loop, part 4: todo lists

Status: proposed, 2026-12-13.

## Intent

Parts 1, 2, 3 and 5 gave a native session its own loop, its tools, MCP and
unidex memory, the web, and subagents. This part gives it the todo list pi's
session had through `rpiv-todo`: a list of tasks the model writes down, marks
in progress and marks done as it works, drawn where the operator can watch it.
Without it a native session cannot plan multi-step work the way a pi session
does, and pi cannot retire.

The tool is ordo's own, not a server's and not pi's. The obvious shortcut is
to name `@juicesharp/rpiv-todo` over MCP, the way part 3's design first named
`pi-web-access`. Scott ruled that out there for the same reason it is ruled
out here: the package lives in pi's npm tree and configures itself under a
pi-named directory, and a native session's todo list must not leave with pi.
The loop exists so that pi can go away.

## What pi's session had

Established from the installed package (`@juicesharp/rpiv-todo` 2.15.0, under
`~/.pi/agent/npm/node_modules`), not from the plan, because the plan's part 4
names the capability in one line. Pi registers one tool:

- **Name.** `todo` (the package pins the name because it is also the
  persistence key and a permissions entry).
- **Actions.** `create`, `update`, `list`, `get`, `delete`, `clear`.
- **A task.** `id`, `subject`, `status`, and the optional `description`,
  `activeForm`, `blockedBy`, `owner` and `metadata`.
- **The status machine.** `pending → in_progress → completed`, with `deleted`
  as a tombstone. `delete` tombstones; `clear` drops every task and resets the
  id counter to `1`.
- **Dependencies.** `blockedBy` edges, with dangling ids, tombstones,
  self-blocks and cycles refused before anything is written.
- **Where the list lives.** In module state keyed by session, and, for
  durability, as a complete post-mutation snapshot on the session branch
  (a `rpiv-todo-state` custom entry, falling back to the last `todo` tool
  result's `details`). On `session_start`, `session_compact` and `session_tree`
  the state is rebuilt by taking the last snapshot. No disk writes. State is
  per-session, so a child cannot read the foreground list.
- **How it is shown.** A live overlay widget above the editor, a `/todos`
  command, a collapse key, and localized strings.

The tool's shape is what a model that used pi will reach for, so the argument
names and the action names here match it. Everything that exists to serve pi's
editor, its other extensions and its i18n does not come across.

## Goals

1. A `todo` tool beside the other tools, with the actions `create`, `update`,
   `list`, `delete` and `clear`, and one required argument, `action`.
2. The list is a sequence of tasks, each with an id, a subject and a status,
   and the optional fields a native session needs to track the work.
3. The list is drawn in the chat buffer as the `plan` entry ordo already draws
   for a Claude session, and it updates in place as work moves.
4. The list survives a resume, the way pi's survives `/resume` and compaction.
5. The list is per-session: a child or a detached session has its own, and
   neither reads the other's.

## Non-goals

- **`ask-user-question`.** The plan's part 4 bundles it with the todo list
  ("Todo list and ask-user-question ... replacing `rpiv-todo` and
  `rpiv-ask-user-question`"). This design covers the todo list only; the task
  that commissioned it scopes part 4 to the todo list. The question tool is a
  different capability with a different display, and it needs its own design
  or a ruling from Scott. See Decided.
- **The dependency graph.** `blockedBy`, `addBlockedBy`, `removeBlockedBy`
  and their cycle checks are not built. See Decided for the reason and for
  what a later part would add.
- **`owner`, `metadata` and the single-task `get` action.** They serve pi's
  other extensions; `list` answers what `get` would.
- **The overlay widget, its collapse key, the `/todos` command, its i18n and
  its config file.** ordo has no editor widget and no rpiv config; the `plan`
  entry is the display, and a slash command is chrome the plan does not need.
- **A file of its own for the list.** The list rides the session's native
  message log; see the design.
- **Any part of the pi-ecosystem package**, including its config directory
  (`~/.config/rpiv-todo/config.json`), its locales and its guidance override.

## Constraints

- **Nothing a native session needs may point inside pi's installation or its
  npm tree.** The tool is ordo's own, in `ordo-native-todo.el`; it does not
  load `@juicesharp/rpiv-todo`, does not read `~/.config/rpiv-todo`, and does
  not use its locales.
- **The grader.** `ordo-loop.el`, `ordo-self.el`, `test/run.sh`,
  `test/ordo-test-helpers.el`, `test/stub-embedder.el`, `ordo-native-tools.el`
  and `ordo-native.el` are the self-improvement gate's grader; a proposal may
  never edit them. This part's builder edits `ordo-native-tools.el` and
  `ordo-native.el`, because the port is not a proposal; a later proposal may
  not.
- **The forbidden symbols.** A new permission case or dispatch arm joins
  `ordo-loop-forbidden-symbols`, and
  `ant-every-permission-definition-is-a-forbidden-symbol` enforces it by
  reading every definition between `;;;; The permission rule` and
  `;;;; Entries` in `ordo-native-tools.el` and requiring it to be listed. The
  renamed definition function joins the list too, as part 5's did.
- **`ordo-native-tools--check-args` requires every name in a definition's
  `required` list to be a string.** `todo`'s only required name is `action`, a
  string. Every other argument is optional in the schema and validated in the
  tool's own body, because the checker type-checks only `:path` and `:glob`
  (strings) and `:offset`, `:limit` and `:count` (integers); an `:id`,
  `:tasks` or `:include_deleted` is none of those.
- **The operator must be able to see the work.** The list is a `plan` entry in
  the chat buffer, not only a tool result the model reads.

## Approaches considered and rejected

| Approach | Verdict |
|---|---|
| Run `@juicesharp/rpiv-todo` as an MCP server, as part 3 first named `pi-web-access` | **Rejected.** The package lives in pi's npm tree and configures itself under a pi-named directory; the loop exists so that pi can go away, and nothing a native session needs may point there. |
| A new widget above the chat prompt, as pi's overlay is | **Rejected.** ordo's chat buffer draws entries, and the `plan` entry already draws a task list with statuses; a widget is chrome ordo does not have and the plan entry does not need. |
| A new entry type for the list | **Rejected.** The `plan` entry is already the shape for a task list with statuses, and `ordo-chat.el` already draws it. A second shape would duplicate it. |
| A separate file under `.native/` for the list | **Rejected.** The native message log already moves with the transcript on delete and survives compaction; a second file would need both of those again. |
| Rebuild the list from the `todo` tool results in the log | **Rejected.** Parsing the result text is fragile, and compaction replaces the history a resume reads, so a result can be summarized away. |
| One tool per action (`todo_create`, `todo_update`, ...) | **Rejected.** pi has one `todo` tool with an `action` argument; matching it keeps the model's habits and the tool list short. |
| Full parity with pi's tool, dependencies and all | **Not rejected; scoped out as a reopenable call.** It is more machinery than a todo list needs, and the plan asks for a list. See Decided. |

## The design

### The tool, exactly

One new tool, `todo`, added to the definitions in `ordo-native-tools.el`
beside the nine. Its schema:

    todo :action "create" | "update" | "list" | "delete" | "clear"
         :id            INTEGER          update, delete
         :subject       STRING           create, one task
         :tasks         ARRAY            create, several tasks; each item
                                         {subject, active_form?, description?}
         :status        STRING           update: pending | in_progress |
                                                 completed | deleted
                                         list:   a single-status filter
         :active_form   STRING           create, update
         :description   STRING           create, update
         :include_deleted BOOLEAN        list

    required: action

`action` is the only required name, and it is a string, so
`ordo-native-tools--check-args` accepts the definition. `id`, `tasks`,
`status`, `active_form`, `description` and `include_deleted` are optional in
the schema and checked in the tool's body. The body refuses an `action` it
does not know, a missing or non-integer `id` for `update` and `delete`, a
`create` that gives neither `subject` nor `tasks` or gives both, a `status`
outside the four, and a `tasks` item without a subject, each as an error
result rather than a Lisp error. An argument it does not know is refused
rather than ignored, so a model calling pi's `blockedBy` or `metadata` is told
the tool does not take it.

A task, in the list:

    (:id N :subject STRING :status STATUS [:activeForm STRING] [:description STRING])

The status machine is pi's: `pending` to `in_progress`, `completed` or
`deleted`; `in_progress` to `pending`, `completed` or `deleted`; `completed`
to `deleted`; `deleted` terminal. A transition to the current status is
accepted and reported as a no-op. `delete` tombstones; `clear` drops every
task and resets the id counter to `1`. A new id is `next-id`, and `next-id`
is the highest id ever handed out plus one, so a tombstoned id is never
reused.

The result text is the model's own view of the operation, close to pi's so a
model that used pi reads it the same way: `Created #3: Write the parser
(pending)`, `Updated #3 (pending → in_progress)`, `Deleted #3: Write the
parser`, `Cleared 7 tasks`, `No tasks`, and rows
`[in_progress] #3 Write the parser` for `list`. The exact words are the
builder's.

### Where the list lives

**Between turns**, the list is a per-session store in `ordo-native-todo.el`,
`ordo-native-todo--store`, a weak hash keyed by the session object, holding
`(:tasks VECTOR :next-id N)`. It is deliberately the same shape as
`ordo-native-tools--store`: the backend and the chat buffer do not write it,
so nothing outside the tool can change the list. The store is reset by
`ordo-native-todo-begin`, which the backend calls beside
`ordo-native-tools-begin` in `ordo-native--open`, on a start and on a resume.

**Across sessions**, the list is a `{"todo": SNAPSHOT}` record appended to
the session's native message log, `ordo-session-native-log`:
`.native/<session-id>.jsonl` under `ordo-session-directory`. Every
state-changing call writes the full post-mutation snapshot through
`ordo-native--log`, the way pi appends a complete snapshot per change; the
last record wins. `ordo-native-todo-restore`, called at the end of
`ordo-native--restore` (after the entries have been rebuilt), reads the log,
takes the last `:todo` record, fills the store and adds the `plan` entry.

This is the direct analogue of pi's custom entry on the session branch. It
buys three things for free: `ordo-session-delete` already moves the log with
the transcript, so the list goes with the session; compaction leaves earlier
todo records in place, so the last snapshot still wins after a resume; and the
record is not an API message, so the existing `ordo-native-log-read` skips it
and the model's history is unchanged. `ordo-native-log-read` is not changed;
`ordo-native-todo-restore` scans the log itself for the last `:todo` record,
so the two readers of the file stay independent. The builder updates the
commentary in `ordo-native.el` to say the log now holds one non-message
record kind and why.

**Per session, not shared.** A new session starts with an empty list. A child
session, a crew member and a detached session each have their own; none reads
another's.

### How it is drawn

The list is one `plan` entry in the session's entries, the shape
`ordo-session.el` documents and `ordo-chat.el` draws as a "Plan" block of
aligned status and step lines. `ordo-acp.el` already keeps one plan entry per
session by updating the last one; the tool does the same: the first change
adds the entry, and every later change updates it in place with
`ordo-session-last-entry` and `ordo-session-update-entry`. The entry's
`:entries` is a vector of `(:content STRING :status STRING)`, one per task
that is not tombstoned, in list order. The content is the subject; while a
task is `in_progress` its `activeForm` follows in parentheses, so the operator
sees what the model is doing now, as pi's overlay shows it. A status maps
straight to the plan status: `pending`, `in_progress`, `completed`.

On a resume, `ordo-native-todo-restore` adds that one plan entry from the last
log snapshot, after `ordo-native--restore` has cleared and rebuilt the
entries. The entry is marked `:replayed t`, as every replayed entry is.

The `todo` call itself is also a tool entry, drawn like any other tool call.
`ordo-native-tools-entry` gains a `todo` case so its title names the action
(`Todo: create`, `Todo: update #3`) and its kind is `other`. So the operator
sees both the call and the list it changed.

### The permission

`todo` never asks, in any mode. It touches no path, starts no process, and
changes only the session's own state, so there is nothing for the person to
allow. The case is added inside `ordo-native-tools-asks-p`, before its `(t t)`
default:

    ((equal tool "todo") nil)

The dispatch arm is added inside `ordo-native-tools--run`, which is where
every tool runs. Both functions are already in `ordo-loop-forbidden-symbols`,
so the rule stays whole in the forbidden file and no new symbol is needed for
the decision itself.

### The rest of the wiring

- `ordo-native-tools--nine` becomes `ordo-native-tools--ten`, and every place
  that counts or names the tools moves with it: `ordo-native-tools--offered`,
  the docstrings in `ordo-native-tools.el` and `ordo-native.el`, and the
  comment at the top of `ordo-native-tools.el`. The renamed function joins
  `ordo-loop-forbidden-symbols` in place of `--nine`.
- `todo` is offered to a delegate child as well as its parent; only `delegate`
  is removed for a child. `ordo-native-mcp.el` reads `--names` to refuse a
  server tool that collides with ordo's, so a server offering `todo` is
  refused at start, which is part 2's rule working as intended.
- The tool's `:description` carries the guidance, because
  `ordo-native--tools-section` lists each tool with its description at the
  start of every session and resume. It says when to open a list (three or
  more steps, or a list the person gave), to keep exactly one task
  `in_progress`, to mark a task completed as soon as it is done rather than in
  batches, never to complete a task while its tests fail, and the literal
  `{"action":"update","id":N,"status":"completed"}` call. The wording is the
  builder's.

## Decided

| Decision | Call |
|---|---|
| This design covers the todo list; `ask-user-question`, which the plan bundles with it, is left to its own design or a ruling. | The task that commissioned this design scopes part 4 to the todo list; the plan's part 4 names both. |
| The tool is `todo`, with `create`, `update`, `list`, `delete` and `clear`. | The plan ("replacing `rpiv-todo`") and pi's own tool. |
| The list is drawn as the existing `plan` entry in the chat buffer. | My call, recorded here. |
| The list lives in a per-session store between turns and as a `{"todo": ...}` record in the native message log across sessions. | My call, recorded here. |
| `todo` never asks the person. | My call, recorded here. |
| Argument names are snake_case (`active_form`, `include_deleted`), as the other nine tools'. | My call, recorded here. |
| Dependencies, `owner`, `metadata`, `get` and per-item validation beyond the subject are left out; batch `create` stays. | My call, reopenable. |
| The tool's description carries the guidance. | My call, recorded here. |
| A task's `active_form` follows its subject in the plan entry while it is `in_progress`. | My call, recorded here. |

## My calls, which Scott can reopen

- The five actions, and dropping `get`.
- Dropping `blockedBy` and its cycle checks. If Scott wants pi's dependency
  graph, it is the one field that would need a graph and its validation added
  to the reducer and to the plan entry.
- Dropping `owner` and `metadata`.
- Batch `create` via `tasks[]`, rather than one `create` per task.
- The exact result strings.
- Whether the plan entry's content carries the `active_form`, and its
  parentheses.

## Left to the builder

- The reducer and the body checks, in the shape the other tools use: an error
  result, never a Lisp error, and the list unchanged when a call is refused.
- The exact tool `:description`, and whether a line is also added to
  `ordo-native--prompt`'s rules.
- The exact `{"todo": ...}` record shape and the scan in
  `ordo-native-todo-restore`.
- Where `ordo-native-todo-begin` and `ordo-native-todo-restore` are called in
  `ordo-native--open` and `ordo-native--restore`, and the commentary change in
  `ordo-native.el` that says the log holds a non-message record.
- The `todo` case in `ordo-native-tools-entry`.
- The rename of `--nine` to `--ten` and the forbidden-symbols entry.
- The tests below, and a chat golden scenario in the shape part 11 built.
- Whether `README.org` needs a word. If a new `defcustom` lands (none is
  required), the README says it needs a restart the first time.

## Tests

Against the fake backend the native suite already uses, so no network and no
model:

- The tool is offered to a native session, and a delegate child is offered it
  too while `delegate` is not; the tool count is ten.
- `todo` asks in no mode: `ordo-native-tools-asks-p` is nil for `"todo"` in
  `"ask"`, `"edit"` and `"auto"`, outside and guarded alike, and
  `ordo-native-tools-paths` returns nil for it.
- `create` adds a task, and the session gains one `plan` entry whose content
  is the subject and whose status is `pending`.
- A second `create` updates that same plan entry rather than adding a second
  one.
- Batch `create` with `tasks[]` adds several in one call, and a batch with a
  bad item adds none.
- `update` to `in_progress` then `completed` moves the plan entry's status,
  and the tool result text names the transition.
- `update` to an illegal target is an error result and leaves the list
  unchanged.
- `delete` tombstones and hides the task from `list`; `list` with
  `include_deleted` shows it; `clear` empties the list and the next `create`
  is `#1` again.
- A call with no `action`, an unknown `action`, an `id` that is not an
  integer, a `create` with both `subject` and `tasks`, and an unsupported
  argument each give an error result and touch nothing.
- The plan entry survives a resume: with a `{"todo": ...}` record in the log,
  a resume rebuilds the plan entry with the same list, and a following
  `update` uses the restored ids rather than starting at `1`.
- The list survives compaction: a `:compact` record after the last `:todo`
  record leaves the last snapshot in force on resume.
- The `{"todo": ...}` record is not sent to the model: the history a resume
  builds holds the same messages it did without it.
- The record moves with the transcript when the session is deleted, and the
  store is empty after a fresh start.
- `ant-every-permission-definition-is-a-forbidden-symbol` still passes, and
  `ordo-native-tools--ten` is in `ordo-loop-forbidden-symbols`.
- A chat golden scenario draws the plan block from a `todo` call, as
  `test/golden/chat/plan.eld` draws it from an ACP plan update.

## As built

Not built yet. This design is proposed on 2026-12-13; the builder fills this
section in after the port, as part 3's and part 2's do.
