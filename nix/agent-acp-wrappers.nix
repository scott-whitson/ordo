# The ACP adapter's runtime, split out from the Home Manager module so
# agent-acp-check.nix can build and RUN these with nothing but pkgs. A check
# that cannot execute the script it guards only guards its existence.
#
# The payloads are imperative on purpose: Nix supplies node and these
# wrappers, and npm supplies the adapter. claude-agent-acp releases often,
# and a pinned npmDepsHash would silently hold back Claude Code features
# behind a hash nobody remembers to bump.
{ pkgs }:
let
  # The escaping here -- `''${' for a literal `${', node by store path -- is
  # the kind of detail that drifts when it is copied, and the difference is
  # invisible until a daemon cannot start an agent.
  mkAcpAdapter =
    { command # the binary name Emacs resolves with `executable-find'
    , updateCommand # the companion that installs/refreshes the payload
    , package # the npm package
    , stateName # directory under XDG_DATA_HOME holding the payload
    , entry # the JS entry point, relative to the npm prefix
    }:
    let
      # ''${HOME:-}, not $HOME: `set -u' would otherwise abort on "unbound
      # variable" before the friendly message ever runs, in exactly the
      # stripped environment (a systemd unit with no HOME) where that message
      # is the only clue anyone gets.
      stateExpr = ''"''${XDG_DATA_HOME:-''${HOME:-}/.local/share}/${stateName}"'';
    in
    {
      adapter = pkgs.writeShellScriptBin command ''
        set -eu
        state=${stateExpr}
        entry="$state/${entry}"
        if [ ! -f "$entry" ]; then
          echo "${command}: adapter payload is not installed at $entry" >&2
          echo "Run: ${updateCommand}" >&2
          exit 127
        fi
        # An agent and everything it starts (test workers, builds) go first
        # when the kernel runs out of memory, ahead of the Emacs that hosts
        # every session. Raising the score needs no privilege.
        echo 1000 >/proc/self/oom_score_adj 2>/dev/null || :
        # The adapter runs the Claude Code bundled in its npm payload, and
        # that copy decides which models a session is offered: a new model
        # stays "disabled, update to 2.1.N+" until an adapter release bumps
        # it. The user's own CLI updates itself, so run it when there is
        # one. Without it, or with CLAUDE_CODE_EXECUTABLE already set, the
        # adapter's own choice stands.
        if [ -z "''${CLAUDE_CODE_EXECUTABLE:-}" ] && [ -x "''${HOME:-}/.local/bin/claude" ]; then
          export CLAUDE_CODE_EXECUTABLE="$HOME/.local/bin/claude"
        fi
        # node by store path, never the payload's own env-shebang: see
        # agent-acp-check.nix for why this is the whole point.
        exec ${pkgs.nodejs}/bin/node "$entry" "$@"
      '';

      updater = pkgs.writeShellScriptBin updateCommand ''
        set -eu
        state=${stateExpr}
        mkdir -p "$state"
        echo "Installing ${package} into $state" >&2
        ${pkgs.nodejs}/bin/npm install --global --prefix "$state" ${package}
      '';
    };

  claude = mkAcpAdapter {
    command = "claude-agent-acp";
    updateCommand = "claude-acp-update";
    package = "@agentclientprotocol/claude-agent-acp";
    stateName = "claude-agent-acp";
    entry = "lib/node_modules/@agentclientprotocol/claude-agent-acp/dist/index.js";
  };
in
{
  inherit (claude) adapter updater;
}
