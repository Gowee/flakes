{ config, lib, pkgs, infraDomain, ... }:

{
  networking.hostName = "nium0";
  networking.domain = infraDomain;
  time.timeZone = "Asia/Taipei";
  system.stateVersion = "25.11";

  boot.loader.grub = {
    enable = true;
    configurationLimit = 2;
  };

  boot.kernelParams = [ "panic=1" "sysrq=0" ];

  boot.kernel.sysctl = {
    "net.ipv4.tcp_syncookies" = true;
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv6.conf.all.accept_redirects" = 0;
    "net.ipv6.conf.default.accept_redirects" = 0;
    "kernel.kexec_load_disabled" = 1;
    "kernel.kptr_restrict" = 2;
    "kernel.dmesg_restrict" = 1;
    "kernel.perf_event_paranoid" = 3;
    "kernel.core_pattern" = "|/bin/false";
  };

  security.lockKernelModules = true;

  sops = {
    defaultSopsFile = ./secrets.yaml;
    age = {
      keyFile = "/run/sops.key";
      generateKey = false;
    };
    useSystemdActivation = true;
  };

  keywa-sops = {
    enable = true;
    secretId = "nium0-sops";
  };

  # Use dedicated IPSec key from host secrets.yaml, not shared gravity module key
  sops.secrets.ipsec = lib.mkForce {
    sopsFile = ./secrets.yaml;
  };

  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
    priority = 100;
  };

  environment.systemPackages = with pkgs; [
    # future host-specific packages
  ];

  services.vnstat.enable = true;

  services.journald.settings.Journal = {
    Storage = "persistent";
    SystemMaxUse = "200M";
    SystemKeepFree = "100M";
    RuntimeMaxUse = "50M";
    MaxRetentionSec = "2weeks";
  };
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

  services.hysteria2.listen = ":443";

  services.gravity = {
    enable = true;
    reload.enable = true;
    sync.enable = true;
    divi = {
      enable = true;
      prefix = "2a0c:b641:69c:fb54:0:4::/96";
      oif = "eth0";
    };
    srv6 = {
      enable = true;
      prefix = "2a0c:b641:69c:fb5";
    };
    address = [ "2a0c:b641:69c:fb50::1/128" ];
    bird = {
      enable = true;
      prefix = "2a0c:b641:69c:fb50::/60";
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

  networking.firewall.enable = false;
  systemd.network.enable = true;
  systemd.network.networks.lo = {
    matchConfig.Name = "lo";
    address = [ "172.245.120.41/32" ];
  };

  systemd.services."serial-getty@ttyS0".enable = false;
  systemd.services."serial-getty@ttyS1".enable = false;
  systemd.services."serial-getty@ttyS2".enable = false;
  systemd.services."serial-getty@ttyS3".enable = false;
  systemd.services."getty@tty1".enable = false;
  systemd.services.rescue.enable = false;
  systemd.services.emergency.enable = false;
  systemd.services.systemd-sulogin.enable = false;
  systemd.services."debug-shell.service".enable = false;

  # TODO(cleanup): Remove this temporary unit (and /persist/oci/scripts/arm-watch.sh)
  # once OCI A1.Flex instance `arm-free-01` has been provisioned.
  systemd.services.oci-arm-watch = {
    description = "Temporary OCI A1.Flex capacity retry watcher";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = "/persist/oci/scripts/arm-watch.sh";
    path = with pkgs; [ bash coreutils curl gnugrep ];
    serviceConfig = {
      Type = "simple";
      WorkingDirectory = "/persist/oci";
      ExecStart = "${pkgs.bash}/bin/bash /persist/oci/scripts/arm-watch.sh";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };

  # keywa-sops fetches /run/sops.key after network-online.target, so setupSecretsForUsers
  # (neededForUsers = true) cannot run during early boot. Apply root_hash after
  # sops-install-secrets.service succeeds instead.
  sops.secrets.root_hash = {
    sopsFile = ./secrets.yaml;
    restartUnits = [ "set-root-rescue-password.service" ];
  };
  users.users.root.hashedPassword = "!";
  systemd.services.set-root-rescue-password = {
    description = "Apply sops-managed root rescue password hash";
    after = [ "sops-install-secrets.service" ];
    requires = [ "sops-install-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "set-root-rescue-password" ''
        set -euo pipefail
        printf 'root:%s\n' "$(${pkgs.coreutils}/bin/cat ${config.sops.secrets.root_hash.path})" \
          | ${pkgs.shadow}/bin/chpasswd -e
      '';
    };
  };
  users.users.root.openssh.authorizedKeys.keys = [
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOVTLe5ElQ9zegq5F99LWvi4S5YlH5J0tut+Jxwp/FaNZmgSK6uEY7ySu4r/dKn+dwIwHEej152BMZO2/hGjhmw="
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICBDijuXohDJEgkv9izzEGJ1vLx/4sSs00aDq3RAI7bj"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPKJtITC6SV5Og1+G9qNkqbAojHCtuxi+4GKRMMW+yHl"
  ];
  users.mutableUsers = false;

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
