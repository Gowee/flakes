{
  telegraf = import ./telegraf;
  shadowsocks = import ./shadowsocks;
  gravity = import ./gravity;
  cachix = import ./cachix.nix;
  cachix-agent = import ./cachix-agent;
  hysteria2 = import ./hysteria2;
  nix-maintenance = import ./nix-maintenance.nix;
  common = import ./common.nix;
  config-revision = import ./config-revision.nix;
  keywa-pin = import ./keywa-pin;
  keywa-sops = import ./keywa-sops;
  beszel = import ./beszel;
  traffic-cap = import ./traffic-cap;
  aliyun-cdt = import ./aliyun-cdt.nix;
  ftcp-tcx = import ./ftcp-tcx;
}
