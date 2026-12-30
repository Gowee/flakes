{ config, lib, pkgs, modulesPath, infraDomain, ... }:

{
  imports = [
    ./hardware-configuration.nix
    (modulesPath + "/profiles/minimal.nix")
  ];

  # ── Identity & locale ───────────────────────────────────────────────────
  networking.hostName = "pi0";
  networking.domain = "lan";
  networking.firewall.enable = false;
  time.timeZone = "Asia/Shanghai";
  i18n.supportedLocales = [ "en_US.UTF-8/UTF-8" ];

  # ── Bootloader: U-Boot + extlinux on /boot (FAT32 FIRMWARE partition) ───
  boot.loader.grub.enable = false;
  boot.loader.systemd-boot.enable = false;
  boot.loader.generic-extlinux-compatible = {
    enable = true;
    configurationLimit = 2;
  };

  # Override common.nix's linuxPackages_latest for reliable Pi 3B support & smaller cross-build.
  boot.kernelPackages = lib.mkForce pkgs.linuxPackages;
  boot.consoleLogLevel = lib.mkDefault 7;
  boot.kernelParams = [
    "console=ttyS1,115200n8"
    "console=ttyAMA0,115200n8"
    "console=tty0"
  ];

  # ── zram swap (zstd) ────────────────────────────────────────────────────
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
    priority = 100;
  };

  # ── Minimal footprint (1 GiB RAM, remote cross-build) ───────────────────
  modules.common.minimal = true;
  fonts.fontconfig.enable = false;
  systemd.oomd.enable = false;
  services.vnstat.package = pkgs.vnstat.override { withImageOutput = false; };
  system.tools.nixos-rebuild.enable = false;
  system.disableInstallerTools = true;

  # Replace fishMinimal (~78 MiB closure) with zsh (~9 MiB delta).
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
  };
  users.defaultUserShell = lib.mkForce pkgs.zsh;
  users.users.root.shell = lib.mkForce pkgs.zsh;
  systemd.tmpfiles.rules = [
    "f /root/.zshrc 0644 root root - #"
  ];

  nix.settings = {
    max-jobs = 0;
    min-free = 0;
    # On btrfs with compress-force=zstd and max-jobs = 0, hardlink dedup adds metadata writes
    # for little gain; nix.gc handles reclaiming unused store paths.
    auto-optimise-store = lib.mkForce false;
  };
  nix.gc = {
    dates = lib.mkForce "weekly";
    options = lib.mkForce "-d";
  };

  # Batch ordinary dirty page-cache writes to reduce SD card metadata churn.
  boot.kernel.sysctl = {
    "vm.dirty_writeback_centisecs" = 6000;
    "vm.dirty_expire_centisecs" = 6000;
    "vm.vfs_cache_pressure" = 50;
  };

  # Disable vnstat (beszel already reports network metrics) so /persist stays nearly write-free.
  services.vnstat.enable = lib.mkForce false;

  # Keep logs in RAM to avoid wearing out the aging SD card.
  services.journald.settings.Journal = {
    Storage = lib.mkForce "volatile";
    RuntimeMaxUse = lib.mkForce "32M";
  };

  # Ship journal entries to VictoriaLogs on nah0 via the LAN gateway's Gravity SNAT.
  # systemd-journal-upload automatically appends `/upload` to URL.
  # State cursor stays on tmpfs `/`, so this adds zero SD card writes.
  services.journald.upload = {
    enable = true;
    settings.Upload = {
      URL = "http://[2a0c:b641:69c:faf0::1]:9428/insert/journald";
      Compression = "zstd:4 lz4:2";
      NetworkTimeoutSec = "60s";
    };
  };

  # ── Users & SSH ─────────────────────────────────────────────────────────
  users.mutableUsers = false;
  # Intended: empty root password for local physical TTY recovery (SSH remains key-only).
  users.users.root.initialHashedPassword = "";
  users.users.root.openssh.authorizedKeys.keys = [
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOVTLe5ElQ9zegq5F99LWvi4S5YlH5J0tut+Jxwp/FaNZmgSK6uEY7ySu4r/dKn+dwIwHEej152BMZO2/hGjhmw="
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICBDijuXohDJEgkv9izzEGJ1vLx/4sSs00aDq3RAI7bj"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPKJtITC6SV5Og1+G9qNkqbAojHCtuxi+4GKRMMW+yHl"
  ];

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

  # ── SOPS & Beszel ───────────────────────────────────────────────────────
  sops.age = {
    keyFile = "/persist/var/lib/sops.key";
    generateKey = false;
  };
  # modules/beszel derives HUB_URL from networking.domain ("lan" on pi0).
  services.beszel.agent.environment.HUB_URL = lib.mkForce "https://beszel.${infraDomain}";

  # ── Impermanence (/ is tmpfs; only /persist and /nix live on btrfs) ────
  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      "/var/lib/nixos"
    ];
    files = [
      "/etc/machine-id"
    ];
  };

  system.stateVersion = "26.11";
}
