{ jailModule }:
{ config, lib, pkgs, ... }:
{
  options.programs.nixagentjail.jails = lib.mkOption {
    # shorthandOnlyDefinesConfig = false lets entries use `imports` (e.g. presets)
    type = lib.types.attrsOf (lib.types.submoduleWith {
      shorthandOnlyDefinesConfig = false;
      modules = [
        jailModule
        ({ name, ... }: {
          name = lib.mkDefault name;
          hostSystem = lib.mkDefault pkgs.stdenv.hostPlatform.system;
        })
      ];
    });
    default = { };
    description = "Agent jails to install as launcher commands, keyed by command name.";
  };

  config.home.packages =
    lib.mapAttrsToList (_: jail: jail.package) config.programs.nixagentjail.jails;
}
