{ config, lib, pkgs, ... }:
let
  cfg = config.services.traffic-cap;
  ifaceDevice = "sys-subsystem-net-devices-${cfg.interface}.device";
in
{
  options.services.traffic-cap = {
    enable = lib.mkEnableOption "real-time outbound traffic cap daemon";

    interface = lib.mkOption {
      type = lib.types.str;
      default = "eth0";
      description = "Network interface whose outbound traffic is measured and shaped.";
    };

    limitGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 190;
      description = "Monthly outbound limit in GiB.";
    };

    rate = lib.mkOption {
      type = lib.types.str;
      default = "256kbit";
      description = "Global egress rate limit applied via tc tbf when capped.";
    };

    burst = lib.mkOption {
      type = lib.types.str;
      default = "16kb";
      description = "tc tbf burst size (bytes, must exceed interface MTU) when capped.";
    };

    latency = lib.mkOption {
      type = lib.types.str;
      default = "400ms";
      description = "tc tbf max queuing latency when capped.";
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Polling interval in seconds.";
    };

    manageGravity = lib.mkOption {
      type = lib.types.bool;
      default = config.services.gravity.enable or false;
      description = "Gracefully stop Gravity units when capped and start them again on rollover.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.vnstat.enable;
        message = "services.traffic-cap requires services.vnstat.enable = true";
      }
    ];

    boot.kernelModules = [ "sch_tbf" ];

    services.vnstat.settings = {
      UpdateInterval = lib.mkDefault 15;
      SaveInterval = lib.mkDefault 1;
    };

    systemd.services = {
      traffic-cap = {
        description = "Outbound Traffic Cap";
        after = [ "vnstat.service" ifaceDevice ];
        wants = [ "vnstat.service" ];
        bindsTo = [ ifaceDevice ];
        wantedBy = [ "multi-user.target" ];
        path = with pkgs; [
          coreutils
          iproute2
          jq
          vnstat
        ];
        environment = {
          TRAFFIC_CAP_IFACE = cfg.interface;
          TRAFFIC_CAP_LIMIT_GIB = toString cfg.limitGiB;
          TRAFFIC_CAP_RATE = cfg.rate;
          TRAFFIC_CAP_BURST = cfg.burst;
          TRAFFIC_CAP_LATENCY = cfg.latency;
          TRAFFIC_CAP_INTERVAL = toString cfg.intervalSeconds;
          TRAFFIC_CAP_MANAGE_GRAVITY = if cfg.manageGravity then "1" else "0";
        };
        serviceConfig = {
          Type = "simple";
          ExecStart = "${pkgs.bash}/bin/bash ${./traffic-cap.sh}";
          RuntimeDirectory = "traffic-cap";
          RuntimeDirectoryPreserve = "restart";
          SyslogIdentifier = "traffic-cap";
          MemoryMax = "32M";
          OOMScoreAdjust = -500;
          Restart = "always";
          RestartSec = "5s";
        };
      };
    } // lib.optionalAttrs cfg.manageGravity {
      bird.unitConfig.ConditionPathExists = "!/run/traffic-cap/capped";
      gravity-ipsec.unitConfig.ConditionPathExists = "!/run/traffic-cap/capped";
      strongswan-swanctl.unitConfig.ConditionPathExists = "!/run/traffic-cap/capped";
      gravity-registry.unitConfig.ConditionPathExists = "!/run/traffic-cap/capped";
    };
  };
}
