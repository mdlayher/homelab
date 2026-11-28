# Development containers and microvms on the restricted dev0 VLAN, bridged
# via br-dev0 (see networking.nix). They can reach the internet and each
# other, but not the rest of the LAN.
#
# Containers share the host kernel and are the default; a microvm carries its
# own kernel for work the host kernel cannot do (out-of-tree modules), at the
# cost of a restart on every host switch which changes it.
#
# Each container has a dev0 entry in nixos/inventory/ for its static lease and
# DNS record; the veth MAC is read from the container after its first start,
# while a microvm's MAC is fixed here and copied into the inventory.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:

let
  inventory = config.homelab.inventory;
  dev0 = inventory.interfaces.dev0;

  # The user inside the containers. The host's admin account provides its SSH
  # key and password hash.
  user = "mdlayher";
  home = "/home/${user}";
  src = "${home}/src";
  hostUser = config.users.users.${config.homelab.user};

  # The host's decrypted password hash, shared into each container so sudo
  # works with the same password.
  passwordHash = "/run/host-secrets/password_hash";

  # A dedicated non-FIDO SSH keypair for linuxdev, so agents there can reach
  # dev0 neighbors unattended: the VLAN is restricted and its posture is
  # effectively open between its own hosts. The private key is a sops secret
  # bind mounted into linuxdev only; every dev0 container accepts the public
  # key below.
  devSSHKey = "/run/host-secrets/dev_ssh_key";
  devSSHPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIF9vB/Zp10y3S5plND/mb+eVzXe6/XCi1ysB2QApOiU9 linuxdev dev0";

  # The secrets gate for linuxdev. A dedicated user holds the credentials
  # the admin uses from the container: an age identity that is a recipient
  # of the repository's sops files, and API tokens encrypted to it under
  # secrets/. Agents share the admin's uid, so the credentials live in a
  # uid of their own, reachable only through sudo -u, which pam_rssh gates
  # with a YubiKey touch on every invocation (no sudo cache; see common.nix).
  # Reads work by path: the gate user is in the users group and the admin's
  # home is group-readable in this container alone; writes need the group
  # write bit, which the admin's half grants for the duration of an edit.
  gateUser = "sops-gate";
  gateState = "/var/lib/${gateUser}";
  gateKey = "${gateState}/keys.txt";

  # The gated half, run as the gate user; its store path is the only
  # command the sudo rule permits. Plaintext (sops's editor temp file, the
  # tofu plan, the environment carrying a token) exists only in this uid.
  sopsGateRun = pkgs.writeShellApplication {
    name = "sops-gate-run";
    runtimeInputs = with pkgs; [
      age
      awscli2
      coreutils
      nano
      opentofu
      sops
      wireguard-tools
      config.nix.package
    ];
    text = ''
      # Verbs:
      #   decrypt <file>                    print a sops file's plaintext
      #   edit <file>                       edit a sops file in place with nano
      #   updatekeys <file>                 re-encrypt to the recipients .sops.yaml names
      #   keygen-wg <file> <key>            generate a WireGuard key into the file, print its public half
      #   keygen-nix <file> <key> <name>    generate a Nix signing key into the file, print its public half
      #   exec-env <secrets> -- <cmd...>    run cmd with the file's values in its environment
      #   tofu-plan <module>                init and plan terraform/<module>
      #   tofu-import <module> <addr> <id>  adopt an existing object into the state
      #   tofu-apply <module>               init, plan, confirm on the tty, apply
      export SOPS_AGE_KEY_FILE=${gateKey}

      usage() {
        echo "usage: sops-gate {decrypt|edit|updatekeys|check} <file> | keygen-wg <file> <key> | keygen-nix <file> <key> <name> | exec-env <secrets> -- <cmd...> | {tofu-plan|tofu-apply} <module> | tofu-import <module> <address> <id>" >&2
        exit 2
      }

      # The keygen verbs mint a private key that no human handles: generated
      # here, written straight into the encrypted file, and only its public
      # half printed, which is the half other configuration names. The key
      # is addressed the way sops-nix names it, interconnect/wireguard_key
      # becoming ["interconnect"]["wireguard_key"]. Each refuses to
      # overwrite: a key already in the file is probably in use.
      new_key_index() {
        local file=$1 key=$2 index="" part
        while IFS= read -r part; do
          index+="[\"$part\"]"
        done < <(tr '/' '\n' <<<"$key")

        if sops decrypt --extract "$index" "$file" >/dev/null 2>&1; then
          echo "sops-gate: $file already holds $key" >&2
          return 1
        fi
        echo "$index"
      }

      keygen_wg() {
        local index priv
        index=$(new_key_index "$1" "$2") || exit 1
        priv=$(wg genkey)
        sops set "$1" "$index" "\"$priv\""
        wg pubkey <<<"$priv"
      }

      # A binary cache's signing key; name is the key's label, which its
      # public half carries and clients list in trusted-public-keys.
      keygen_nix() {
        local index priv
        index=$(new_key_index "$1" "$2") || exit 1
        priv=$(nix key generate-secret --key-name "$3")
        sops set "$1" "$index" "\"$priv\""
        printf '%s' "$priv" | nix key convert-secret-to-public
        echo
      }

      # sops exec-env takes one string for /bin/sh -c; quote each argument.
      with_env() {
        local secrets=$1
        shift
        sops exec-env "$secrets" "$(printf '%q ' "$@")"
      }

      # terraform/<module> is read in place; everything tofu writes goes
      # under the gate's state directory in the usual layout: the state and
      # the plan beside a .terraform data dir holding provider plugins and
      # the backend record. The data dir must not be the state's own
      # directory, since tofu keeps that record at
      # $TF_DATA_DIR/terraform.tfstate, the same name as the state itself.
      # Credentials come from secrets/<module>.yaml.
      #
      # Set by tofu_init for the verb which follows it, so the three verbs
      # cannot disagree about where a module's state lives.
      tofu_dir=""
      tofu_state=""

      tofu_init() {
        local module=$1
        tofu_dir=terraform/$module
        tofu_state=${gateState}/tofu/$module
        if [[ ! -d $tofu_dir || ! -f secrets/$module.yaml ]]; then
          echo "sops-gate: $tofu_dir/ and secrets/$module.yaml must exist under the current directory" >&2
          exit 1
        fi
        export TF_DATA_DIR=$tofu_state/.terraform
        mkdir -p "$TF_DATA_DIR"
        tofu -chdir="$tofu_dir" init -input=false \
          -backend-config="path=$tofu_state/terraform.tfstate" >/dev/null
      }

      # A plan prints on the admin's own terminal, so values marked
      # sensitive are shown rather than redacted.
      tofu_plan() {
        local module=$1
        tofu_init "$module"
        with_env "secrets/$module.yaml" tofu -chdir="$tofu_dir" plan -input=false \
          -show-sensitive -out="$tofu_state/plan.tfplan"
      }

      # Adopt an object that already exists, so the next plan diffs against
      # it rather than proposing to create it over the top. The only write
      # is to the state; nothing about the object itself changes, which is
      # why this needs no confirmation of its own.
      tofu_import() {
        local module=$1 address=$2 id=$3
        tofu_init "$module"
        with_env "secrets/$module.yaml" tofu -chdir="$tofu_dir" import -input=false \
          "$address" "$id"
      }

      tofu_apply() {
        local module=$1 answer
        tofu_plan "$module"
        read -r -p "sops-gate: apply this plan to $module? [y/N] " answer </dev/tty
        if [[ $answer != y ]]; then
          echo "sops-gate: not applied" >&2
          exit 1
        fi
        with_env "secrets/$module.yaml" tofu -chdir="$tofu_dir" apply -input=false \
          -show-sensitive "$tofu_state/plan.tfplan"
      }

      verb=''${1:-}
      shift || true
      case $verb in
        decrypt)
          [[ $# -eq 1 ]] || usage
          sops decrypt "$1"
          ;;
        edit)
          [[ $# -eq 1 ]] || usage
          EDITOR=nano sops edit "$1"
          ;;
        # Onboarding a machine adds a recipient, which is the one sops
        # operation an edit does not cover: the file has to be re-encrypted
        # to the group .sops.yaml now names. sops prints the diff and asks
        # before writing, on the tty the sudo below passes through.
        updatekeys)
          [[ $# -eq 1 ]] || usage
          sops updatekeys "$1"
          ;;
        keygen-wg)
          [[ $# -eq 2 ]] || usage
          keygen_wg "$1" "$2"
          ;;
        keygen-nix)
          [[ $# -eq 3 ]] || usage
          keygen_nix "$1" "$2" "$3"
          ;;
        exec-env)
          [[ $# -ge 3 && $2 == -- ]] || usage
          secrets=$1
          shift 2
          with_env "$secrets" "$@"
          ;;
        tofu-plan)
          [[ $# -eq 1 ]] || usage
          tofu_plan "$1"
          ;;
        tofu-import)
          [[ $# -eq 3 ]] || usage
          tofu_import "$1" "$2" "$3"
          ;;
        tofu-apply)
          [[ $# -eq 1 ]] || usage
          tofu_apply "$1"
          ;;
        *)
          usage
          ;;
      esac
    '';
  };

  # The admin's half, on PATH in linuxdev: escalates to the gate user for
  # every verb, and for the verbs that rewrite a file first grants the group
  # write bit sops needs to do it in place. git does not carry the bit across
  # checkouts, so it is granted every time and taken back afterwards.
  #
  # A secrets file that does not exist yet is created here first, as an
  # empty document encrypted to the recipients its path selects in
  # .sops.yaml. Encrypting needs only those public recipients, so this
  # side does it with no key and no touch, and the file belongs to the
  # admin like every other secrets file. Left to the gated side, sops
  # cannot start from nothing: it reads a missing file as an error and a
  # zero-byte one as "sops metadata not found".
  sopsGate = pkgs.writeShellApplication {
    name = "sops-gate";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      gawk
      jq
      sops
      yq-go
    ];
    text = ''
      # check: which recipients each secrets file is encrypted to, against
      # what .sops.yaml names for its path. It reads plaintext metadata
      # only, so it needs no key and no escalation, and it is what catches a
      # file an onboarding left behind before an activation fails on it.
      if [[ ''${1:-} == check ]]; then
        shift
        [[ -f .sops.yaml ]] || { echo "sops-gate: run from the repository root" >&2; exit 2; }

        shopt -s globstar nullglob
        files=("$@")
        if [[ ''${#files[@]} -eq 0 ]]; then
          for f in nixos/**/*.yaml secrets/**/*.yaml; do
            if grep -q '^sops:' "$f"; then files+=("$f"); fi
          done
        fi

        rules=$(yq -o=json 'explode(.) | .creation_rules' .sops.yaml)
        anchors=$(grep -oE '&[A-Za-z0-9_-]+ age1[0-9a-z]+' .sops.yaml)
        # An age recipient by the name .sops.yaml anchors it under, which is
        # the name a person recognises.
        label() { awk -v r="$1" '$2 == r { print substr($1, 2) }' <<<"$anchors" | head -1; }

        rc=0
        for f in "''${files[@]}"; do
          want=$(jq -r --arg f "$f" \
            '[.[] | select(.path_regex as $re | $f | test($re))][0] | [.key_groups[].age[]] | sort | .[]' <<<"$rules")
          have=$(sed -n '/^sops:/,$p' "$f" | awk '/recipient:/ { print $NF }' | sort)
          if [[ -z $want ]]; then
            echo "$f: no creation rule matches this path"
            rc=1
          elif [[ $want == "$have" ]]; then
            echo "$f: ok"
          else
            rc=1
            for r in $(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$have")); do
              echo "$f: cannot decrypt, needs updatekeys for $(label "$r")"
            done
            for r in $(comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$have")); do
              echo "$f: still encrypted to $(label "$r"), which .sops.yaml no longer names"
            done
          fi
        done
        exit $rc
      fi

      if [[ ''${1:-} =~ ^(edit|keygen-wg|keygen-nix)$ ]] && [[ -n ''${2:-} && ! -e $2 ]]; then
        echo '{}' > "$2"
        # Leave no plaintext stub behind if no creation rule matches.
        if ! sops encrypt -i "$2"; then
          rm -f "$2"
          exit 1
        fi
      fi

      # These verbs rewrite the file in place, which the gate user can only
      # do through the group.
      if [[ ''${1:-} =~ ^(edit|updatekeys|keygen-wg|keygen-nix)$ ]] && [[ -n ''${2:-} ]]; then
        chmod g+w "$2"
        trap 'chmod g-w "$2"' EXIT
      fi
      /run/wrappers/bin/sudo -u ${gateUser} ${sopsGateRun}/bin/sops-gate-run "$@"
    '';
  };

  # Moshi's companion daemon, which makes agent sessions legible to the
  # phone client (https://getmoshi.app). Published only as a static binary
  # on Moshi's CDN, so the tarball is installed as it ships. `moshi-hook
  # update` cannot rewrite a store path: bump the version here instead.
  moshiHook = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "moshi-hook";
    version = "0.4.50";

    src = pkgs.fetchurl {
      url = "https://cdn.getmoshi.app/hook/v${finalAttrs.version}/moshi-hook_Linux_x86_64.tar.gz";
      hash = "sha256-eTxWsvAsPjQ24vglI7tuFTi//03j7Ji2seknDW8WfaM=";
    };

    sourceRoot = ".";

    # The moshi alias is upstream's, from its install script.
    installPhase = ''
      install -Dm755 moshi-hook $out/bin/moshi-hook
      ln -s moshi-hook $out/bin/moshi
    '';
  });

  # Terminal dashboards for Prometheus (github.com/qf-studio/grom). Pinned
  # by revision on main; nixpkgs has no package.
  grom = (pkgs.buildGoModule.override { go = pkgs.unstable.go_1_27; }) {
    pname = "grom";
    version = "0.3.0-unstable-2026-10-05";
    src = pkgs.fetchFromGitHub {
      owner = "qf-studio";
      repo = "grom";
      rev = "fed08004c82966d812da58be9049c6a391ddb547";
      hash = "sha256-g0m07+9MYKvR4oupFy5LlB3FdjreGJNHgm0kOtisQaA=";
    };
    vendorHash = "sha256-/1niwdNbfERsA4R5jPNoUbYlRs3Xpn9Cvfxn0EXiBSk=";
    subPackages = [ "cmd/grom" ];
    ldflags = [
      "-s"
      "-w"
      "-X main.version=${grom.version}"
    ];
  };

  # Dashboards are Grafana dashboard JSON in grafana/dashboards/, with the
  # Prometheus datasource uid "prometheus".
  dashboards = ./grafana/dashboards;

  # grom-dash <name|file> [var=value ...] [grom run flags]: opens a
  # dashboard from grafana/dashboards/ (or a JSON file) against the
  # server's Prometheus. With no arguments it lists the dashboards.
  # grom does not expand dashboard variables, so this does: each
  # var=value replaces $var in the queries, and a variable not given
  # takes the current value saved in the dashboard.
  gromDash = pkgs.writeShellApplication {
    name = "grom-dash";
    runtimeInputs = [
      grom
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      if [ $# -eq 0 ]; then
        echo "usage: grom-dash <dashboard|file.json> [var=value ...] [grom run flags]" >&2
        echo "dashboards:" >&2
        for f in ${dashboards}/*.json; do basename "$f" .json; done >&2
        exit 2
      fi
      dash=$1
      shift
      [ -f "$dash" ] || dash=${dashboards}/$dash.json
      vars=()
      while [ $# -gt 0 ] && [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        vars+=("$1")
        shift
      done
      tmp=$(mktemp --suffix .json)
      trap 'rm -f "$tmp"' EXIT
      jq '
        (([.templating.list[]? | {key: .name, value: (.current.value // "")}] | from_entries)
          + ($ARGS.positional | map(capture("^(?<key>[^=]+)=(?<value>.*)$")) | from_entries)) as $vars
        | reduce ($vars | to_entries[]) as $v (.;
            walk(if type == "string" then gsub("\\$" + $v.key + "\\b"; $v.value) else . end))
      ' "$dash" --args "''${vars[@]}" >"$tmp"
      grom run --grafana-json "$tmp" \
        --prom https://prometheus.taild07ab.ts.net --theme tokyo-night "$@"
    '';
  };

  # Initial herdr configuration, copied into the user's config directory on
  # first boot only so that later edits win; keep it mirroring the live
  # config inside the container. Updates come from the llm-agents flake, not
  # herdr's self-updater; panes run login shells so PATH matches SSH logins.
  # Toasts stay in-app (outer-terminal delivery proved noisy), and worktree
  # checkouts open under ~/src, where each repo is a directory of one
  # worktree per branch (~/src/<repo>/main plus feature siblings).
  herdrConfig = pkgs.writeText "herdr-config.toml" ''
    onboarding = false

    [terminal]
    shell_mode = "login"

    [update]
    version_check = false

    [keys]
    focus_agent = "prefix+alt+1..9"

    [worktrees]
    directory = "~/src"

    [ui]
    agent_panel_sort = "priority"
    status_indicators = "dots"
    show_agent_labels_on_pane_borders = false

    [ui.toast]
    delivery = "herdr"
  '';

  # Common configuration for a container on dev0: the base system from
  # modules/common.nix, addresses from the router (DHCPv4 plus SLAAC with a
  # fixed, MAC-free interface identifier matching the inventory's DNS record),
  # and SSH for the user.
  #
  # Note: pkgs is the host's package set, so pkgs.unstable comes from the
  # nixpkgs-unstable flake input.
  # Common configuration for a container on dev0. A null token means no fixed
  # IPv6 identifier and therefore no inventory entry or router deploy: the
  # container takes a pool DHCP lease and is reached as <hostName>.local over
  # mDNS. A non-null token pairs with an inventory host for a static lease and
  # a <name>.dev.azo.mdlayher.net record.
  devModule = hostName: token: {
    # The container's own package set needs the unstable overlay for
    # common.nix, and common.nix's sops options must exist even though it
    # declares secrets for machines only.
    imports = [
      ../modules/common.nix
      ../modules/unstable.nix
      inputs.sops-nix.nixosModules.sops
    ];
    _module.args.inputs = inputs;
    # The raw inventory as flake.nix hands it to the machines, for shared
    # modules such as modules/common.nix. The host's rendered copy
    # (config.homelab.inventory) carries sops placeholders which only the
    # host renders, so it is not the one to share.
    _module.args.inventory = import ../inventory;

    system.stateVersion = "26.05";

    networking = {
      inherit hostName;
      useNetworkd = true;
      useDHCP = false;
      # Own DNS via DHCP/RA and resolved rather than the host's resolv.conf.
      useHostResolvConf = false;
      firewall = {
        allowedTCPPorts = [
          22
          # BGP, so any dev0 container can accept peering.
          179
        ];
        allowedUDPPorts = [
          # single-hop BFD control, which conntrack never sees as a reply:
          # both endpoints send to destination port 3784, so each direction
          # must be admitted on its own.
          3784
          # mDNS, so dev0 hosts resolve each other as <name>.local without
          # router inventory entries (ephemeral containers in particular).
          5353
        ];
      };
    };

    systemd.network.networks."10-eth0" = {
      matchConfig.Name = "eth0";
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = true;
        MulticastDNS = true;
      };
      dhcpV4Config.ClientIdentifier = "mac";
      ipv6AcceptRAConfig = {
        # Take the segment's DNS search domain from the router's RAs, so a
        # guest here reaches its neighbours by bare name; networkd ignores
        # the option unless asked. The RAs carry dev0's namespace alone,
        # since nothing else on this VLAN is reachable from it.
        UseDomains = true;
      }
      // lib.optionalAttrs (token != null) { Token = "static:::${token}"; };
    };

    services = {
      resolved = {
        enable = true;
        settings.Resolve.MulticastDNS = true;
      };
      openssh.enable = true;
    };

    # Packet capture for agents without sudo: cap_net_raw captures and
    # cap_net_admin flips promiscuous mode, while tcpdump itself runs as the
    # unprivileged user, so -z and -w carry no privilege. The capabilities
    # attach to this binary alone and are not inherited by its children.
    security.wrappers.tcpdump = {
      source = "${pkgs.tcpdump}/bin/tcpdump";
      capabilities = "cap_net_raw,cap_net_admin+ep";
      owner = "root";
      group = "users";
      permissions = "u+rx,g+rx";
    };

    users = {
      users.${user} = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = [ "wheel" ];
        shell = pkgs.bashInteractive;
        hashedPasswordFile = passwordHash;
        openssh.authorizedKeys.keys = hostUser.openssh.authorizedKeys.keys ++ [ devSSHPublicKey ];
      };
    };
  };

  # A container on dev0. modules are added to the common configuration and
  # extra container settings are merged in.
  devContainer =
    hostName: token: modules: extra:
    lib.recursiveUpdate {
      autoStart = true;

      # A host switch installs the new configuration but leaves the container
      # running: these hold sessions and lab state a restart would discard,
      # and nothing in them serves the rest of the network. Apply it with
      # `systemctl reload container@<name>`, which activates the new system
      # inside; scaffolding changes (bind mounts, networking, tun) still need
      # a manual restart.
      restartIfChanged = false;

      # Own network namespace, bridged onto the dev0 VLAN.
      privateNetwork = true;
      hostBridge = "br-dev0";

      bindMounts.${passwordHash} = {
        hostPath = config.sops.secrets."users/mdlayher_password_hash".path;
        isReadOnly = true;
      };

      config.imports = [ (devModule hostName token) ] ++ modules;
    } extra;

  # A microvm on dev0, the VM analog of devContainer. The guest's tap
  # interface joins br-dev0 (see networking.nix), so it takes the same DHCP
  # lease, RA token, and mDNS presence as a container would. The MAC is the
  # guest's own and pairs with the host's inventory entry for its static
  # lease; the machine ID keeps the journal under one directory across
  # restarts.
  #
  # Monitoring works like a container's, not a machine's: dev0 cannot push
  # to Loki, so the guest journal is written through a virtiofs share to
  # /var/lib/microvms/<name>/journal, which the host's alloy ships (see
  # nixos/modules/alloy.nix), and the server scrapes node_exporter through
  # the guest's dev0 inventory entry (see prometheus.nix).
  devVM =
    hostName: token: mac: machineId: modules: extra:
    lib.recursiveUpdate {
      # As with the dev containers above: a host switch installs the new
      # runner and leaves the guest running. A guest picks up a
      # configuration only by booting it, so `systemctl restart
      # microvm@<name>` is how a change is applied, deliberately.
      restartIfChanged = false;

      config = {
        imports = [ (devModule hostName token) ] ++ modules;

        # A VM is not detected the way a container is; take the container
        # semantics from common.nix explicitly (no sops, upgrades, or
        # hardware services).
        homelab.isMachine = false;

        # The host's password hash cannot be shared into the guest without
        # exposing a whole secrets directory over virtiofs, so the user has
        # no password: SSH is key-only regardless, sudo works when a
        # forwarded agent answers the FIDO2 challenge, and the qemu console
        # (host access only) logs in directly.
        users.users.${user}.hashedPasswordFile = lib.mkForce null;
        services.getty.autologinUser = user;

        # The home volume starts empty. Own the home directory explicitly:
        # tmpfiles otherwise creates it root-owned as the parent of the
        # entries devModule places under it, and the user cannot write
        # to their own home.
        systemd.tmpfiles.rules = [ "d ${home} 0700 ${user} users -" ];

        # The root filesystem is a tmpfs, so host keys under /etc would be
        # regenerated on every boot and clients would see a changed key
        # after each restart. Keep them on the persistent state volume.
        services.openssh.hostKeys = [
          {
            path = "/var/lib/ssh/ssh_host_ed25519_key";
            type = "ed25519";
          }
          {
            path = "/var/lib/ssh/ssh_host_rsa_key";
            type = "rsa";
            bits = 4096;
          }
        ];

        # The guest interface is named by PCI slot rather than eth0; match
        # the fixed MAC instead.
        systemd.network.networks."10-eth0".matchConfig = lib.mkForce {
          MACAddress = mac;
        };

        microvm = {
          hypervisor = "qemu";
          vcpu = 4;
          mem = 4096;
          inherit machineId;

          interfaces = [
            {
              type = "tap";
              id = "vm-${hostName}";
              inherit mac;
            }
          ];

          shares = [
            # The host store, read-only; the guest cannot build with nix.
            {
              tag = "ro-store";
              source = "/nix/store";
              mountPoint = "/nix/.ro-store";
              proto = "virtiofs";
            }
            # Guest journal, read by the host's alloy; see above.
            {
              tag = "journal";
              source = "/var/lib/microvms/${hostName}/journal";
              mountPoint = "/var/log/journal";
              proto = "virtiofs";
            }
          ];

          # Persistent state; paths are relative to
          # /var/lib/microvms/<name> on the host.
          volumes = [
            {
              image = "var.img";
              mountPoint = "/var";
              size = 4096;
            }
            {
              image = "home.img";
              mountPoint = "/home";
              size = 16384;
            }
          ];
        };
      };
    } extra;

  # The kernel QUIC module (IPPROTO_QUIC sockets) from lxin/quic, not yet
  # merged upstream or packaged in nixpkgs. Pinned by revision: upstream tags
  # no releases. One source for both the kernel module and its userspace
  # handshake library.
  quicSrc = pkgs.fetchFromGitHub {
    owner = "lxin";
    repo = "quic";
    rev = "a03b21cc9784da68323db6099647fb589747cbde";
    hash = "sha256-JMjfXhUgmY14FHkHpfmC3lhWs6aJMm676Vjf+gwjbtY=";
  };
  quicVersion = "0-unstable-2026-09-15";

  # quic.ko built out of tree against the given kernel via kbuild directly:
  # the repo's autotools install step hardcodes /usr/include and runs depmod
  # and rmmod, none of which fit a Nix build.
  quicModules =
    kernel:
    pkgs.stdenv.mkDerivation {
      pname = "quic-modules";
      version = quicVersion;
      src = quicSrc;

      nativeBuildInputs = kernel.moduleBuildDependencies;

      # Upstream guards two kernel API changes behind versions later than
      # the kernel here: the recvmsg signature change behind a placeholder,
      # and ipv6_fl_list's move into inet_sock behind 6.19. Both are already
      # in 6.18.
      postPatch = ''
        substituteInPlace modules/net/quic/socket.c \
          --replace-fail "KERNEL_VERSION(7, 1, 0)" "KERNEL_VERSION(6, 18, 0)" \
          --replace-fail "KERNEL_VERSION(6, 19, 0)" "KERNEL_VERSION(6, 18, 0)"
      '';

      # kernel.makeFlags is for building the kernel itself and breaks
      # external module builds; a native build needs nothing beyond kbuild's
      # own configuration.
      buildPhase = ''
        runHook preBuild
        make -j"$NIX_BUILD_CORES" \
          -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build \
          M=$PWD/modules/net/quic ROOTDIR=$PWD/modules \
          CONFIG_IP_QUIC=m modules
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        install -Dm444 modules/net/quic/quic.ko \
          $out/lib/modules/${kernel.modDirVersion}/extra/quic.ko
        runHook postInstall
      '';
    };

  # libquic and headers: the userspace side of lxin/quic, which performs the
  # TLS handshake over a QUIC socket via gnutls and hands the connection to
  # the kernel.
  libquic = pkgs.stdenv.mkDerivation {
    pname = "libquic";
    version = quicVersion;
    src = quicSrc;

    nativeBuildInputs = with pkgs; [
      autoreconfHook
      pkg-config
    ];
    buildInputs = [ pkgs.gnutls ];

    configureFlags = [ "--without-modules" ];
  };

  # The Homa transport (IPPROTO_HOMA sockets) from PlatformLab/HomaModule,
  # an out-of-tree module with no releases; pinned by revision. Upstream's
  # main branch targets 6.17, so the kernel the VM runs decides whether the
  # pinned revision builds; see the patch below.
  homaSrc = pkgs.fetchFromGitHub {
    owner = "PlatformLab";
    repo = "HomaModule";
    rev = "d8914b8a57aa48c19a2c8130484961585bcbe53c";
    hash = "sha256-G57zMy1thg8WdKlWGx+WmncRwIHtrav6TEgXqwAcEGQ=";
  };
  homaVersion = "0-unstable-2026-09-01";

  # homa.ko built out of tree against the given kernel via kbuild directly:
  # the repo's own Makefile does the same with KDIR, and its install target
  # runs modules_install into the running system.
  homaModules =
    kernel:
    pkgs.stdenv.mkDerivation {
      pname = "homa-modules";
      version = homaVersion;
      src = homaSrc;

      nativeBuildInputs = kernel.moduleBuildDependencies;

      # 6.18 dropped the address length out-parameter from a protocol's
      # recvmsg in favor of the handler setting msg_namelen itself, the
      # same change quicModules patches around above. Drop this when
      # upstream moves past 6.17.
      patches = [ ./homa-recvmsg-6.18.patch ];

      # See quicModules for why kernel.makeFlags is not used.
      buildPhase = ''
        runHook preBuild
        make -j"$NIX_BUILD_CORES" \
          -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build \
          M=$PWD modules
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        install -Dm444 homa.ko \
          $out/lib/modules/${kernel.modDirVersion}/extra/homa.ko
        runHook postInstall
      '';
    };

  # The userspace tools from HomaModule's util/ used for interop testing
  # against a Go implementation: cp_node, a client/server load generator
  # speaking Homa RPCs, and homa_prio, which tunes the module's priority
  # cutoffs from its metrics. There is no library: the uapi is homa.h, whose
  # structures the Go side mirrors, and which is installed alongside for
  # checking that mirror from C.
  homaUtils = pkgs.stdenv.mkDerivation {
    pname = "homa-utils";
    version = homaVersion;
    src = homaSrc;

    makeFlags = [
      "-C"
      "util"
      "cp_node"
      "homa_prio"
    ];

    installPhase = ''
      runHook preInstall
      install -Dm755 -t $out/bin util/cp_node util/homa_prio
      install -Dm444 -t $out/include homa.h
      runHook postInstall
    '';
  };

  # FRR configuration for frrdev. The dev0 prefixes are inventory secrets, so
  # this is rendered by sops-nix on the host and bind mounted into the
  # container. Any external AS on dev0 may peer (dynamic neighbors); the
  # documentation prefixes are advertised without import checks so nothing
  # needs to exist in the container's routing table. BFD is offered on both
  # peer groups for interop testing against agent BFD implementations; peers
  # which never speak BFD still establish, since bgpd only tears down on an
  # up-to-down transition.
  #
  # isisd starts with a baseline for the IS-IS lab (see isisLab below):
  # the lab area, the lab interface as point to point, and the production
  # lsp-mtu, which FRR's default exceeds at the lab's MTU. Anything more
  # is set at runtime through vtysh, and restarting frr returns to this.
  #
  # configFile bypasses the NixOS module's generated config and the "log
  # syslog" it writes, so bgpd logged nowhere; the neighbor changes name
  # why a session went down, which the router's own log cannot say.
  frrConfig = ''
    hostname frrdev
    log syslog informational
    !
    router bgp 65001
     bgp router-id ${inventory.hosts.frrdev.ipv4}
     bgp log-neighbor-changes
     no bgp ebgp-requires-policy
     no bgp network import-check
     neighbor DEV4 peer-group
     neighbor DEV4 remote-as external
     neighbor DEV4 bfd
     neighbor DEV6 peer-group
     neighbor DEV6 remote-as external
     neighbor DEV6 bfd
     bgp listen range ${dev0.ipv4Prefix}.0/24 peer-group DEV4
     bgp listen range ${dev0.ulaPrefix}::/64 peer-group DEV6
     !
     address-family ipv4 unicast
      network 192.0.2.0/24
      network 198.51.100.0/24
      network 203.0.113.0/24
      neighbor DEV6 activate
     exit-address-family
     !
     address-family ipv6 unicast
      network 2001:db8::/32
      network 2001:db8:1::/48
      network 2001:db8:2::/48
      neighbor DEV4 activate
      neighbor DEV6 activate
     exit-address-family
    exit
    !
    router isis lab
     net ${inventory.isis.lab.area}.${inventory.isis.lab.systemIds.frrdev}.00
     lsp-mtu ${toString config.homelab.interconnect.isis.lspMtu}
    exit
    !
    interface ${isisLab.frrdev.ifname}
     ip router isis lab
     ipv6 router isis lab
     isis network point-to-point
    exit
    !
  '';
  frrConfigFile = "/run/host-secrets/frr.conf";

  # The development container's end of the internal dn42 link, for the BGP
  # implementation under development there: the router's dn42i-dev0 VLAN,
  # bridged in by networking.nix as a second interface. Its addressing is
  # dn42 registry space, public data fixed here to match the router's
  # dn42.nix rather than anything from the inventory.
  #
  # IPv6 comes from the router's advertisements: the address from the
  # VLAN's prefix with the same fixed interface identifier as on dev0,
  # which forms the neighbor address the router's session expects, and a
  # route to dn42 from route information, since the router is not a
  # default router there. IPv4 has no DHCP on the VLAN: the address is the
  # next of our allocation after the router's own, a /32 with the router's
  # loopback as an on-link gateway (the VLAN carries no dn42 subnet), and
  # the route to dn42's IPv4 space points at the router by hand. dn42
  # proper only, which is all the router's import filter accepts (see its
  # dn42.nix): the networks dn42 interconnects with live in 10/8, which is
  # our own IPv4 space.
  dn42 = {
    ifname = "dn42";
    addr4 = "172.20.140.83/32";
    router4 = "172.20.140.81";
    routes4 = [ inventory.dn42.prefix4 ];
  };

  # The IS-IS lab link between frrdev and lasthop in the development
  # container: a bridge on this host with no uplink (see networking.nix),
  # at the inter-site link MTU, addressed from the inventory's lab
  # ranges. Its area is the inventory's lab area.
  #
  # lasthop runs a separate IS-IS instance here from the one on its link to
  # the router (isis-azo), under the same system ID; the server filters what
  # that one sends (see its networking.nix).
  isisLab =
    let
      lab6 = lib.removeSuffix "::/56" inventory.labPrefix6;
      lab4 = lib.removeSuffix "0.0/16" inventory.labPrefix4;
    in
    {
      mtu = 1354;
      frrdev = {
        ifname = "lab-frrdev";
        addr6 = "${lab6}::/127";
        addr4 = "${lab4}0.0/31";
      };
      linuxdev = {
        ifname = "lab-linuxdev";
        addr6 = "${lab6}::1/127";
        addr4 = "${lab4}0.1/31";
      };
    };
in
{
  # MicroVM host support for devVM above: per-VM systemd units, taps, and
  # virtiofs, with state under /var/lib/microvms.
  imports = [ inputs.microvm.nixosModules.host ];

  # numtide's binary cache, where the llm-agents flake's CI publishes the
  # herdr and claude-code builds the containers install. Deploys build here
  # and linuxdev shares this daemon, so both substitute from it.
  nix.settings = {
    substituters = [ "https://cache.numtide.com" ];
    trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };

  # QUIC protocol development against the kernel QUIC module. A VM rather
  # than a container: the module is out of tree, and loading experimental
  # kernel code on the server would put storage and every service in the
  # blast radius, while a VM confines a crash and lets the kernel change
  # without a host reboot. Reached from linuxdev as quicdev.local with the
  # shared dev0 SSH key, like any dev container.
  #
  # Unlike a container's veth, the MAC is chosen here and must match the
  # inventory's quicdev.dev entry (nixos/inventory/secrets.yaml) for the
  # router's static lease.
  microvm.vms.quicdev =
    devVM "quicdev" "12" "02:00:00:00:00:12" "5ebc7d0a-fa7b-70d0-8573-cb9552ed092c"
      [
        (
          { config, ... }:
          {
            boot = {
              # The machines' 2026 LTS kernel, with the QUIC module built
              # against it. The VM may diverge from the machines here freely,
              # e.g. to test newer kernels or the upstream patch series.
              kernelPackages = pkgs.linuxPackages_6_18;
              extraModulePackages = [ (quicModules config.boot.kernelPackages.kernel) ];
              kernelModules = [ "quic" ];
            };

            # Compile and link against libquic and gnutls outside nix builds
            # (the guest's store is read-only): ad hoc gcc and Go cgo find
            # headers and libraries through the system profile. Everything in
            # the profile comes from one nixpkgs evaluation, so the library
            # path stays coherent.
            environment = {
              systemPackages = [
                libquic
                pkgs.gnutls
                pkgs.gnutls.dev

                # The rest of the C toolchain lxin/quic's own test suite
                # needs: autoreconf for its ./autogen.sh (with m4 behind
                # libtoolize and autoconf), and the openssl CLI and keyctl
                # for the certificate and PSK keyring scripts under
                # tests/keys.
                pkgs.autoconf
                pkgs.automake
                pkgs.libtool
                pkgs.gnum4
                pkgs.openssl
                pkgs.keyutils
              ];
              # aclocal finds libtool's and pkg-config's macros the same way
              # gcc finds headers: through the profile, since neither is
              # installed into automake's own tree here.
              pathsToLink = [
                "/include"
                "/share/aclocal"
              ];
              variables = {
                CPATH = "/run/current-system/sw/include";
                LIBRARY_PATH = "/run/current-system/sw/lib";
                LD_LIBRARY_PATH = "/run/current-system/sw/lib";
                PKG_CONFIG_PATH = "/run/current-system/sw/lib/pkgconfig";
                ACLOCAL_PATH = "/run/current-system/sw/share/aclocal";
              };
            };
          }
        )
      ]
      {
        # Left out of microvm.autostart, so neither a boot nor a host
        # switch starts it. `systemctl start microvm@quicdev` runs it
        # when it is wanted.
        autostart = false;
      };

  # Homa transport development against the Homa kernel module, the same
  # arrangement as quicdev for the same reasons: an out-of-tree module kept
  # out of the server's kernel. Reached from linuxdev as homadev.local.
  #
  # Homa is its own IP protocol (146), neither TCP nor UDP, so loopback
  # tests inside the guest need no firewall change. Traffic between the
  # guest and linuxdev would need `ip protocol 146` accepted on both ends,
  # which is not done here.
  #
  # Not built: HomaModule at the pinned revision does not compile against
  # kernel 6.18.57, whose proto_ops.bind takes a struct sockaddr_unsized.
  # Upstream adapted in 173d32417b; moving homaSrc past it, and retiring
  # the recvmsg patch if that revision carries it, brings the guest back.
  microvm.vms.homadev = lib.mkIf false (
    devVM "homadev" "13" "02:00:00:00:00:13" "04a5bd69-5acd-45a1-8586-a65f8e9dea2e"
      [
        (
          { config, ... }:
          {
            boot = {
              # As quicdev: the machines' kernel, free to diverge.
              kernelPackages = pkgs.linuxPackages_6_18;
              extraModulePackages = [ (homaModules config.boot.kernelPackages.kernel) ];
              kernelModules = [ "homa" ];
            };

            # Only the module's own tools; the Go side needs no C library.
            # homa_prio is a daemon upstream recommends for performance, run
            # by hand when a test wants it. homa.h is found by ad hoc gcc
            # through the profile, as on quicdev.
            environment = {
              systemPackages = [ homaUtils ];
              pathsToLink = [ "/include" ];
              variables.CPATH = "/run/current-system/sw/include";
            };
          }
        )
      ]
      {
        # Left out of microvm.autostart, so neither a boot nor a host
        # switch starts it. `systemctl start microvm@homadev` runs it
        # when it is wanted.
        autostart = false;
      }
  );

  # Fails the build when grom cannot import a dashboard cleanly, such as a
  # panel type it renders as a placeholder.
  system.checks = [
    (pkgs.runCommand "grom-dashboards-check"
      {
        preferLocalBuild = true;
        nativeBuildInputs = [ grom ];
      }
      ''
        for f in ${dashboards}/*.json; do
          echo "$f"
          grom import --check "$f"
        done
        touch $out
      ''
    )
  ];

  containers = {
    linuxdev =
      devContainer "linuxdev" "10"
        [
          {
            networking.firewall.trustedInterfaces = [ "ts0" ];

            # Remote development from anywhere. Join once with `tailscale up`.
            #
            # The shared client module keeps accept-dns off; tailnet names
            # come from the router like every other name. Without it,
            # tailscaled's "~." route on ts0 outranks eth0's default and
            # the tailnet's DNS config takes over: public names go to its
            # global resolvers instead of the router, and the LAN domain is
            # split to the router's mgmt0 address, which dev0 cannot reach.
            imports = [
              ../modules/tailscale.nix
              # A machine with a dn42 interface trusts the dn42 CA; see
              # the dn42 link below.
              ../modules/dn42-ca.nix
              # DNS probe of the anycast resolver from a LAN client's
              # vantage: dev0 is a segment no holder has an interface on,
              # so both the query and the reply cross the router.
              ../modules/anycast-probe.nix
            ];
            homelab.anycastProbe.queryName =
              (lib.findFirst (lo: lo.siteFqdn != null) null (
                lib.attrValues inventory.sites.${config.homelab.site}.loopbacks
              )).siteFqdn;

            # Tailscale SSH is off, and the tailnet policy
            # (terraform/tailscale/policy.hujson) has no ssh rule for the
            # container. Tailnet lock refuses the path it once served, the
            # admin console's SSH Console: each console session is a new node
            # which no signing node has signed. Toggling the flag hangs
            # connections open to the container's tailnet address.
            services.tailscale.extraSetFlags = [ "--ssh=false" ];

            # mosh-server's sessions, each on the lowest free port of its
            # default range. ts0 is trusted, so this opens them on dev0,
            # which the router's remote access tunnel reaches
            # (routnerr-3/remote-access.nix admits the same range).
            networking.firewall.allowedUDPPortRanges = [
              {
                from = 60001;
                to = 60010;
              }
            ];

            # Tailscale SSH claims 22 on the tailnet address only, and its
            # identity-based auth never checks a key. Moshi's phone client
            # carries its own key, so sshd keeps a second port for it to
            # bootstrap mosh through.
            #
            # That port is tailnet-only: the firewall is left to devModule's
            # list, which opens 22 on dev0 and not 2222, and ts0 is trusted.
            # It accepts one credential, in a file of its own, so the admin's
            # keys do not work there and Moshi's key does not work on 22.
            #
            # A container socket-activates sshd (container-config.nix sets
            # startWhenNeeded), so adding a port needs one manual
            # `systemctl restart sshd.socket`: activation reloads the unit
            # but leaves the running socket bound to the old ports.
            services.openssh = {
              ports = [
                22
                2222
              ];
              openFirewall = false;
              extraConfig = ''
                Match LocalPort 2222
                  AuthorizedKeysFile %h/.ssh/moshi_authorized_keys
              '';
            };

            # The internal dn42 link; see dn42 above. Not required for
            # online: the services here wait on dev0, not on dn42.
            #
            # What dn42 may reach here is the router's decision (its
            # nftables.nix: established flows and pings, nothing new); the
            # firewall in this container is the second line, and its open
            # ports are for dev0.
            systemd.network.networks."20-${dn42.ifname}" = {
              matchConfig.Name = dn42.ifname;
              address = [ dn42.addr4 ];
              routes = map (net: {
                Destination = net;
                Gateway = dn42.router4;
                GatewayOnLink = true;
              }) dn42.routes4;
              networkConfig.IPv6AcceptRA = true;
              ipv6AcceptRAConfig.Token = "static:::10";
              linkConfig.RequiredForOnline = "no";
            };

            # The IS-IS lab link; see isisLab above. The addresses are for
            # lasthop to advertise; nothing here routes over the link.
            systemd.network.networks."20-${isisLab.linuxdev.ifname}" = {
              matchConfig.Name = isisLab.linuxdev.ifname;
              address = [
                isisLab.linuxdev.addr6
                isisLab.linuxdev.addr4
              ];
              linkConfig = {
                MTUBytes = toString isisLab.mtu;
                RequiredForOnline = "no";
              };
              networkConfig.IPv6AcceptRA = false;
            };

            # The link from the router to lasthop, at the inter-site link MTU.
            # Link-local only; the server filters what lasthop sends here
            # (see its networking.nix).
            systemd.network.networks."20-isis-azo" = {
              matchConfig.Name = "isis-azo";
              linkConfig = {
                MTUBytes = toString isisLab.mtu;
                RequiredForOnline = "no";
              };
              networkConfig.IPv6AcceptRA = false;
            };

            # The secrets gate; see sopsGateRun above. The admin's home is
            # group-readable here, and the gate user is the only other
            # member of users, so the worktree is readable by path from
            # the gated side and by nothing else.
            users = {
              users.${user}.homeMode = "750";
              users.${gateUser} = {
                isSystemUser = true;
                group = gateUser;
                extraGroups = [ "users" ];
                home = gateState;
              };
              groups.${gateUser} = { };
            };

            systemd.tmpfiles.rules = [
              # Moshi's key file for port 2222 above. Created empty with the
              # modes StrictModes demands; `moshi-hook host setup` writes to
              # authorized_keys, so its line is moved here once.
              "f ${home}/.ssh/moshi_authorized_keys 0600 ${user} users -"
              "d ${home}/.config/herdr 0755 ${user} users -"
              "C ${home}/.config/herdr/config.toml 0644 ${user} users - ${herdrConfig}"
              "d ${gateState} 0700 ${gateUser} ${gateUser} -"
            ];

            # The gate's age identity, generated in place on first start.
            # The private key never leaves this directory; the recipient
            # is logged so it can be added to .sops.yaml.
            systemd.services.sops-gate-keygen = {
              description = "Generate the secrets gate age identity";
              wantedBy = [ "multi-user.target" ];
              path = [ pkgs.age ];
              serviceConfig = {
                Type = "oneshot";
                User = gateUser;
              };
              script = ''
                if [ ! -f ${gateKey} ]; then
                  (umask 077; age-keygen -o ${gateKey})
                  chmod 0400 ${gateKey}
                fi
                echo "recipient: $(age-keygen -y ${gateKey})"
              '';
            };

            # The one way into the gate: the admin may run the gated half
            # as the gate user, never as root, and every invocation costs a
            # touch since common.nix caches no sudo credentials. The wheel
            # rule from common.nix still exists, so this rule declares the
            # intended path rather than the only one; the touch is the gate
            # either way.
            security.sudo.extraRules = [
              {
                users = [ user ];
                runAs = gateUser;
                commands = [ { command = "${sopsGateRun}/bin/sops-gate-run"; } ];
              }
              # Lifecycle control of lasthop-isis alone, without
              # authentication; the verbs are enumerated so nothing
              # interactive rides along.
              {
                users = [ user ];
                commands =
                  lib.concatMap
                    (
                      verb:
                      map
                        (unit: {
                          command = "/run/current-system/sw/bin/systemctl ${verb} ${unit}";
                          options = [ "NOPASSWD" ];
                        })
                        [
                          "lasthop-isis"
                          "lasthop-isis.service"
                        ]
                    )
                    [
                      "start"
                      "stop"
                      "restart"
                    ];
              }
            ];

            systemd.services = {
              # herdr's headless server, so the workspace comes back after a
              # container restart before anyone attaches. Attach with `herdr`
              # inside, or `herdr --remote` from a desktop; agent panes then
              # resume their conversations via the Claude Code integration
              # (see ExecStartPre).
              herdr-server = {
                description = "herdr server";
                wantedBy = [ "multi-user.target" ];
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                path = [
                  pkgs.llm-agents.herdr
                  pkgs.fish
                  pkgs.bashInteractive
                  # The server shells out to git for worktree create/remove.
                  pkgs.git
                ];
                # A switch leaves the server running. Stopping it kills every
                # pane, and a client that reconnects before the unit starts
                # again spawns its own server, which crash-loops the unit.
                # Restart by hand to pick up a new herdr.
                restartIfChanged = false;
                # Install the Claude Code integration (a hook in ~/.claude)
                # and the herdr skill before each start so both track the
                # herdr package version. The hook reports agent session IDs,
                # letting herdr resume conversations with `claude --resume`
                # after a restart; the skill lets a Claude session drive
                # herdr's panes and agents when asked.
                preStart = ''
                  herdr integration install claude
                  mkdir -p ${home}/.claude/skills/herdr
                  herdr --skill > ${home}/.claude/skills/herdr/SKILL.md
                '';
                serviceConfig = {
                  User = user;
                  WorkingDirectory = src;
                  ExecStart = "${pkgs.llm-agents.herdr}/bin/herdr server";
                  ExecStop = "${pkgs.llm-agents.herdr}/bin/herdr server stop";
                  Restart = "always";
                  RestartSec = "5s";
                };
              };

              # lasthop's IS-IS speaker on the lab link (see isisLab above)
              # and the link from the router (isis-azo), run from whatever
              # ~/.local/bin/lasthop-isis points at. IS-IS
              # needs raw sockets, and agents cannot sudo, so the unit holds
              # CAP_NET_RAW and the rule below lets them start and stop it.
              #
              # Agent sessions run in this container's main routing table:
              # anything lasthop installs into a kernel FIB must stay out of
              # it.
              lasthop-isis = {
                description = "lasthop IS-IS";
                serviceConfig = {
                  User = user;
                  WorkingDirectory = home;
                  # Arguments come from LASTHOP_ISIS_ARGS in the optional
                  # environment file, split on whitespace.
                  EnvironmentFile = "-${home}/.config/lasthop-isis.env";
                  ExecStart = "${home}/.local/bin/lasthop-isis $LASTHOP_ISIS_ARGS";
                  AmbientCapabilities = [ "CAP_NET_RAW" ];
                  CapabilityBoundingSet = [ "CAP_NET_RAW" ];
                };
              };
            };

            # Moshi's CDN drops old hook releases, and the closure references
            # only the unpacked binary, so garbage collection drops the
            # tarball and the next rebuild cannot fetch it. Holding the
            # tarball in the closure keeps every rebuild of a pinned version
            # off the CDN.
            system.extraDependencies = [ moshiHook.src ];

            environment.systemPackages = with pkgs; [
              # Claude Code and its sandbox dependencies come from the
              # llm-agents flake, which packages each release within a day.
              llm-agents.claude-code

              # Persistent terminal workspace for agents; see herdr-server
              # below. Its Claude Code integration hook needs python3 to
              # report agent session IDs, and exits silently without it.
              llm-agents.herdr
              python3

              # Attach to those agent sessions from a phone: mosh-server for
              # the Moshi client's transport, moshi-hook for its agent-aware
              # half.
              mosh
              moshiHook

              # Go toolchain and tooling; go-tools provides staticcheck. Takes
              # precedence over the base system's Go.
              (lib.hiPrio unstable.go_1_27)
              unstable.gopls
              gofumpt
              go-tools

              gh

              awscli2
              ssh-to-age
              wireguard-tools

              # logcli, for querying Loki logs over the tailnet; see
              # nixos/servnerr-4/loki.nix.
              grafana-loki

              # Terminal graphs of Prometheus; grom-dash opens the
              # dashboards in grafana/dashboards/.
              grom
              gromDash

              # pdftoppm and pdftotext, which Claude Code's Read tool uses to
              # render PDF pages.
              poppler-utils

              # The admin's half of the secrets gate; see sopsGate above.
              sopsGate
            ];

            # GitHub's published host key, pinned so SSH pushes (rewritten
            # from HTTPS by the shared gitconfig) verify without a
            # trust-on-first-use prompt.
            programs.ssh.knownHosts."github.com".publicKey =
              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

            # SSH to the machines rides the tailnet (dev0 cannot reach the
            # LAN) and requires a FIDO2 touch per connection, so multiplex
            # connections: one touch covers a deploy's parallel sessions and
            # an hour of work. Short machine names come from the inventory
            # roles and resolve to tailnet names, so panes need no MagicDNS
            # search domain.
            # systemd's SSH proxy into local containers and VMs has no target
            # here, and its Host patterns would only pad completion.
            programs.ssh.systemd-ssh-proxy.enable = false;

            programs.ssh.extraConfig =
              let
                # Every tailnet host by both names ssh may be given on its
                # command line, since Host patterns match that name and not
                # the HostName an alias resolves to.
                tailnet = n: "${n} ${n}.${inventory.tailnetDomain}";
                tailnetAlias =
                  n:
                  ''
                    Host ${n}
                      HostName ${n}.${inventory.tailnetDomain}
                  ''
                  + login n;
                # Tailnet hosts where a login is root, or a console that stays
                # logged in: each connection costs its own touch, none outlives
                # its command, and the agent stays here, since nothing there
                # runs sudo. The TVs join them below by their LAN names.
                unshared = [
                  "consrv"
                  "hass"
                ]
                ++ inventory.roles.kvm
                ++ inventory.roles.jump;
                # Every other role holder multiplexes.
                machines = lib.filter (m: !(lib.elem m unshared)) (
                  lib.concatLists (lib.attrValues inventory.roles)
                );
                # What the daemon on a host wants beyond the name: root on
                # the appliances, and on the jump role's machines the port of
                # the dropbear instance kept for keys (openwrt/default.nix).
                login =
                  host:
                  lib.optionalString (lib.elem host (inventory.roles.kvm ++ inventory.roles.jump)) "  User root\n"
                  + lib.optionalString (lib.elem host inventory.roles.jump) "  Port ${toString (import ../../openwrt/dropbear.nix).port}\n";
                # The serial consoles the KVM's consrv serves, each opened by
                # logging in as its name (pikvm/default.nix).
                consoles =
                  lib.attrNames
                    (import ../inventory/consoles.nix {
                      inherit lib;
                      inventory = import ../inventory;
                    }).pikvm;
                consoleAlias = c: ''
                  Host console-${c}
                    HostName consrv.${inventory.tailnetDomain}
                    User ${c}
                '';
                # dev0 neighbors from the inventory, reached over the dev
                # VLAN by their LAN names, minus this container itself.
                neighbors = lib.filter (n: n != "linuxdev") (map (h: h.name) dev0.hosts);
                shortName = n: lib.head (lib.splitString "." n);
                # The LG TVs lgtv/deploy manages, by both names ssh may be
                # given: the inventory name and the LAN name it resolves to.
                tvs = (import ../../lgtv/hosts.nix).hosts;
                tvNames = tv: "${tv} ${inventory.hosts.${tv}.dnsName}.${inventory.domain}";
                # The Windows PCs windows/deploy manages.
                pcs = (import ../../windows/hosts.nix).hosts;
              in
              # ssh takes the first value for each option, so the unshared
              # hosts precede the tailnet-wide block.
              ''
                Host ${lib.concatMapStringsSep " " tailnet unshared} console-* ${
                  lib.concatMapStringsSep " " tvNames tvs
                } *.iot.${inventory.domain}
                  ControlMaster no
                  ControlPath none
                  ForwardAgent no

                # Home Assistant's Terminal & SSH add-on (see
                # nixos/ssh-keys.nix for the keys it accepts).
                Host ${tailnet "hass"}
                  User root

                # The Windows build of OpenSSH offers no post-quantum key
                # exchange, so ssh's warning about it is noise.
                Host ${lib.concatMapStringsSep " " tailnet pcs}
                  WarnWeakCrypto no-pq-kex

                Host ${lib.concatStringsSep " " (machines ++ pcs)} *.${inventory.tailnetDomain}
                  ControlMaster auto
                  ControlPath ~/.ssh/cm-%r@%h:%p
                  ControlPersist 1h
                  # sudo on the machines challenges the forwarded agent's
                  # FIDO2 keys in place of a password.
                  ForwardAgent yes
              ''
              + lib.concatMapStrings tailnetAlias (unshared ++ machines ++ pcs)
              + lib.concatMapStrings consoleAlias consoles
              # The TVs are root over dropbear with the FIDO2 keys alone (see
              # lgtv/README.md). Their dropbear has no post-quantum key
              # exchange, so ssh's warning about it is noise.
              + lib.concatMapStrings (tv: ''
                Host ${tv}
                  HostName ${inventory.hosts.${tv}.dnsName}.${inventory.domain}
              '') tvs
              + ''
                Host ${lib.concatMapStringsSep " " tvNames tvs} *.iot.${inventory.domain}
                  User root
                  WarnWeakCrypto no
              ''
              # dev0 neighbors authenticate with the dedicated dev0 key (see
              # devSSHKey), touch-free; IdentitiesOnly keeps the forwarded
              # agent's FIDO2 keys out of authentication, though the agent is
              # still forwarded so sudo can challenge them. dev0 is untrusted
              # and gets no answers for the dev DNS records, so neighbors
              # resolve over mDNS as <name>.local; the *.local pattern also
              # covers ephemeral containers with no inventory entry.
              + lib.concatMapStrings (n: ''
                Host ${shortName n}
                  HostName ${shortName n}.local
              '') neighbors
              + ''
                Host ${lib.concatStringsSep " " (map shortName neighbors)} *.local
                  ForwardAgent yes
                  IdentityFile ${devSSHKey}
                  IdentitiesOnly yes
              '';

            # Per-repository dev shells (e.g. bgpdev's nix flake) activated on
            # cd via direnv, with nix-direnv caching the flake evaluation.
            # Skip the wall of exported variables on each activation; loading
            # notices and errors still print.
            programs.direnv = {
              enable = true;
              nix-direnv.enable = true;
              settings.global.hide_env_diff = true;
            };

            # Let the VS Code Remote-SSH server, which VS Code downloads as a
            # prebuilt dynamically linked binary, run on NixOS.
            programs.nix-ld = {
              enable = true;
              libraries = with pkgs; [
                stdenv.cc.cc.lib
                zlib
              ];
            };
          }
        ]
        {
          # Tailscale needs /dev/net/tun and CAP_NET_ADMIN.
          enableTun = true;

          # The dev0 SSH private key, for this container only.
          bindMounts.${devSSHKey} = {
            hostPath = config.sops.secrets."dev/ssh_key".path;
            isReadOnly = true;
          };

          # The internal dn42 link, a second veth onto the VLAN's bridge
          # (see networking.nix); the container sees it under this name.
          extraVeths.${dn42.ifname}.hostBridge = "br-dn42i-dev0";

          # The IS-IS lab link, a veth onto the lab bridge (see
          # networking.nix).
          extraVeths.${isisLab.linuxdev.ifname}.hostBridge = "br-isis-lab";

          # The link from the router to lasthop (see networking.nix).
          extraVeths.isis-azo.hostBridge = "br-isis-lasthop";

          # Stated again rather than left to the default above: this one
          # holds the agent sessions, so a change to that default must not
          # quietly start restarting it out from under them.
          restartIfChanged = false;
        };

    frrdev =
      devContainer "frrdev" "11"
        [
          {
            services.frr = {
              bgpd.enable = true;
              bfdd.enable = true;
              isisd.enable = true;
              configFile = frrConfigFile;
            };

            # vtysh's write memory has watchfrr, inside this unit, replace
            # /etc/frr/frr.conf with the running config, which the next
            # start would read. Read-only here, so a restart always loads
            # the rendered config above.
            systemd.services.frr.serviceConfig.ReadOnlyPaths = [ "/etc/frr" ];

            # The IS-IS lab link; see isisLab above.
            systemd.network.networks."20-${isisLab.frrdev.ifname}" = {
              matchConfig.Name = isisLab.frrdev.ifname;
              address = [
                isisLab.frrdev.addr6
                isisLab.frrdev.addr4
              ];
              linkConfig = {
                MTUBytes = toString isisLab.mtu;
                RequiredForOnline = "no";
              };
              networkConfig.IPv6AcceptRA = false;
            };

            # vtysh access for the user, plus the frr group so agents can
            # read frr-owned files (logs and the like) without sudo.
            users.users.${user}.extraGroups = [
              "frrvty"
              "frr"
            ];

            # Agents in this container operate FRR unattended, and sudo's
            # FIDO2 touch (or password) is unavailable to them. Allow daemon
            # lifecycle control of frr alone without authentication; the
            # verbs are enumerated so nothing interactive (e.g. systemctl
            # edit) rides along.
            security.sudo.extraRules = [
              {
                users = [ user ];
                commands =
                  lib.concatMap
                    (
                      verb:
                      map
                        (unit: {
                          command = "/run/current-system/sw/bin/systemctl ${verb} ${unit}";
                          options = [ "NOPASSWD" ];
                        })
                        [
                          "frr"
                          "frr.service"
                        ]
                    )
                    [
                      "start"
                      "stop"
                      "restart"
                      "reload"
                    ];
              }
            ];
          }
        ]
        {
          bindMounts.${frrConfigFile} = {
            hostPath = config.sops.templates."frr.conf".path;
            isReadOnly = true;
          };

          # The IS-IS lab link, a second veth onto the lab bridge (see
          # networking.nix).
          extraVeths.${isisLab.frrdev.ifname}.hostBridge = "br-isis-lab";
        };
  };

  sops.templates."frr.conf" = {
    content = frrConfig;
    mode = "0444";
    restartUnits = [ "container@frrdev.service" ];
  };

  # Owned by the admin user (uid 1000, the user in the containers as well) so
  # ssh inside linuxdev can read it through the bind mount.
  sops.secrets."dev/ssh_key".owner = config.homelab.user;
}
