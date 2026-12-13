# Context restart and sleeping members

Status: built for ordo, 2026-12-09 (`ddfeda9`, `8e910e2`). The behaviour was
designed and agreed with Scott on 2026-10-13 for agent-shell-crew
(`~/docs/dev-process/agent-shell-crew/docs/plans/2026-10-13-context-restart-and-sleep.md`)
and was never built there, because ordo replaced that package first. This
record ports it to ordo. Where the two differ, this one governs.

## Intent

Two costs dominate a crew on whistle. Tokens: every model call re-reads its
whole session, and owners closed at a median of 119k context with a tail past
500k. Memory: each Claude session holds about 250 MB on an 11 GB machine,
checkers sit idle most of the time, and a full crew plus a build has run
whistle out of memory and killed `emacs.service`. `:fresh-per-item` bounds a
member between items, not within one, and it keeps every member awake.

## Goals

1. **Fresh at a context threshold.** A member over `:fresh-at-context N`
   tokens at a turn end, owning an ACTIVE item, is asked once to checkpoint
   and end its turn. At its next turn end it gets a fresh session through the
   existing refresh, with its items and checkpoints in the intro.
2. **Sleeping members.** A `:fresh-per-item` member with no PENDING or ACTIVE
   item and no held nudges sleeps at its turn end: its session ends and ordo
   remembers it. A nudge wakes it, and the text arrives after its brief.
3. **A cap on waking.** With `:max-awake N` on a profile, a wake that would
   make more than N of the crew's members run waits in line, first in first
   out, and starts when another member sleeps or stops. The lead and a member
   the human wakes are exempt from waiting but count towards N.
4. **What the human sees.** The crew list shows `asleep`. RET on a sleeping
   member wakes it. A sleeper owning a PARKED item is not stalled, and a crew
   whose members are all asleep keeps its status dot.

## Non-goals

- A mid-turn steer to catch growth inside one turn.
- Sleep across an Emacs restart. The list is in memory; `ordo-crew-start-profile`
  rebuilds it.
- Role pooling.

## Constraints

- All three keys are opt-in. A crew with none of them behaves as today.
- Nothing project-specific in the package. The numbers live in a profile.
- No new timer. Sleep and the ask happen at a turn end, which ordo already
  handles for `:fresh-per-item`; the backstop wake rides the existing watch
  tick.
- Cost is kept. Before a session ends for a restart or for sleep, its spend
  since the member's last close is recorded on its ACTIVE item, as a close
  records it.

## Mapping onto ordo

| Agreed design (agent-shell-crew) | ordo |
|---|---|
| `agent-shell--state :usage :context-used` | `(plist-get (ordo-session-usage-summary s) :used)` |
| `agent-shell-crew--notify` (one place every nudge passes) | `ordo-crew--notify` |
| `agent-shell-crew--maybe-refresh` and its blockers | `ordo-crew--maybe-refresh`, `ordo-crew--refresh-blocker` |
| `agent-shell-crew-start-profile` / `-stop` | `ordo-crew-start-profile` / `ordo-crew-stop` |
| `agent-shell-crew-watch-mode` tick | `ordo-crew--watch` |
| member status in the crew list | `ordo-crew-list.el`, `ordo-crew-health` |
| session-changed hook | `ordo-crew-changed-hook` / the list refresh |

The refresh must pass the member's own `:fresh`, `:fresh-at-context`,
`:backend`, `:model` and `:claude-settings`, so a member with only the
threshold does not become fresh-per-item at its first restart.

## Approaches

There is one sensible way: port the agreed design onto the matching ordo
functions. A separate sleep timer was rejected in the original (turn ends
already exist), and a mid-turn steer was rejected for interrupting edits.

## Decided

- The behaviour and its keys: Scott, 2026-10-13.
- Pearl's numbers: `:fresh-at-context 220000` on owners and checkers,
  `:max-awake 4` on its profiles (the 2026-10-18 addition, set for Pearl).
  These are the agreed values and are set in Pearl's profile, not the
  package.

## As built

- The sleep list is `ordo-crew--sleepers` and the wake queue
  `ordo-crew--wake-queue`, both in-memory in `ordo-crew.el` and keyed by root;
  `ordo-crew--wake-expected` holds the wakes a restart still has to make.
- The crew list's RET calls `ordo-crew-wake` with `'human`, which skips the
  queue and still counts towards `:max-awake`.
- The tests are in `test/test-ordo-crew-list.el` and `test/test-ordo-crew.el`.
