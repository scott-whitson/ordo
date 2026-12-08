# Crew: first manual test

This script runs one small crew end to end: a lead and an owner working one item in a scratch project. It assumes the ordo checkout at `~/projects/ordo` is the loaded copy, and that dotfiles already set `ordo-crew-directory` to `~/docs/org/work/agents/` and load `crew-profiles.el`. Both are true now, so neither is a step.

The scratch project is an empty git repo under `/tmp`, so no real project is touched. The crew's queue file does go into your real crew directory, `~/docs/org/work/agents/`. It is named after the project and a short hash of the project's full path, `<project>-<hash>.org` — for this test, `ordo-crew-scratch-<hash>.org`. The last step removes it.

## Steps

1. Confirm the checkout is the loaded copy. Run `M-: (list (locate-library "ordo-crew") ordo-crew-directory)`. It returns `("/home/scott/projects/ordo/ordo-crew.el" "/home/scott/docs/org/work/agents/")`.

2. Make the scratch project. Run:

   ```sh
   mkdir /tmp/ordo-crew-scratch && git -C /tmp/ordo-crew-scratch init
   ```

   The crew takes its project name, `ordo-crew-scratch`, from the directory name.

3. Make the owner a pi member, so the test crosses two backends. Run `M-:` and evaluate:

   ```elisp
   (setf (alist-get "owner" ordo-crew-roles nil nil #'equal) (plist-put (copy-sequence (cdr (assoc "owner" ordo-crew-roles))) :backend "pi"))
   ```

   The lead keeps its default, claude. The setting lasts until Emacs restarts.

4. Start the crew. Run `M-x ordo-crew-start`. Answer the directory prompt with `/tmp/ordo-crew-scratch/` and the roles prompt with `lead,owner`. Two sessions start. To try a profile instead, run `M-x ordo-crew-start-profile` and pick one; this test uses `ordo-crew-start` so that no real profile starts.

5. Open the sessions pane with `M-x ordo-sessions`. Running it again hides an open pane, so run it once. Under the heading for `/tmp/ordo-crew-scratch/` it lists `lead@ordo-crew-scratch` and `owner@ordo-crew-scratch`, each with the glyph `○` (idle). The other glyphs are `●` working, `◐` needs-you and `✓` done. If a role sets `:model`, the session uses that model, because the crew picks it with the ACP `session/set_config_option` call.

6. Open the lead's chat buffer from the pane with `RET`. Type the text below and press `C-c C-c`:

   ```text
   Create one item for owner@ordo-crew-scratch with the crew_create tool (use whatever name your own tool list gives it). Title: "write hello.txt". Brief: "Write /tmp/ordo-crew-scratch/hello.txt containing exactly the word ordo, then mark this item done with the required one-line shape." Then stop.
   ```

   The lead calls `crew_create` and says it made an item. The owner's pane glyph changes to `●`, because the crew nudges an owner when an item arrives.

7. Open the crew queue with `M-x ordo-crew-open`, choose `/tmp/ordo-crew-scratch/`, and find the item. It is a top-level heading with `:OWNER: owner@ordo-crew-scratch`. Once the owner claims it, the keyword is `ACTIVE` and the log has a `claimed by owner@ordo-crew-scratch` line. Check that it is `ACTIVE` before the next step.

8. Answer the permission prompt in the owner's chat buffer. A line starting `? ` and ending `[y]es [n]o [a]lways` appears, and the pane glyph is `◐`. Typing in the prompt does not answer it. Move point onto that line with `C-p` and press `y`. The turn then continues. Do not press `a` in this test. If pi never asks, because its tools run without prompts, ask the claude lead in its own chat to "Run `date` in the shell" and answer that prompt the same way. Step 9 then applies only if the lead has an `ACTIVE` item; otherwise skip step 9 and record that.

9. Check the permission log. In the queue file, the owner's item has a log line `permission for owner@ordo-crew-scratch: TOOL -> allow`. The crew logs a permission only on the member's `ACTIVE` item, which is why the prompt comes inside the item's own turn.

10. Watch the owner finish. When its turn ends, the item is `DONE`, with `:STATUS:`, `:COST:` and `:MODEL:` filled, and the log ends with the owner's one-line summary, `done by owner@ordo-crew-scratch: ITEM <id> | DONE | branch <b> | sha <s> | tests <n>p/<n>f | next: <who/what>`. The owner returns to `○`.

11. Test an urgent message at a working member. In the owner's chat buffer, send "Count slowly from 1 to 200, one number per line, then stop." While its pane glyph is `●`, go to the lead's chat and send "Call crew_create for owner@ordo-crew-scratch with title urgent test and urgent set to true." The urgent message is steered into the owner's turn, or the turn is cancelled and the message resent. Either way the owner acts on it next.

12. Test an urgent message at a prompt. Wait for the owner to return to `○` first, or the message queues behind the step-11 turn. Then in the owner's chat buffer send "Run `uname -a` in the shell." When the prompt shows and the glyph is `◐`, have the lead create another urgent item for the owner as in step 11. The message waits. It is sent only after you answer the prompt, so the answer is never cancelled. Skip this step and record it if pi shows no prompt.

13. Show the crew list with `M-x ordo-crew-list`, choosing `/tmp/ordo-crew-scratch/`. It has one row per member with status, item state, title and id. Press `RET` on a row to jump to that member's session.

14. Show the board with `M-x ordo-crew-board`, choosing the same project. Only open items show, because the board hides closed rows that have no ref. Press `a` to toggle closed rows, so the closed item appears. Press `RET` on a row to open it.

15. Stop the crew. Run `M-x ordo-crew-stop` and choose `/tmp/ordo-crew-scratch/`. It asks for no confirmation, and raises a `user-error` while an item is `ACTIVE` or a member is working, at a prompt or holding messages. Then run `C-u M-x ordo-crew-stop` to force it. The sessions stay in the pane as `✓` (done).

16. Remove the test's leftovers. Run:

    ```sh
    rm -rf /tmp/ordo-crew-scratch && rm ~/docs/org/work/agents/ordo-crew-scratch-*.org
    ```

    If `~/docs/org/work/agents/` also holds an `ordo-crew-scratch-*-archive.org` file, remove it too.

17. If a step fails, record the step number, the text of any error in `*Messages*`, and the member's chat buffer.

## What a passing run looks like

The item the lead creates starts `PENDING`, the owner claims it (`ACTIVE`), and the owner closes it `DONE` once `/tmp/ordo-crew-scratch/hello.txt` exists with exactly the word `ordo` (4 bytes, no trailing newline). The queue file `ordo-crew-scratch-<hash>.org` in `~/docs/org/work/agents/` then holds the item with `:STATUS:`, `:COST:` and `:MODEL:` filled, a `claimed by owner@ordo-crew-scratch` log line, the owner's `UNDERSTOOD …` note, and a `done by owner@ordo-crew-scratch: ITEM <id> | DONE | …` line.

The verified run, 2026-12-05: item `c-1205-231350-1300` in `~/docs/org/work/agents/ordo-crew-scratch-e7ebf9.org` went `ACTIVE` → `DONE` with `:STATUS: hello.txt written and byte-verified (4 bytes, exactly 'ordo', no trailing newline)`, `:COST: 0.01` and `:MODEL: openrouter/deepseek/deepseek-v4.1-flash`; `/tmp/ordo-crew-scratch/hello.txt` exists with exactly that content.

## Two frictions a tester will meet

- A member's first crew call needs the client's prefixed tool name. pi exposes the crew tools as `mcp__crew__crew_create`; Claude's client may expose `crew__crew_create` or the bare name. A member that calls a bare `crew_create` gets a "does not exist" error and has to recover; the briefs now tell it to list its tools once before its first crew call. A "does not exist" on the first call is this, not a broken crew.
- A claude member cannot work at all while the Claude account is over its weekly spend limit. The failure arrives as an agent notice in the member's transcript, not as an ordo error, so the crew keeps the item `ACTIVE` and waits. Switch the role to the `pi` backend (step 3), or wait for the limit to reset.

## What this test does not cover

- Recall. Members are not yet told to search ordo.
- A real project profile such as `pearl`. Try that after this test passes.
- Hand-off between two members: the item here is closed `DONE` by its owner. The `crew_handoff` path needs a profile with a check role.
- The pearl gate: `~/docs/org/work/agents/pearl-platform/crew_gate.py` still calls `arc-crew-rpc`, which ordo does not have, so the old step that drove it is gone until the script is ported. It should run `bin/ordo crew-mcp` with `CREW_AGENT` and `CREW_PROJECT` set and write MCP `tools/call` lines to it, the same path a member uses; ordo has no other entry.
- Reverting the switch. There is nothing to revert: the checkout at `~/projects/ordo` is the loaded copy and dotfiles already point the crew directory at `~/docs/org/work/agents/`.

## Verdict

Mark one: pass / fail at step ___.

Note:
