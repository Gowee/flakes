{ config, lib, pkgs, ... }:
let
  cfg = config.modules.common;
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
