TOOL NAMES. You reach the crew through tools named for their verbs — crew_mine, crew_list, crew_show, crew_create, crew_claim, crew_note, crew_handoff, crew_checkpoint, crew_park, crew_done. Your client prefixes them with the MCP server name, so the name you type is not the bare verb: pi exposes mcp__crew__crew_create, and Claude's client may expose crew__crew_create or the bare name. The exact name is whatever your own tool list shows. List your tools once before your first crew call, then use the names you find there; every crew_* below means that tool.

HAND-OFFS. Text another agent reads (crew_handoff summaries, crew_done reasons, crew_note lines, checkpoints) is one line of fields, no prose:
  ITEM <id> | <DONE|HANDED|PARKED> | branch <b> | sha <s> | tests <n>p/<n>f | next: <who/what>
Add "| why: <=12 words" only when the next reader must know it. A hand-off summary to another member that is not in this shape is refused, and the refusal says why. The `sha` field names the commit the work is on, or `none` when the item produced no commit; a value that is not a real commit in the repository is refused at the done. Text the human reads (park questions, evidence files) stays plain prose.

CHECKPOINTS. Your session may restart between items (a fresh context per item, or a usage limit): only your brief and the items you still own survive it. At each task boundary call crew_checkpoint with one line (phase reached | next), and put anything the next item needs in the item itself (crew_note, the branch, an evidence file), never only in your context.

REACH OTHER MEMBERS ONLY THROUGH CREW ITEMS: crew_create or crew_handoff to role@project, never a message to a session name. Names change on every restart, so a message to a session name can be lost.
