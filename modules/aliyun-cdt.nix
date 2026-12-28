# Shared baseline profile for minimal Aliyun CDT ECS instances (tyo3, tyo4, tyo5, tyo6):
#   - 2C / 0.5 GiB (ecs.e-c4m1.large), sub-1 GiB BIOS GRUB + btrfs disko image
#   - Impermanence (tmpfs / + /persist) with online first-boot disk expansion
#   - IPv4 DHCP only, gowee-isolated Gravity overlay, 195 GiB hourly-max traffic-cap
#
# Per-host configuration.nix only needs:
#   - networking.hostName, system.stateVersion
#   - sops.defaultSopsFile + sops.secrets.ipsec
#   - services.gravity.{divi.{prefix,anycastMetric},srv6.prefix,address,bird.prefix}
{ config, lib, pkgs, modulesPath, specialArgs, infraDomain, ... }:

{
  imports = with specialArgs; [
    (modulesPath + "/profiles/minimal.nix")
    self.nixosModules.cachix
    self.nixosModules.gravity
    self.nixosModules.ftcp-tcx
    self.nixosModules.common
    self.nixosModules.beszel
    self.nixosModules.traffic-cap
    self.nixosModules.nix-maintenance
    self.nixosModules.config-revision
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
  ];

  # ── Identity & locale ─────────────────────────────────────────────────
  networking.domain = infraDomain;
  time.timeZone = lib.mkDefault "Asia/Taipei";
  i18n.supportedLocales = [ "en_US.UTF-8/UTF-8" ];

  # ── Bootloader — GRUB on BIOS (GPT + EF02) ────────────────────────────
  boot.loader.grub.enable = true;
  boot.loader.grub.configurationLimit = lib.mkForce 1;
  boot.loader.grub.splashImage = null;

  # ── Kernel & zram swap ────────────────────────────────────────────────
  # Virtio-only Aliyun ECS stage-1; add nvme/atkbd if instance hardware changes.
  boot.initrd.includeDefaultModules = false;
  boot.initrd.availableKernelModules = [
    "virtio_pci"
    "virtio_net"
    "virtio_blk"
  ];

  boot.kernel.sysctl = {
    "net.ipv4.tcp_syncookies" = true;
    # Cap conntrack on 0.5 GiB RAM (kernel auto-sizes 3584 buckets at boot).
    "net.netfilter.nf_conntrack_max" = 32768;
    "net.netfilter.nf_conntrack_buckets" = 8192;
  };

  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
    priority = 100;
  };

  # ── Disko: GPT + BIOS + btrfs (no LUKS), sub-1 GiB image ──────────────
  # Use compress-force=zstd on @boot as well as @nix (GRUB 2.14 supports btrfs zstd).
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/vda";
        imageSize = lib.mkDefault "950M";
        content = {
          type = "gpt";
          partitions = {
            boot = {
              size = "1M";
              type = "EF02";
            };
            root = {
              size = "100%";
              content = {
                type = "btrfs";
                extraArgs = [ "-f" "-m" "single" ];
                subvolumes = {
                  "/@boot" = {
                    mountOptions = [ "compress-force=zstd" "noatime" ];
                    mountpoint = "/boot";
                  };
                  "/@nix" = {
                    mountOptions = [ "compress-force=zstd" "noatime" ];
                    mountpoint = "/nix";
                  };
                  "/@persist" = {
                    mountOptions = [ "compress=zstd" ];
                    mountpoint = "/persist";
                  };
                };
              };
            };
          };
        };
      };
    };
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = [ "size=384M" "mode=755" "nodev" "nosuid" ];
    };
  };

  swapDevices = [ ];
  fileSystems."/persist".neededForBoot = true;

  # Relocate GPT backup header to end of target disk, grow partition 2 online, and resize btrfs.
  systemd.services.expand-disk = {
    description = "Expand btrfs partition and filesystem on first boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    unitConfig.ConditionFirstBoot = "yes";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "expand-disk" ''
        set -eu
        ${pkgs.util-linux}/bin/sfdisk --relocate gpt-bak-std /dev/vda || true
        echo ", +" | ${pkgs.util-linux}/bin/sfdisk --no-reread -N 2 /dev/vda || true
        ${pkgs.util-linux}/bin/partx -u /dev/vda || true
        ${pkgs.btrfs-progs}/bin/btrfs filesystem resize max /persist
      '';
    };
  };

  # ── SOPS ──────────────────────────────────────────────────────────────
  sops.age = {
    keyFile = "/persist/var/lib/sops.key";
    generateKey = false;
  };

  # ── Minimal footprint & remote-build tuning ───────────────────────────
  modules.common.minimal = lib.mkDefault true;
  fonts.fontconfig.enable = false; # SSH UTF-8 uses glibc locales, not fontconfig
  systemd.oomd.enable = false; # rely on kernel OOM + zram on 0.5 GiB VM
  security.sudo.enable = false;
  services.vnstat.package = pkgs.vnstat.override { withImageOutput = false; };
  environment.systemPackages = with pkgs; [
    amp
    zsh-completions
  ];

  # Replace fishMinimal (~78 MiB closure) with OOBE zsh (~9 MiB delta).
  programs.fish.enable = lib.mkForce false;
  programs.zsh = {
    enable = true;
    enableCompletion = true;
    autosuggestions.enable = true;
    syntaxHighlighting.enable = true;
    disableCompInitDumpFile = true;
    setOptions = [
      "AUTO_CD"
      "HIST_IGNORE_DUPS"
      "HIST_IGNORE_SPACE"
      "SHARE_HISTORY"
    ];
    interactiveShellInit = ''
      zstyle ':completion:*' menu select
      zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'
      autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
      zle -N up-line-or-beginning-search
      zle -N down-line-or-beginning-search
      [[ -n "''${terminfo[kcuu1]-}" ]] && bindkey "''${terminfo[kcuu1]}" up-line-or-beginning-search
      [[ -n "''${terminfo[kcud1]-}" ]] && bindkey "''${terminfo[kcud1]}" down-line-or-beginning-search
      bindkey '^[[1;5C' forward-word
      bindkey '^[[1;5D' backward-word
    '';
  };
  users.defaultUserShell = lib.mkForce pkgs.zsh;
  users.users.root.shell = lib.mkForce pkgs.zsh;
  # Suppress zsh-newuser-install prompt on stateless tmpfs /root.
  systemd.tmpfiles.rules = [
    "f /root/.zshrc 0644 root root - #"
  ];

  # Managed remotely via Colmena with max-jobs = 0; omit python3-heavy rebuild/installer tools.
  system.tools.nixos-rebuild.enable = false;
  system.disableInstallerTools = true;

  nix.settings = {
    max-jobs = 0;
    "min-free" = 0;
  };

  nix.gc = {
    dates = lib.mkForce "daily";
    options = lib.mkForce "-d";
  };

  services.journald.settings.Journal = {
    Storage = "persistent";
    SystemMaxUse = lib.mkForce "16M";
    SystemKeepFree = lib.mkForce "300M";
    RuntimeMaxUse = lib.mkForce "20M";
    MaxRetentionSec = lib.mkForce "1week";
  };

  # ── Services ──────────────────────────────────────────────────────────
  services.openssh = {
    enable = true;
    hostKeys = [
      {
        type = "rsa";
        bits = 4096;
        path = "/persist/etc/ssh/ssh_host_rsa_key";
      }
      {
        type = "ed25519";
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
      }
      {
        type = "mldsa44-ed25519";
        path = "/persist/etc/ssh/ssh_host_mldsa44_ed25519_key";
      }
    ];
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  services.gravity = {
    enable = true;
    reload.enable = true;
    sync.enable = true;
    divi = {
      enable = true;
      oif = "eth0";
      anycastPrefix = "2a0c:b641:69c:fb44:a:4::/96";
    };
    srv6.enable = true;
    bird = {
      enable = true;
      rxcost = 16;
    };
    ipsec = {
      enable = true;
      organization = "gowee-isolated";
      commonName = config.networking.hostName;
      port = 13000;
      interfaces = [ "eth0" ];
      endpoints = [
        { serialNumber = "0"; addressFamily = "ip4"; }
        { serialNumber = "1"; addressFamily = "ip6"; }
      ];
    };
  };

  services.ftcp-tcx =
    let
      allPeers = {
        tyo2 = "216.23.121.85";
        tyo3 = "8.211.136.97";
        tyo4 = "47.91.24.22";
        tyo5 = "47.91.3.119";
        tyo6 = "8.216.110.61";
      };
    in
    {
      enable = true;
      interface = "eth0";
      localPort = 13000;
      maxOuterMtu = 1500;
      ingressMode = "xdp"; # falls back to TCX-L2 on Aliyun virtio_net
      strictIngress = false;
      trackAck = true;
      useXtChecksum = false;
      srcIpv4 = null; # auto-read DHCP IPv4 from eth0
      peers = lib.mapAttrsToList (_: ip: { inherit ip; port = 13000; }) (
        lib.filterAttrs (name: _: name != config.networking.hostName) allPeers
      );
      dynamicPeerCNs = [ ];
    };

  services.traffic-cap = {
    enable = true;
    interface = "eth0";
    mode = "hourly-max";
    limitGiB = 195;
    rate = "256kbit";
    burst = "16kb";
    userdataFloor.enable = true;
  };

  # ── Network (IPv4 DHCP only; IPv6 kernel stack stays for gravity) ─────
  networking.firewall.enable = false;
  networking.useNetworkd = true;
  networking.useDHCP = false;
  networking.usePredictableInterfaceNames = false;

  systemd.network.networks.ethernet = {
    matchConfig.Name = [ "en*" "eth*" ];
    networkConfig = {
      DHCP = "ipv4";
      IPv6AcceptRA = false;
    };
    linkConfig.RequiredForOnline = true;
  };

  # ── User ──────────────────────────────────────────────────────────────
  users.users.root.hashedPassword = "$6$sHUuTusLRCigrGWD$.JpdnLij7uXpkZ0ORWP3urxfiOdgZD9I.kXJxMnGjLJrz49Bav9npRw.iO64HXbU8f3OX.S7eZ9lrubmyPTUW.";
  users.users.root.openssh.authorizedKeys.keys = [
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOVTLe5ElQ9zegq5F99LWvi4S5YlH5J0tut+Jxwp/FaNZmgSK6uEY7ySu4r/dKn+dwIwHEej152BMZO2/hGjhmw="
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICBDijuXohDJEgkv9izzEGJ1vLx/4sSs00aDq3RAI7bj"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPKJtITC6SV5Og1+G9qNkqbAojHCtuxi+4GKRMMW+yHl"
  ];
  users.mutableUsers = false;

  # ── Impermanence ──────────────────────────────────────────────────────
  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      "/var/lib/gravity"
      "/var/lib/vnstat"
      "/var/lib/nixos"
      "/var/log/journal"
    ];
    files = [
      "/etc/machine-id"
    ];
  };
}
