{ lib, config, blackholeScript ? "" }:
let
  cfg = config.services.gravity;
  stateful = config.systemd.network.netdevs.stateful.vrfConfig.Table;
  # Mirrors the upstream `stateles` netdev name in modules/gravity/default.nix (8-char IFNAMSIZ-safe).
  stateles = config.systemd.network.netdevs.stateles.vrfConfig.Table;
  ownOrgs = lib.unique (lib.optional cfg.ipsec.enable cfg.ipsec.organization ++ (cfg.ownOrgs or [ ]));
in
''
  export GRAVITY_HOST=${lib.escapeShellArg config.networking.hostName}
  export GRAVITY_TABLE=${lib.escapeShellArg (toString cfg.table)}
  export GRAVITY_STATEFUL_TABLE=${lib.escapeShellArg (toString stateful)}
  export GRAVITY_STATELES_TABLE=${lib.escapeShellArg (toString stateles)}
  export GRAVITY_ADDRESSES=${lib.escapeShellArg (lib.concatStringsSep " " cfg.address)}
  export GRAVITY_IPSEC_ENABLED=${if cfg.ipsec.enable then "1" else "0"}
  export GRAVITY_ORG=${lib.escapeShellArg (if cfg.ipsec.enable then cfg.ipsec.organization else "")}
  export GRAVITY_CN=${lib.escapeShellArg (if cfg.ipsec.enable then cfg.ipsec.commonName else config.networking.hostName)}
  export GRAVITY_OWN_ORGS=${lib.escapeShellArg (lib.concatStringsSep " " ownOrgs)}
  export GRAVITY_BIRD_ENABLED=${if cfg.bird.enable then "1" else "0"}
  export GRAVITY_BIRD_EXIT=${if (cfg.bird.enable && cfg.bird.exit.enable) then "1" else "0"}
  export GRAVITY_BIRD_PREFIX=${lib.escapeShellArg (if cfg.bird.enable then cfg.bird.prefix else "")}
  export GRAVITY_SRV6_ENABLED=${if cfg.srv6.enable then "1" else "0"}
  export GRAVITY_SRV6_PREFIX=${lib.escapeShellArg (if cfg.srv6.enable then cfg.srv6.prefix else "")}
  export GRAVITY_DIVI_ENABLED=${if cfg.divi.enable then "1" else "0"}
  export GRAVITY_DIVI_PREFIX=${lib.escapeShellArg (if cfg.divi.enable then cfg.divi.prefix else "")}
  export GRAVITY_ANYCAST_PLAT_ENABLED=${if (cfg.divi.enable && cfg.divi.anycastPrefix != null) then "1" else "0"}
  export GRAVITY_ANYCAST_PLAT_PREFIX=${lib.escapeShellArg (if (cfg.divi.enable && cfg.divi.anycastPrefix != null) then cfg.divi.anycastPrefix else "")}
  export GRAVITY_RELOAD_ENABLED=${if cfg.reload.enable then "1" else "0"}
  export GRAVITY_SYNC_ENABLED=${if cfg.sync.enable then "1" else "0"}
  export GRAVITY_RANET_ENABLED=${if cfg.config != null then "1" else "0"}
  export GRAVITY_BLACKHOLE_TIMER=${if cfg.blackholeCheck.enable then "1" else "0"}
  export GRAVITY_TRAFFIC_CAP_ENABLED=${if (config.services.traffic-cap.enable or false) then "1" else "0"}
  export GRAVITY_BLACKHOLE_SCRIPT=${lib.escapeShellArg blackholeScript}
''
