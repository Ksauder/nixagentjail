{ nixpkgs, microvm }:

# Takes a settings attrset (see ./options.nix) and returns the guest's NixOS
# configuration, the raw microvm runner, and a wrapper command.
settings:
let
  inherit (nixpkgs) lib;

  cfg = (lib.evalModules { modules = [ ./options.nix settings ]; }).config;

  hostPkgs = nixpkgs.legacyPackages.${cfg.hostSystem};

  nixos = lib.nixosSystem {
    modules = [
      microvm.nixosModules.microvm
      {
        nixpkgs.hostPlatform = cfg.guestSystem;
        microvm.vmHostPackages = hostPkgs;

        networking.hostName = cfg.name;
        users.users.root.password = "";

        microvm = {
          inherit (cfg) hypervisor vcpu mem;
          socket = "control.socket";
          volumes = [ {
            mountPoint = "/var";
            image = "var.img";
            size = cfg.varSize;
          } ];
          # the host store holds the guest closure, since building the runner pulls it in
          shares = [ {
            proto = "virtiofs";
            tag = "ro-store";
            source = "/nix/store";
            mountPoint = "/nix/.ro-store";
          } ] ++ map (share: { proto = "virtiofs"; } // share) cfg.shares;
        };
      }
    ] ++ cfg.modules;
  };

  runner = nixos.config.microvm.declaredRunner;

  package = hostPkgs.writeShellApplication {
    name = cfg.name;
    text = ''
      # var.img and control.socket are created relative to cwd
      state=${if cfg.stateDir != null
        then lib.escapeShellArg cfg.stateDir
        else ''"''${XDG_STATE_HOME:-$HOME/.local/state}/microvm/${cfg.name}"''}
      mkdir -p "$state"
      cd "$state"
      case "''${1:-run}" in
        run)  exec ${runner}/bin/microvm-run ;;
        stop) exec ${runner}/bin/microvm-shutdown ;;
        *)    echo "usage: ${cfg.name} [run|stop]" >&2; exit 1 ;;
      esac
    '';
  };
in
{
  inherit nixos runner package;
}
