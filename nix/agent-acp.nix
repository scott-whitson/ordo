# The ACP adapter ordo drives to reach Claude Code, as a Home Manager module.
#
# ordo has no flake, so a consumer imports this file from its pinned ordo
# source: `imports = [ "${ordoSrc}/nix/agent-acp.nix" ];'.
#
# It has no options. These are two small scripts, and the adapter refuses to
# run without its payload and names the fix, so a host with no Claude
# subscription loses an agent rather than failing to build.
{ pkgs, ... }:
let
  wrappers = import ./agent-acp-wrappers.nix { inherit pkgs; };
in
{
  home.packages = [
    wrappers.adapter
    wrappers.updater
  ];
}
