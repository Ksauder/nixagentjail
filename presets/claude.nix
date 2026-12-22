# Jail preset for Claude Code: import it from mkJail or a Home Manager jail entry.
{ lib, ... }:
{
  command = lib.mkDefault "claude";
  mem = lib.mkDefault 4096;
  varSize = lib.mkDefault 4096;
  passEnv = [ "CLAUDE_CODE_OAUTH_TOKEN" "ANTHROPIC_API_KEY" ];
  guestModules = [ ({ lib, pkgs, ... }: {
    nixpkgs.config.allowUnfreePredicate = pkg: lib.getName pkg == "claude-code";
    environment.systemPackages = [ pkgs.claude-code pkgs.git ];
    # the store is read-only in the guest, so updates come from rebuilding the jail
    environment.variables.DISABLE_AUTOUPDATER = "1";

    programs.zsh.enable = true;
    users.users.agent.shell = pkgs.zsh;
    # without a ~/.zshrc, zsh runs its interactive newuser wizard
    systemd.tmpfiles.rules = [ "f /var/lib/agent/.zshrc 0644 agent users -" ];

    # an overlay on the host's read-only store, so the agent can build in the
    # guest without reaching the host's nix-daemon; build output lands in its
    # own disk image instead of RAM
    microvm.writableStoreOverlay = "/nix/.rw-store";
    microvm.volumes = [ {
      mountPoint = "/nix/.rw-store";
      image = "nix-store.img";
      size = 8192;
    } ];
    nix.settings.experimental-features = [ "nix-command" "flakes" ];
  }) ];
}
