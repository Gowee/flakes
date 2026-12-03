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
    boot.kernelModules = [ "nf_conntrack" ];
    boot.kernel.sysctl."net.netfilter.nf_conntrack_max" = 65536;

    services.vnstat.enable = true;

    programs.fish = {
      enable = true;
      package = lib.mkIf cfg.minimal (lib.mkDefault pkgs.fishMinimal);
    };

    users.defaultUserShell = lib.mkOverride 900 (if cfg.minimal then pkgs.fishMinimal else pkgs.fish);
    users.users.root.shell = lib.mkOverride 900 (if cfg.minimal then pkgs.fishMinimal else pkgs.fish);
  };
}
