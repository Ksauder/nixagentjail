# The jail's NixOS guest. `jail` is the evaluated jail module (./jail.nix),
# plus `isDarwin` and `secretPrefix`. Shares are baked into the runner, so their
# sources are fixed names in the state dir that the launcher fills in before boot.
{ config, jail, lib, pkgs, ... }:
{
  nixpkgs.hostPlatform = jail.guestSystem;
  networking.hostName = jail.name;
  # /var persists across rebuilds, so pin the state version it was created with
  system.stateVersion = lib.mkDefault "26.05";

  microvm = {
    hypervisor = if jail.isDarwin then "vfkit" else "qemu";
    inherit (jail) vcpu mem;
    socket = "control.socket";

    # vfkit: vmnet NAT, found through its DHCP lease.
    # qemu: SLIRP user networking, which needs no host privileges; sshd is
    # reached through a port forwarded on the host's loopback only.
    interfaces = [ {
      type = "user";
      id = "net0";
      inherit (jail) mac;
    } ];
    forwardPorts = lib.mkIf (!jail.isDarwin) [ {
      from = "host";
      host = { address = "127.0.0.1"; port = jail.sshPort; };
      guest.port = 22;
    } ];

    volumes = [ {
      mountPoint = "/var";
      image = "var.img";
      size = jail.varSize;
    } ];

    shares = [
      # the host store holds the guest closure, since building the runner pulls it in
      {
        proto = "virtiofs";
        tag = "ro-store";
        source = "/nix/store";
        mountPoint = "/nix/.ro-store";
        readOnly = true;
      }
      {
        proto = "virtiofs";
        tag = "work";
        source = "workspace";
        mountPoint = "/work";
      }
      {
        proto = "virtiofs";
        tag = "hostkeys";
        source = "hostkeys";
        mountPoint = "/mnt/hostkeys";
        readOnly = true;
      }
    ] ++ map (share: { proto = "virtiofs"; } // share) jail.shares;
  };

  # vfkit ignores readOnly, so enforce it in the guest as well
  fileSystems = lib.listToAttrs (map
    (share: lib.nameValuePair share.mountPoint { options = [ "ro" ]; })
    (lib.filter (share: share.readOnly) config.microvm.shares));

  # networkd sends a DUID client id by default, which vmnet records in its
  # lease file instead of the MAC the launcher searches for
  systemd.network.networks."10-net0" = {
    matchConfig.MACAddress = jail.mac;
    networkConfig.DHCP = "ipv4";
    dhcpV4Config.ClientIdentifier = "mac";
  };

  environment.enableAllTerminfo = true;

  # prints shell code that sets `env`, then renames the launcher's secrets file
  # variables to their real names; sessions eval it, so values never appear
  # in argv, and every login shell gets the same variables
  environment.systemPackages = [ (pkgs.writeShellApplication {
    name = "nixagentjail-env";
    text = ''
      printf '%s' ${lib.escapeShellArg (lib.concatStrings (lib.mapAttrsToList (var: value:
        lib.throwIfNot (builtins.match "[A-Za-z_][A-Za-z0-9_]*" var != null)
          "nixagentjail: env: `${var}` is not a valid environment variable name"
          "export ${var}=${lib.escapeShellArg value}\n") jail.env))}
      q="'"
      for var in $(compgen -e -X '!${jail.secretPrefix}*'); do
        value=''${!var}
        value=''${value//$q/$q\\$q$q}
        printf 'unset %s; export %s=%s\n' "$var" "''${var#${jail.secretPrefix}}" "$q$value$q"
      done
    '';
  }) ];

  services.openssh = {
    enable = true;
    authorizedKeysFiles = [ "/mnt/hostkeys/authorized_keys" ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # virtiofs files carry the host owner, which fails sshd's ownership checks if uid differs
      StrictModes = false;
      AcceptEnv = jail.passEnv ++ [ "${jail.secretPrefix}*" ];
    };
  };

  # isNormalUser forbids uids below 1000, but macOS hands out 501+
  users.users.agent = {
    isSystemUser = true;
    inherit (jail) uid;
    group = "users";
    useDefaultShell = true;
    createHome = true;
    # /var is the persistent volume, so logins and caches survive restarts
    home = "/var/lib/agent";
  };
}
