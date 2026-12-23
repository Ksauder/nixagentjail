{ nixpkgs, microvm }:

# One jail: a NixOS MicroVM that runs `command` against the current directory,
# launched from a wrapper command on the host. The host is macOS (vfkit) or
# Linux (qemu with KVM). Set the options; read the result from `package` (and
# `nixos` / `runner` for inspection).
#
# Up to `instances` sessions run at once, one per project directory. Each runs
# in a slot with its own runner (MAC and SSH port) and its own state dir, and
# each project keeps its own disk images, linked into the slot before boot.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config;

  hostPkgs = nixpkgs.legacyPackages.${cfg.hostSystem};
  isDarwin = lib.hasSuffix "-darwin" cfg.hostSystem;

  # secrets file variables travel over SSH under this prefix, since sshd only
  # accepts names fixed at build time; the guest strips it before running
  secretPrefix = "NIXAGENTJAIL_SECRET_";

  slots = lib.range 1 cfg.instances;

  # slot n adds n - 1 to the last octet of `mac`, and to `sshPort`
  slotMac = n:
    let
      octets = lib.splitString ":" cfg.mac;
      last = lib.mod (lib.fromHexString (lib.last octets) + n - 1) 256;
    in
    lib.concatStringsSep ":"
      (lib.init octets ++ [ (lib.toLower (lib.fixedWidthString 2 "0" (lib.toHexString last))) ]);
  slotPort = n: cfg.sshPort + n - 1;

  mkNixos = n: nixpkgs.lib.nixosSystem {
    specialArgs = {
      jail = cfg // { inherit isDarwin secretPrefix; };
      slot = { mac = slotMac n; sshPort = slotPort n; };
    };
    modules = [
      microvm.nixosModules.microvm
      ./guest.nix
      { microvm.vmHostPackages = hostPkgs; }
    ] ++ cfg.guestModules;
  };

  nixos = mkNixos 1;
  runner = nixos.config.microvm.declaredRunner;

  # vfkit's stdio console needs a tty, which a backgrounded VM doesn't have,
  # and microvm.nix offers no way to change it, so log the console to a file.
  # The rest is symlinked: share/microvm/system is the whole guest closure.
  # qemu's stdio console works without a tty, so Linux uses the runner as is.
  sessionRunner = n:
    let slotRunner = if n == 1 then runner else (mkNixos n).config.microvm.declaredRunner;
    in
    if !isDarwin then slotRunner
    else hostPkgs.runCommand "${cfg.name}-runner-${toString n}" { } ''
      mkdir -p $out/bin
      for entry in ${slotRunner}/*; do
        [ "$(basename "$entry")" = bin ] || ln -s "$entry" $out/
      done
      ln -s ${slotRunner}/bin/* $out/bin/
      rm $out/bin/microvm-run
      substitute ${slotRunner}/bin/microvm-run $out/bin/microvm-run \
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

  # volumes with relative paths belong to the project; absolute ones are shared
  projectImages = map (volume: volume.image)
    (lib.filter (volume: !lib.hasPrefix "/" volume.image) nixos.config.microvm.volumes);

  stateDir =
    if cfg.stateDir != null
    then lib.escapeShellArg cfg.stateDir
    else ''"''${XDG_STATE_HOME:-$HOME/.local/state}/nixagentjail/${cfg.name}"'';

  secretsFile =
    if cfg.secretsFile != null
    then lib.escapeShellArg cfg.secretsFile
    else ''"''${XDG_CONFIG_HOME:-$HOME/.config}/nixagentjail/${cfg.name}.secrets"'';

  # vmnet writes MACs to its lease file without leading zeros per octet
  leaseMac = mac: lib.concatMapStringsSep ":"
    (octet:
      let stripped = lib.removePrefix "0" (lib.toLower octet);
      in if stripped == "" then "0" else stripped)
    (lib.splitString ":" mac);

  # Shared by the launchers and `<name>-ctl`. A project is a directory, named
  # by its basename and a hash of its path. A lock is a symlink to its owner's
  # PID, which `ln -s` creates atomically; a lock whose owner is gone is stale.
  common = ''
    state=${stateDir}
    projects=$state/projects

    project_id() {
      local base=''${1##*/}
      base=''${base//[^A-Za-z0-9._-]/_}
      printf '%s-%s\n' "''${base:-root}" "$(printf '%s' "$1" | ${
        if isDarwin then "/usr/bin/shasum -a 256" else "sha256sum"
      } | cut -c1-12)"
    }

    lock_held() {
      local pid
      pid=$(readlink "$1" 2>/dev/null) && kill -0 "$pid" 2>/dev/null
    }

    # clones where the filesystem supports it (APFS, btrfs, XFS), else copies
    clone_image() {
      ${if isDarwin
        then ''/bin/cp -c "$1" "$2" 2>/dev/null || /bin/cp "$1" "$2"''
        else ''cp --reflink=auto --sparse=always "$1" "$2"''}
    }
  '';

  # `cmd` is guest shell code run in /work with the script's arguments
  # appended; when null, the arguments are the command, or with none, the
  # agent user's login shell.
  launcher = { cmd }: ''
    ${common}
    work=$(pwd -P)
    secrets_file=${secretsFile}
    project=$projects/$(project_id "$work")
    mkdir -p "$state/keys" "$state/slots" "$project"
    printf '%s\n' "$work" >"$project/path"

    take_lock() {
      ln -s "$$" "$1" 2>/dev/null && return 0
      lock_held "$1" && return 1
      rm -f "$1"
      ln -s "$$" "$1" 2>/dev/null
    }

    ${if isDarwin then ''
      # macOS Local Network privacy blocks non-Apple binaries (like nixpkgs'
      # ssh) from reaching the vmnet subnet with "No route to host"; Apple's
      # own binaries are exempt
      ssh() { /usr/bin/ssh "$@"; }
    '' else ''
      # qemu forwards this localhost port to the guest's sshd
      ip=127.0.0.1
    ''}

    runners=(${lib.concatMapStringsSep " " (n: "${sessionRunner n}") slots})
    ${if isDarwin
      then "lease_macs=(${lib.concatMapStringsSep " " (n: leaseMac (slotMac n)) slots})"
      else "ssh_ports=(${lib.concatMapStringsSep " " (n: toString (slotPort n)) slots})"}

    use_slot() {
      slot=$1
      slot_dir=$state/slots/$slot
      ssh_opts=(
        -i "$state/keys/id"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR
        ${lib.optionalString (!isDarwin) ''-p "''${ssh_ports[slot - 1]}"''}
        ${lib.concatMapStringsSep " " (var: "-o SendEnv=${var}") cfg.passEnv}
        -o "SendEnv=${secretPrefix}*"
      )
    }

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
      # shellcheck disable=SC2016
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
            if isDarwin then "$slot_dir/vm.log and $slot_dir/console.log" else "$slot_dir/vm.log and $slot_dir/virtiofsd.log"
          }" >&2
          exit 1
        fi
        ${lib.optionalString isDarwin ''
          ip=$(awk -v mac="''${lease_macs[slot - 1]}" '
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

    if ! take_lock "$project/lock"; then
      ${if cmd == null then ''
        # attach to the project's session, which owns the VM and its /work;
        # its slot is known once it has cleared the slot's old vm.pid
        while :; do
          if ! lock_held "$project/lock"; then
            echo "${cfg.name}: the session for $work exited" >&2
            exit 1
          fi
          if slot=$(cat "$project/slot" 2>/dev/null) &&
            vm=$(cat "$state/slots/$slot/vm.pid" 2>/dev/null); then
            break
          fi
          sleep 0.2
        done
        use_slot "$slot"
        wait_for_ssh
        # exec skips the ssh function, so name the binary
        exec ${if isDarwin then "/usr/bin/ssh" else "ssh"} -t "''${ssh_opts[@]}" "agent@$ip" "$remote"
      '' else ''
        echo "${cfg.name}: $work already has a session (pid $(readlink "$project/lock")); use ${cfg.name}-shell to attach" >&2
        exit 1
      ''}
    fi

    vm=
    slot_lock=
    virtiofsd_pids=()
    cleanup() {
      if [ -n "$vm" ]; then
        echo "Shutting down ${cfg.name}..." >&2
        "''${runners[slot - 1]}/bin/microvm-shutdown" >/dev/null 2>&1 &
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
      rm -f "$project/slot" "$project/lock"
      if [ -n "$slot_lock" ]; then rm -f "$slot_lock"; fi
    }
    trap cleanup EXIT

    slot=
    for n in $(seq ${toString cfg.instances}); do
      mkdir -p "$state/slots/$n"
      if take_lock "$state/slots/$n/lock"; then
        slot_lock=$state/slots/$n/lock
        use_slot "$n"
        break
      fi
    done
    if [ -z "$slot" ]; then
      echo "${cfg.name}: all ${toString cfg.instances} instances are in use; see ${cfg.name}-ctl list" >&2
      exit 1
    fi
    cd "$slot_dir"
    rm -f vm.pid
    echo "$slot" >"$project/slot"

    if [ ! -f "$state/keys/id" ]; then
      ssh-keygen -q -t ed25519 -N "" -C ${lib.escapeShellArg cfg.name} -f "$state/keys/id"
    fi
    mkdir -p hostkeys
    cp "$state/keys/id.pub" hostkeys/authorized_keys

    ln -sfn "$work" workspace
    # the runner creates missing images through these links, in the project
    if [ ! -e "$project/var.img" ] && [ -f "$state/template/var.img" ]; then
      clone_image "$state/template/var.img" "$project/var.img"
    fi
    for image in ${lib.escapeShellArgs projectImages}; do
      ln -sfn "$project/$image" "$image"
    done

    ${lib.optionalString (virtiofsShares != [ ]) ''
      : >virtiofsd.log
      ${startVirtiofsd}
      for sock in ${virtiofsSockets}; do
        until [ -S "$sock" ]; do
          for pid in "''${virtiofsd_pids[@]}"; do
            if ! kill -0 "$pid" 2>/dev/null; then
              echo "${cfg.name}: virtiofsd exited, see $slot_dir/virtiofsd.log" >&2
              exit 1
            fi
          done
          sleep 0.1
        done
      done
    ''}

    "''${runners[slot - 1]}/bin/microvm-run" </dev/null >vm.log 2>&1 &
    vm=$!
    echo "$vm" >vm.pid

    wait_for_ssh
    ssh -t "''${ssh_opts[@]}" "agent@$ip" "$remote"
  '';

  ctl = ''
    ${common}
    usage() {
      cat <<EOF
    usage: ${cfg.name}-ctl list
           ${cfg.name}-ctl rm [DIR | ID]
           ${cfg.name}-ctl save-template [DIR | ID]

    list           projects with disk images, and which are running
    rm             delete a project's disk images (default: the current directory)
    save-template  make a project's /var the starting point for new projects,
                   e.g. one you've only logged in from
    EOF
    }

    # a directory, or the ID `list` shows for one, possibly since deleted
    resolve() {
      local target=''${1:-.}
      if dir=$(cd -- "$target" 2>/dev/null && pwd -P); then
        project=$projects/$(project_id "$dir")
      elif [[ $target != */* && $target != . && $target != .. ]] && [ -d "$projects/$target" ]; then
        project=$projects/$target
      else
        echo "${cfg.name}-ctl: no directory or project $target" >&2
        exit 1
      fi
      if [ ! -d "$project" ]; then
        echo "${cfg.name}-ctl: no project for $target" >&2
        exit 1
      fi
      if lock_held "$project/lock"; then
        echo "${cfg.name}-ctl: $(cat "$project/path") has a running session" >&2
        exit 1
      fi
    }

    case ''${1:-} in
      list)
        printf '%-32s %-10s %6s  %s\n' ID STATUS DISK PATH
        for project in "$projects"/*/; do
          [ -d "$project" ] || continue
          project=''${project%/}
          status=stopped
          if lock_held "$project/lock"; then
            status="slot $(cat "$project/slot" 2>/dev/null || echo ?)"
          fi
          printf '%-32s %-10s %6s  %s\n' "''${project##*/}" "$status" \
            "$(du -sh "$project" | cut -f1)" "$(cat "$project/path" 2>/dev/null)"
        done
        ;;
      rm)
        resolve "''${2:-}"
        rm -rf -- "$project"
        ;;
      save-template)
        resolve "''${2:-}"
        if [ ! -f "$project/var.img" ]; then
          echo "${cfg.name}-ctl: $(cat "$project/path") has no var.img yet" >&2
          exit 1
        fi
        mkdir -p "$state/template"
        rm -f "$state/template/var.img"
        clone_image "$project/var.img" "$state/template/var.img"
        ;;
      -h | --help | help) usage ;;
      *) usage >&2; exit 1 ;;
    esac
  '';

  mkLauncher = name: text: hostPkgs.writeShellApplication {
    inherit name text;
    runtimeInputs = [ hostPkgs.gawk ]
      # macOS ships ssh, ssh-keygen, cp, du and readlink
      ++ lib.optionals (!isDarwin) [ hostPkgs.coreutils hostPkgs.openssh ];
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

    instances = mkOption {
      type = types.ints.between 1 64;
      default = 4;
      description = ''
        How many sessions can run at once, each for a different project
        directory. Each slot gets its own MAC and SSH port, and each running
        VM takes `mem` MiB.
      '';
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
      description = ''
        MAC address of the first slot's guest NIC; slot n adds n - 1 to the
        last octet. On macOS it finds the guest's DHCP lease, so the slots'
        MACs must not overlap with another jail's.
      '';
    };

    sshPort = mkOption {
      type = types.port;
      default = 20000 + lib.mod (lib.fromHexString (builtins.substring 0 6 nameHash)) 10000;
      defaultText = "20000-29999, derived from name";
      description = ''
        Linux only: localhost port qemu forwards to the first slot's sshd;
        slot n uses sshPort + n - 1. The ports must be free and not overlap
        with another jail's.
      '';
    };

    package = mkOption {
      type = types.package;
      readOnly = true;
      description = "The launchers: `<name>` runs `command`, `<name>-shell` opens a shell, `<name>-ctl` manages projects.";
    };

    nixos = mkOption {
      type = types.raw;
      readOnly = true;
      description = "The guest's evaluated NixOS system (the first slot's).";
    };

    runner = mkOption {
      type = types.package;
      readOnly = true;
      description = "The first slot's unmodified microvm.nix runner.";
    };
  };

  config = {
    inherit nixos runner;
    package = hostPkgs.symlinkJoin {
      name = cfg.name;
      paths = [
        (mkLauncher cfg.name (launcher { cmd = cfg.command; }))
        (mkLauncher "${cfg.name}-shell" (launcher { cmd = null; }))
        (mkLauncher "${cfg.name}-ctl" ctl)
      ];
      meta.mainProgram = cfg.name;
    };
  };
}
