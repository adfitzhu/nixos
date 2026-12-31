{ config, pkgs, lib, unstable, zennotes, hermes-agent, ... }:
{
  imports = [
    ../../bundles/desktop.nix
    ../../bundles/server.nix
    ../../bundles/compat-runtime.nix
   # ../../bundles/plasma.nix
    ../../users/adam/user.nix
  #  ../../users/guest/user.nix
  ];


  networking.hostName = "nixtop";
  networking.networkmanager.connectionConfig."connection.mdns" = 2;

  home-manager.backupFileExtension = "hm-bak";

  home-manager.users = {
    adam = import ../../users/adam/home.nix;
  };
  #   services.displayManager.autoLogin = { 
  #   enable = true; 
  #   user = "adam"; 
  # };
  # KDE Plasma 6 with display stability fixes
  services.desktopManager.plasma6.enable = true;
  
  # Display manager configuration
  services.displayManager = {
    sddm.enable = true;
    sddm.wayland.enable = true;
  };

  # Kernel choice:
  # boot.kernelPackages = unstable.linuxPackages_zen;       # Newest zen
  # boot.kernelPackages = unstable.linuxPackages_lqx;     # Gaming optimized
  # boot.kernelPackages = pkgs.linuxPackages_zen;       # Stable zen
  # boot.kernelPackages = unstable.linuxPackages_latest;  # Bleeding edge (may have issues) 

  # Mount NFS share from alphanix
  # fileSystems."/cloud" = {
  #   device = "192.168.1.20:/";
  #   fsType = "nfs4";
  #   options = [ "_netdev" "nofail" "soft" "timeo=5" "retrans=2" "actimeo=1" ];
  # };


  environment.systemPackages = with pkgs; [ 
    pkgs.orca-slicer
    pkgs.high-tide
    pkgs.clonehero
    pkgs.piper
    pkgs.libratbag
    pkgs.android-tools
    pkgs.thunderbird
    hermes-agent.packages.${pkgs.system}.desktop
    unstable.opencode
    unstable.opencode-desktop
    zennotes.packages.${pkgs.system}.zennotes-desktop
    nodejs
     ];

  services.ratbagd.enable = true;
  services.teamviewer.enable = true;

  # Android container runtime
  virtualisation.waydroid.enable = true;
  # Force Waydroid's network helper onto nftables so it does not depend on
  # legacy ip_tables kernel modules.
  virtualisation.waydroid.package = pkgs.waydroid.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace data/scripts/waydroid-net.sh \
        --replace 'LXC_USE_NFT="false"' 'LXC_USE_NFT="true"'
    '';
  });
  systemd.services.waydroid-container.path = [ pkgs.nftables ];

  services.flatpak.packages = [
    "com.usebottles.bottles"
    "com.heroicgameslauncher.hgl"
    "com.discordapp.Discord"
    "com.obsproject.Studio"
    "com.github.tchx84.Flatseal"
    "org.freecad.FreeCAD"
  ];

  # Steam configuration
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    localNetworkGameTransfers.openFirewall = true;
    # Use native runtime to avoid slow FHS container setup on every launch
    extraCompatPackages = [ pkgs.proton-ge-bin ];
  };
  hardware.steam-hardware.enable = true;

  # VirtualBox configuration
  virtualisation.virtualbox.host = {
    enable = false;
    enableExtensionPack = true;
  };
    # Prevent KVM from loading so VirtualBox can use VT-x/AMD-V.
  boot.blacklistedKernelModules = [ "kvm" "kvm-intel" ];


  # Hibernate resume — tells the kernel where to find the hibernation image
  boot.resumeDevice = "/dev/disk/by-uuid/cc0e76e7-cbc6-4b63-888b-07e0b3914c04";

  # Suspend-then-hibernate on lid close
  # logind handles the lid switch and triggers the suspend-then-hibernate target
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend-then-hibernate";
     HandleLidSwitchExternalPower = "suspend";
  };

  # After this delay in suspend, systemd will transition to hibernate
  systemd.sleep.settings.Sleep = {
    HibernateDelaySec = "30min";
  };


  # Fingerprint reader configuration
  services.fprintd.enable = true;
  security.pam.services = {
    sudo.fprintAuth = false;
    sddm.fprintAuth = true;
  };

  # Push /home snapshots to webserver weekly
  # Reuses snapshots already created by the 'home' instance in desktop.nix.
  # Requires: SSH key at /var/lib/btrbk/.ssh/btrbk_rsa (generate once, then add
  # the public key to webserver's users.users.btrbk.openssh.authorizedKeys.keys).
  services.btrbk.instances = {
    "home-to-webserver" = {
      onCalendar = "weekly";
      settings = {
        timestamp_format = "long";
        snapshot_create = "no";
        target_preserve_min = "1w";
        target_preserve = "4w 6m 2y";
        incremental = "yes";

        backend_remote = "btrfs-progs-sudo";
        ssh_identity = "/var/lib/btrbk/.ssh/btrbk_rsa";
        ssh_user = "btrbk";

        volume = {
          "/home" = {
            snapshot_dir = ".snapshots";
            subvolume = ".";
            target = "ssh://192.168.1.10/mnt/backup-hdd/nixtop/snapshots/home";
          };
        };
      };
    };
  };

  # SSH key directory for btrbk push (generate key once as root, then authorize on webserver)
  systemd.tmpfiles.rules = [
    "d /var/lib/btrbk/.ssh 0700 btrbk btrbk -"
  ];

  # Allow btrbk user to run btrfs commands via sudo
  security.sudo.extraRules = [
    {
      users = [ "btrbk" ];
      commands = [
        { command = "${pkgs.btrfs-progs}/bin/btrfs"; options = [ "NOPASSWD" ]; }
        { command = "/run/current-system/sw/bin/btrfs";  options = [ "NOPASSWD" ]; }
      ];
    }
  ];

  systemd.services.my-auto-upgrade = {
    description = "Custom NixOS auto-upgrade (host-specific)";
    serviceConfig.Type = "oneshot";
    script = ''
      set -euxo pipefail
  ${pkgs.nixos-rebuild}/bin/nixos-rebuild switch --upgrade --refresh --flake github:adfitzhu/nixos#nixtop --no-write-lock-file --impure
    '';
  };
  systemd.timers.my-auto-upgrade = {
    description = "Run custom NixOS auto-upgrade weekly (host-specific)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      Persistent = true;
    };
  };


}
