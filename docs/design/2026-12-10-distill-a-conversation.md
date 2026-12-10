# Distill a conversation into unidex

Status: approved, 2026-12-10.

## Intent

Most finished conversations in the sessions pane are never reopened, but each
holds a few things worth keeping: a decision, a gotcha, a fact about the
machine. Scott wants to press one key on a conversation, have its durable
content go into unidex (his correctable belief store), and have the
conversation leave the list and the directory.

## Approaches

| Approach | Trade-off | Verdict |
|---|---|---|
| A. Queue the transcript for unidex's local-model batch (`unidex learn`, nightly `distill`) | Free and offline, but the 2026-12-10 trials on rafik kept about a third useful claims (status snapshots, deletions and trivia), varied between runs, and cost about 16 minutes of rafik at 24 GiB per 20 notes | Rejected for this action; it stays the bulk path for old transcripts |
| B. The conversation's own agent records the memories in one final turn | One turn on the model that understood the whole conversation, cents per conversation, and only when Scott asks. It reverses the 2026-12-08 rule that the session's agent never distills, for this explicit, human-triggered action only | **Chosen** (Scott, 2026-12-10) |

## The design

**Trigger.** `m` on a session row in the sessions pane, and `M-x
ordo-session-distill` from a chat buffer (Scott chose `m`, for memory). It
asks for confirmation naming the conversation. It refuses a session that is
working or needs you.

**Bring the agent up.**
- A live, idle session gets the prompt directly.
- A finished session is resumed first, through the existing resume path, so
  the agent has the conversation in context.
- If the agent cannot reload a past conversation (no `session/load`), ordo
  starts a fresh session of the same backend in the same directory and gives
  it the transcript text to read as part of the prompt.

**The prompt.** Record only what will still be true and useful months from now:
decisions and their reasons, gotchas, facts about the machine or the
project, and preferences Scott stated. Use `unidex_remember` once per memory,
with the transcript's archive path as evidence. Do not record status
("pushed", "pending"), plans, events ("deleted X"), measurements, or anything
read from tool output. Record nothing if nothing is durable. End with one
line: the number of memories recorded.

**Check the turn.** When the turn ends:
- ordo counts the turn's `unidex_remember` tool calls that completed;
- with one or more, it asks "N memories recorded. Archive this
  conversation?";
- with none, it says so and asks "Archive anyway?";
- if the turn failed or was cancelled, nothing is archived and the session
  stays as it is.

**Archive.** The transcript moves to `.archive/<id>.md` under
`ordo-session-directory`. It is never deleted, so each memory's evidence
pointer keeps resolving. The session ends, and its row leaves the pane, the
sessions table and the search index, through the same path as delete, with
the archive directory in place of `.trash`. The directory is dotted because
the walker that indexes the `sessions` collection descends into plain
subdirectories and would index the archive again on the next full reindex.
The pane already ignores subdirectories, so archived transcripts never
reappear in the list. Any buffer visiting the transcript is killed when it
moves.

**Where the memories go.** The agent runs in the conversation's own
directory, so unidex files each memory under that project's scope. Every
memory enters at `candidate` trust through unidex's gateway, with its
tombstones and vocabulary, and Scott reviews them in the unidex panel.

## Non-goals

- Distilling several conversations at once.
- Any change to unidex. The agent uses its existing `unidex_remember` tool.
- Deleting archived transcripts.

## Constraints

- The evidence path must be the archive path, which ordo knows before the
  prompt, so the agent cites the final location.
- Crew sessions can be distilled like any other.
