{ config, lib, pkgs, ... }:
let
  cfg = config.modules.common;
  hasPersist = config.environment ? persistence && config.environment.persistence != { };
  sopsKeyFile = config.sops.age.keyFile or null;
  sopsExclude = lib.optionalString (sopsKeyFile != null && lib.hasPrefix "/persist/" sopsKeyFile)
    "--exclude=${lib.escapeShellArg (lib.removePrefix "/persist/" sopsKeyFile)}";
  persistBackupStream = pkgs.writeShellScript "persist-backup-stream" ''
    set -euo pipefail
    exec 9>/run/persist-backup.lock
    ${pkgs.util-linux}/bin/flock -x 9
    SNAP="/persist/.backup-snap"
    if ${pkgs.btrfs-progs}/bin/btrfs subvolume show "$SNAP" >/dev/null 2>&1; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$SNAP" >/dev/null 2>&1 || true
    elif [ -e "$SNAP" ]; then
      ${pkgs.coreutils}/bin/rm -rf "$SNAP"
    fi
    ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot -r /persist "$SNAP" >/dev/null
    trap '${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$SNAP" >/dev/null 2>&1 || true' EXIT
    ${pkgs.gnutar}/bin/tar --use-compress-program="${pkgs.zstd}/bin/zstd" --numeric-owner --acls --xattrs -cf - -C "$SNAP" \
      --exclude-tag-all=.nobackup \
      --exclude='.backup-snap' \
      ${sopsExclude} \
      --exclude='var/log/journal/*' \
      --exclude='var/cache/*' \
      --exclude='var/lib/systemd/coredump/*' \
      .
  '';
in
{
  options.modules.common = {
    minimal = lib.mkEnableOption "reduced package footprint (omit vim/nmap and use fishMinimal)";
  };

  config = {
    environment.systemPackages = with pkgs; [
      # DNS utility
      ldns

      # Suggested utilities
      htop # interactive process viewer
      # ncdu # disk usage analyzer
      # tshark # terminal-based wireshark
      strace # system call tracer
      lsof # list open files

      tmux
      curl
      # git
      bandwhich
      iperf3
      tcpdump
      mtr
      jq
      conntrack-tools
    ] ++ lib.optionals (!cfg.minimal) [
      nmap
      vim
    ];

    users.users.root.openssh.authorizedKeys.keys = lib.mkIf hasPersist [
      ''restrict,command="${persistBackupStream}" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPi5creQEGfOdStDhCF2eKCVaWcSLycuptTvE0lO0DS9 persist-backup''
    ];

    boot.kernelPackages = pkgs.linuxPackages_latest;
    boot.kernelModules = [
      "nf_conntrack"
      "tcp_bbr"
      "sch_fq"
    ];
    boot.kernel.sysctl = {
      "net.netfilter.nf_conntrack_max" = lib.mkDefault 65536;
      "net.netfilter.nf_conntrack_buckets" = lib.mkDefault 16384;
      "net.core.default_qdisc" = lib.mkDefault "fq";
      "net.ipv4.tcp_congestion_control" = lib.mkDefault "bbr";
      "net.ipv4.tcp_fastopen" = lib.mkDefault 3;
      "net.ipv4.tcp_mtu_probing" = lib.mkDefault 1;
      "net.ipv4.tcp_slow_start_after_idle" = lib.mkDefault 0;
      # https://github.com/quic-go/quic-go/wiki/UDP-Buffer-Sizes
      "net.core.rmem_max" = lib.mkDefault 7500000;
      "net.core.wmem_max" = lib.mkDefault 7500000;
      # zram-backed swap: prefer zram over dropping cache, and disable 8-page readahead.
      "vm.swappiness" = lib.mkDefault 100;
      "vm.page-cluster" = lib.mkDefault 0;
    };

    services.vnstat.enable = true;

    programs.fish = {
      enable = true;
      package = lib.mkIf cfg.minimal (lib.mkDefault pkgs.fishMinimal);
    };

    users.defaultUserShell = lib.mkOverride 900 (if cfg.minimal then pkgs.fishMinimal else pkgs.fish);
    users.users.root.shell = lib.mkOverride 900 (if cfg.minimal then pkgs.fishMinimal else pkgs.fish);
  };
}
