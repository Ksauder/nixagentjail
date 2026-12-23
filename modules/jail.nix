{ nixpkgs, microvm }:

# One jail: a NixOS MicroVM that runs `command` against the current directory,
# launched from a wrapper command on the host. The host is macOS (vfkit) or
# Linux (qemu with KVM). Set the options; read the result from `package` (and
# `nixos` / `runner` for inspection).
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config;

  hostPkgs = nixpkgs.legacyPackages.${cfg.hostSystem};
  isDarwin = lib.hasSuffix "-darwin" cfg.hostSystem;

  # secrets file variables travel over SSH under this prefix, since sshd only
  # accepts names fixed at build time; the guest strips it before running
  secretPrefix = "NIXAGENTJAIL_SECRET_";

  nixos = nixpkgs.lib.nixosSystem {
    specialArgs.jail = cfg // { inherit isDarwin secretPrefix; };
    modules = [
      microvm.nixosModules.microvm
      ./guest.nix
      { microvm.vmHostPackages = hostPkgs; }
    ] ++ cfg.guestModules;
  };

  runner = nixos.config.microvm.declaredRunner;

  # vfkit's stdio console needs a tty, which a backgrounded VM doesn't have,
  # and microvm.nix offers no way to change it, so log the console to a file.
  # The rest is symlinked: share/microvm/system is the whole guest closure.
  # qemu's stdio console works without a tty, so Linux uses the runner as is.
  sessionRunner =
    if !isDarwin then runner
    else hostPkgs.runCommand "${cfg.name}-runner" { } ''
      mkdir -p $out/bin
      for entry in ${runner}/*; do
        [ "$(basename "$entry")" = bin ] || ln -s "$entry" $out/
      done
      ln -s ${runner}/bin/* $out/bin/
      rm $out/bin/microvm-run
      substitute ${runner}/bin/microvm-run $out/bin/microvm-run \
        --replace-fail virtio-serial,stdio virtio-serial,logFilePath=console.log
      chmod +x $out/bin/microvm-run
    '';

  # On Linux, qemu reaches virtiofs shares through one virtiofsd per share.
  # microvm.nix's own virtiofsd-run expects to start as root, so the launcher
  # runs them itself, as the invoking user.
  virtiofsShares = lib.optionals (!isDarwin)
    (lib.filter (share: share.proto == "virtiofs") nixos.config.microvm.shares);
  virtiofsd = lib.getExe hostPkgs.virtiofsd;

  # Unprivileged, virtiofsd can't build its namespace sandbox or switch
  # credentials, so it serves every file as the invoking user. Without the
  # sandbox it opens the shared dir without following symlinks, so sources
  # like `workspace` are resolved first.
  startVirtiofsd = lib.concatMapStrings (share: ''
    rm -f ${lib.escapeShellArg share.socket}
    ${lib.escapeShellArgs ([
      virtiofsd
      "--socket-path=${share.socket}"
      "--sandbox=none"
      "--cache=${share.cache}"
    ] ++ lib.optional share.readOnly "--readonly")} \
      --shared-dir="$(realpath -- ${lib.escapeShellArg share.source})" </dev/null >>virtiofsd.log 2>&1 &
    virtiofsd_pids+=("$!")
  '') virtiofsShares;

  virtiofsSockets = lib.concatMapStringsSep " " (share: lib.escapeShellArg share.socket) virtiofsShares;

  stateDir =
    if cfg.stateDir != null
    then lib.escapeShellArg cfg.stateDir
    else ''"''${XDG_STATE_HOME:-$HOME/.local/state}/nixagentjail/${cfg.name}"'';

  secretsFile =
    if cfg.secretsFile != null
    then lib.escapeShellArg cfg.secretsFile
    else ''"''${XDG_CONFIG_HOME:-$HOME/.config}/nixagentjail/${cfg.name}.secrets"'';

  # vmnet writes MACs to its lease file without leading zeros per octet
  leaseMac = lib.concatMapStringsSep ":"
    (octet:
      let stripped = lib.removePrefix "0" (lib.toLower octet);
      in if stripped == "" then "0" else stripped)
    (lib.splitString ":" cfg.mac);

  # `cmd` is guest shell code run in /work with the script's arguments
  # appended; when null, the arguments are the command, or with none, the
  # agent user's login shell.
  launcher = { cmd }: ''
    work=$PWD
    state=${stateDir}
    secrets_file=${secretsFile}
    mkdir -p "$state/keys" "$state/hostkeys"
    cd "$state"

    ${if isDarwin then ''
      # macOS Local Network privacy blocks non-Apple binaries (like nixpkgs'
      # ssh) from reaching the vmnet subnet with "No route to host"; Apple's
      # own binaries are exempt
      ssh() { /usr/bin/ssh "$@"; }
    '' else ''
      # qemu forwards this localhost port to the guest's sshd
      ip=127.0.0.1
    ''}

    ssh_opts=(
      -i keys/id
      -o StrictHostKeyChecking=no
      -o UserKnownHostsFile=/dev/null
      -o LogLevel=ERROR
      ${lib.optionalString (!isDarwin) "-p ${toString cfg.sshPort}"}
      ${lib.concatMapStringsSep " " (var: "-o SendEnv=${var}") cfg.passEnv}
      -o "SendEnv=${secretPrefix}*"
    )

    # KEY=value lines, read as data rather than sourced; a variable already
    # set on the host wins, so a single run can override the file
    if [ -f "$secrets_file" ]; then
      lineno=0
      while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line=''${line%$'\r'}
        line=''${line#"''${line%%[![:space:]]*}"}
        case $line in "" | "#"*) continue ;; esac
        line=''${line#export }
        key=''${line%%=*}
        if [ "$key" = "$line" ] || ! [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
          echo "${cfg.name}: $secrets_file:$lineno: expected KEY=value" >&2
          exit 1
        fi
        value=''${line#*=}
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then
          value=''${BASH_REMATCH[1]}
        fi
        # printenv only sees the exported environment, not the launcher's own variables
        if host_value=$(printenv "$key"); then value=$host_value; fi
        export "${secretPrefix}$key=$value"
      done <"$secrets_file"
    fi

    ${if cmd == null then ''
      # shellcheck disable=SC2016
      remote='eval "$(nixagentjail-env)" && cd /work && exec "$SHELL" -l'
      if [ $# -gt 0 ]; then remote='eval "$(nixagentjail-env)" && cd /work && exec'; fi
    '' else ''
      # cmd is guest shell code, expanded there
      # shellcheck disable=SC2016
      remote=${lib.escapeShellArg ''eval "$(nixagentjail-env)" && cd /work && exec ${cmd}''}
    ''}
    for arg in "$@"; do
      remote+=" $(printf '%q' "$arg")"
    done

    wait_for_ssh() {
      echo "Waiting for ssh..." >&2
      while :; do
        if ! kill -0 "$vm" 2>/dev/null; then
          echo "${cfg.name}: VM exited, see ${
            if isDarwin then "$state/vm.log and $state/console.log" else "$state/vm.log and $state/virtiofsd.log"
          }" >&2
          exit 1
        fi
        ${lib.optionalString isDarwin ''
          ip=$(awk -v mac=${leaseMac} '
            /ip_address=/ { sub(/.*ip_address=/, ""); ip = $1 }
            /hw_address=/ { sub(/.*hw_address=1,/, ""); if ($0 == mac) { print ip; exit } }
          ' /var/db/dhcpd_leases 2>/dev/null || true)
        ''}
        # slirp accepts the TCP connection at once, so on Linux the timeout
        # covers the SSH banner, which a booting guest can take a while to send
        if [ -n "''${ip:-}" ] &&
          ssh "''${ssh_opts[@]}" -o ConnectTimeout=${if isDarwin then "1" else "10"} -o BatchMode=yes "agent@$ip" true >/dev/null 2>&1; then
          return 0
        fi
        sleep 0.5
      done
    }

    # check the command name too, in case a stale pid was reused
    if [ -f vm.pid ] && vm=$(cat vm.pid) &&
      ps -p "$vm" -o comm= 2>/dev/null | grep -q ${if isDarwin then "vfkit" else "qemu"}; then
      ${if cmd == null then ''
        # attach to the running session; it owns the VM and its /work
        wait_for_ssh
        exec ssh -t "''${ssh_opts[@]}" "agent@$ip" "$remote"
      '' else ''
        echo "${cfg.name}: already running (pid $vm); use ${cfg.name}-shell to attach" >&2
        exit 1
      ''}
    fi

    ln -sfn "$work" workspace
    if [ ! -f keys/id ]; then
      ssh-keygen -q -t ed25519 -N "" -C ${lib.escapeShellArg cfg.name} -f keys/id
    fi
    cp keys/id.pub hostkeys/authorized_keys

    vm=
    virtiofsd_pids=()
    cleanup() {
      if [ -n "$vm" ]; then
        echo "Shutting down ${cfg.name}..." >&2
        ${sessionRunner}/bin/microvm-shutdown >/dev/null 2>&1 &
        shutdown=$!
        for _ in $(seq 20); do
          kill -0 "$vm" 2>/dev/null || break
          sleep 0.5
        done
        kill "$vm" "$shutdown" 2>/dev/null || true
        rm -f vm.pid
      fi
      if [ ''${#virtiofsd_pids[@]} -gt 0 ]; then
        kill "''${virtiofsd_pids[@]}" 2>/dev/null || true
      fi
    }
    trap cleanup EXIT

    ${lib.optionalString (virtiofsShares != [ ]) ''
      : >virtiofsd.log
      ${startVirtiofsd}
      for sock in ${virtiofsSockets}; do
        until [ -S "$sock" ]; do
          for pid in "''${virtiofsd_pids[@]}"; do
            if ! kill -0 "$pid" 2>/dev/null; then
              echo "${cfg.name}: virtiofsd exited, see $state/virtiofsd.log" >&2
              exit 1
            fi
          done
          sleep 0.1
        done
      done
    ''}

    ${sessionRunner}/bin/microvm-run </dev/null >vm.log 2>&1 &
    vm=$!
    echo "$vm" >vm.pid

    wait_for_ssh
    ssh -t "''${ssh_opts[@]}" "agent@$ip" "$remote"
  '';

  mkLauncher = name: cmd: hostPkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ hostPkgs.gawk ]
      # macOS ships ssh, ssh-keygen and ps
      ++ lib.optionals (!isDarwin) [ hostPkgs.coreutils hostPkgs.openssh hostPkgs.procps ];
    text = launcher { inherit cmd; };
  };

  nameHash = builtins.hashString "sha256" cfg.name;
in
{
  options = {
    name = mkOption {
      type = types.str;
      example = "runclaude";
      description = "Name of the launcher command, the guest hostname and the state directory.";
    };

    command = mkOption {
      type = types.str;
      example = "claude";
      description = ''
        Guest shell command run in /work as the `agent` user. The launcher's
        arguments are appended, so `runclaude --resume` runs `claude --resume`.
      '';
    };

    hostSystem = mkOption {
      type = types.enum [ "aarch64-darwin" "aarch64-linux" "x86_64-linux" ];
      example = "aarch64-darwin";
      description = "System the launcher and hypervisor run on: vfkit on macOS, qemu on Linux.";
    };

    guestSystem = mkOption {
      type = types.str;
      default = builtins.replaceStrings [ "darwin" ] [ "linux" ] cfg.hostSystem;
      defaultText = "hostSystem, with darwin replaced by linux";
      description = "System of the NixOS guest. Must match the host CPU architecture.";
    };

    vcpu = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Number of virtual CPUs.";
    };

    mem = mkOption {
      type = types.ints.positive;
      # qemu's microvm machine hangs with exactly 2048
      default = 3072;
      description = "Memory in MiB.";
    };

    varSize = mkOption {
      type = types.ints.positive;
      default = 2048;
      description = "Size in MiB of the persistent /var volume, which holds the agent's home.";
    };

    passEnv = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "ANTHROPIC_API_KEY" ];
      description = "Host environment variables forwarded into the session over SSH, when set.";
    };

    env = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = { CLAUDE_CODE_DISABLE_TELEMETRY = "1"; };
      description = ''
        Environment variables set in every session. They're built into the
        guest, so they land in the world-readable Nix store: put secrets in
        `secretsFile` instead, which overrides these.
      '';
    };

    secretsFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/home/me/.secrets/runclaude.secrets";
      description = ''
        Host file of `KEY=value` lines set as environment variables in the
        session, e.g. an agent's subscription token. It's read on each launch,
        so its values never enter the Nix store; a missing file is skipped.
        Defaults to $XDG_CONFIG_HOME/nixagentjail/<name>.secrets at runtime.
      '';
    };

    uid = mkOption {
      type = types.ints.positive;
      default = if isDarwin then 501 else 1000;
      defaultText = "501 on macOS, 1000 on Linux";
      description = "UID of the guest `agent` user. Match your host UID (`id -u`) so /work is writable.";
    };

    shares = mkOption {
      type = types.listOf types.attrs;
      default = [ ];
      example = [ { tag = "notes"; source = "/home/me/notes"; mountPoint = "/notes"; } ];
      description = ''
        Extra host directories to share in, in microvm.shares format
        (proto defaults to virtiofs). The agent can write to them unless
        `readOnly = true`.
      '';
    };

    guestModules = mkOption {
      type = types.listOf types.deferredModule;
      default = [ ];
      description = "Extra NixOS modules for the guest, e.g. to install tools.";
    };

    stateDir = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Host directory for the jail's disk images, SSH key, sockets and logs.
        Defaults to $XDG_STATE_HOME/nixagentjail/<name> at runtime.
      '';
    };

    mac = mkOption {
      type = types.str;
      default = "02:" + lib.concatMapStringsSep ":" (i: builtins.substring (i * 2) 2 nameHash) (lib.range 0 4);
      defaultText = "locally administered MAC derived from name";
      description = "MAC address of the guest NIC. On macOS it finds the guest's DHCP lease, so it must be unique per jail.";
    };

    sshPort = mkOption {
      type = types.port;
      default = 20000 + lib.mod (lib.fromHexString (builtins.substring 0 6 nameHash)) 10000;
      defaultText = "20000-29999, derived from name";
      description = "Linux only: localhost port qemu forwards to the guest's sshd. Must be free and unique per jail.";
    };

    package = mkOption {
      type = types.package;
      readOnly = true;
      description = "The launchers: `<name>` runs `command`, `<name>-shell` opens a shell.";
    };

    nixos = mkOption {
      type = types.raw;
      readOnly = true;
      description = "The guest's evaluated NixOS system.";
    };

    runner = mkOption {
      type = types.package;
      readOnly = true;
      description = "The unmodified microvm.nix runner.";
    };
  };

  config = {
    inherit nixos runner;
    package = hostPkgs.symlinkJoin {
      name = cfg.name;
      paths = [
        (mkLauncher cfg.name cfg.command)
        (mkLauncher "${cfg.name}-shell" null)
      ];
      meta.mainProgram = cfg.name;
    };
  };
}
