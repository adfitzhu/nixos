# Guest-only module, not a host directory. The caller must import the flake
# inputs microvm.nixosModules.microvm and hermes-agent.nixosModules.default
# in the guest nixosSystem and use that flake for microvm.vms.<name>.flake.
{ config, lib, pkgs, ... }:

let
  stateDir = "/var/lib/hermes";
  rwStore = "/nix/.rw-store";
  envFile = "${stateDir}/.hermes/.env";
  webAuthFile = "${stateDir}/.hermes/webapp-auth.env";
  hermesPackage = config.services.hermes-agent.package;
  webAuthHelper = pkgs.writeShellScriptBin "hermes-webapp-auth" ''
    export HERMES_HOME=${lib.escapeShellArg "${stateDir}/.hermes"}
    export HERMES_BUNDLED_PLUGINS=${lib.escapeShellArg "${hermesPackage}/share/hermes-agent/plugins"}
    exec ${hermesPackage.hermesVenv}/bin/python3 ${../utils/hermes-webapp-auth.py} "$@"
  '';
  proxyUrl = "http://10.77.0.1:4000/v1";
  localAuxiliary = { provider = "main"; model = "local-agent"; };
  envPreflight = pkgs.writeShellScript "hermes-env-preflight" ''
    if [ ! -s ${lib.escapeShellArg envFile} ] || [ ! -r ${lib.escapeShellArg envFile} ]; then
      echo 'hermes-agent: provision a readable, nonempty runtime .env on the state volume' >&2
      exit 1
    fi
    if [ -z "''${OPENAI_API_KEY:-}" ]; then
      echo 'hermes-agent: OPENAI_API_KEY is missing from the runtime .env' >&2
      exit 1
    fi
  '';
in
{
  networking.hostName = "hermes-vm";
  system.stateVersion = "26.05";
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  microvm = {
    guest.enable = true;
    hypervisor = "qemu";
    vcpu = 4;
    mem = 8192;
    storeOnDisk = true;
    writableStoreOverlay = rwStore;
    shares = [ ];
    volumes = [{
      image = "hermes-state.img";
      label = "hermes-state";
      mountPoint = rwStore;
      size = 98304; # MiB; only used when creating a new image.
      autoCreate = true;
      fsType = "ext4";
    }];
    interfaces = [{
      type = "tap";
      id = "vm-hermes";
      mac = "02:00:00:77:00:02";
    }];
  };

  # The ext4 volume also supplies overlay upper/work directories. The two
  # bind sources must exist before stage 1 mounts them and before activation
  # writes Hermes state. Keep them outside the overlay's store/work dirs.
  # Existing images are NOT resized or reformatted by autoCreate. Check image
  # size, filesystem, label, free host space and backups before first boot or
  # migration. One shared filesystem means store growth can fill agent state.
  boot.initrd.systemd.enable = true;
  # Stage 1 runs before the guest store overlay is mounted.
  boot.initrd.systemd.storePaths = [ pkgs.util-linux.bin ];
  boot.initrd.systemd.services.hermes-storage-preflight = {
    description = "Prepare persistent Hermes and Nix state directories";
    requiredBy = [ "sysroot-var-lib-hermes.mount" "sysroot-nix-var-nix.mount" ];
    before = [ "sysroot-var-lib-hermes.mount" "sysroot-nix-var-nix.mount" ];
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = "/sysroot${rwStore}";
    };
    serviceConfig.Type = "oneshot";
    script = ''
      set -eu
      root=/sysroot${rwStore}
      ${pkgs.util-linux}/bin/mountpoint -q "$root" || { echo 'Hermes storage is not mounted' >&2; exit 1; }
      for dir in hermes nix-var; do
        if [ -L "$root/$dir" ] || { [ -e "$root/$dir" ] && [ ! -d "$root/$dir" ]; }; then
          echo "Invalid Hermes storage directory: $root/$dir" >&2
          exit 1
        fi
        mkdir -p "$root/$dir"
      done
    '';
  };
  fileSystems = {
    ${stateDir} = {
      device = "${rwStore}/hermes";
      fsType = "none";
      options = [ "bind" ];
      depends = [ rwStore ];
      neededForBoot = true;
    };
    "/nix/var/nix" = {
      device = "${rwStore}/nix-var";
      fsType = "none";
      options = [ "bind" ];
      depends = [ rwStore ];
      neededForBoot = true;
    };
  };

  networking = {
    useDHCP = false;
    usePredictableInterfaceNames = false;
    enableIPv6 = false;
    interfaces.eth0.ipv4.addresses = [{ address = "10.77.0.2"; prefixLength = 30; }];
    defaultGateway = { address = "10.77.0.1"; interface = "eth0"; };
    nameservers = [ "1.1.1.1" ];
    nftables.enable = false; # Rules below use the NixOS iptables firewall.
    firewall = {
      enable = true;
      allowPing = false;
      allowedTCPPorts = [ ];
      allowedUDPPorts = [ ];
      extraCommands = ''
        iptables -w -A nixos-fw -i eth0 -s 10.77.0.1/32 -d 10.77.0.2/32 -p tcp --dport 22 -j nixos-fw-accept
        iptables -w -A nixos-fw -i eth0 -s 10.77.0.1/32 -d 10.77.0.2/32 -p tcp --dport 3000:3010 -j nixos-fw-accept
      '';
    };
  };

  # This is adam's dedicated alphanix-to-VM public key. Its private half stays
  # on alphanix and is never made available to the guest.
  security.sudo.enable = false;
  security.doas.enable = false;
  users.users.hermes.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMWnS6pw/qdfBTDUGcOZXul/gY8WfI78NR7WpstP5+2s adam@alphanix-hermes"
  ];
  # The root filesystem is ephemeral; retain the guest's server identity on
  # the volume so a reboot does not silently replace its SSH host key.
  systemd.tmpfiles.rules = [ "d ${rwStore}/ssh 0700 root root - -" ];
  services.openssh = {
    enable = true;
    openFirewall = false;
    hostKeys = [{ path = "${rwStore}/ssh/ssh_host_ed25519_key"; type = "ed25519"; }];
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AllowUsers = [ "hermes" ];
    };
  };

  services.hermes-agent = {
    enable = true;
    stateDir = stateDir;
    container.enable = false;
    addToSystemPackages = true;
    # extraPackages is included in both the gateway PATH and the login profile.
    extraPackages = with pkgs; [
      (python3.withPackages (ps: [ ps.pip ps.virtualenv ]))
      nodejs gcc gnumake pkg-config chromium
      git curl wget jq yq-go ripgrep fd unzip ffmpeg imagemagick sqlite tmux
    ];
    settings = {
      model = {
        provider = "custom";
        default = "local-agent";
        base_url = proxyUrl;
        key_env = "OPENAI_API_KEY";
      };
      auxiliary = {
        vision = localAuxiliary;
        web_extract = localAuxiliary;
        tts_audio_tags = localAuxiliary;
        title_generation = localAuxiliary;
        session_search = localAuxiliary;
        compression = localAuxiliary;
        background_review = localAuxiliary;
        curator = localAuxiliary;
        moa_reference = localAuxiliary;
      };
      approvals.mode = "manual";
      terminal.backend = "local";
      memory = { memory_enabled = true; user_profile_enabled = true; };
      platform_toolsets.cli = [ "terminal" "file" "web" "browser" "memory" "delegation" "cronjob" "skills" "todo" "session_search" ];
      cron.require_restart_safe_scope = true;
      browser.executable_path = lib.getExe pkgs.chromium;
      # The external URL engages the auth gate even on a loopback listener.
      webapp = {
        enabled = true;
        host = "127.0.0.1";
        port = 9120;
        public_url = "https://alphanix.tail6cb4.ts.net";
      };
    };
  };

  # Both systemd and the shared CLI use the same runtime-only .env. The file
  # must be provisioned on the volume; it is deliberately not a Nix path.
  environment.variables.OPENAI_BASE_URL = proxyUrl;
  environment.systemPackages = [ webAuthHelper ];
  systemd.services.hermes-agent = {
    unitConfig.RequiresMountsFor = [ stateDir "/nix/var/nix" ];
    environment.OPENAI_BASE_URL = proxyUrl;
    serviceConfig.EnvironmentFile = [ "-${envFile}" webAuthFile ];
    # Separate ExecStartPre from the upstream user-bus preStart script.
    serviceConfig.ExecStartPre = lib.mkBefore [ "${envPreflight}" "${webAuthHelper}/bin/hermes-webapp-auth preflight" ];
  };
}