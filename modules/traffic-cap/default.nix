{ config, lib, pkgs, ... }:
let
  cfg = config.services.traffic-cap;
  ifaceDevice = "sys-subsystem-net-devices-${cfg.interface}.device";

  trafficCapCli = pkgs.writeShellApplication {
    name = "traffic-cap";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      IFACE=${lib.escapeShellArg cfg.interface}
      LIMIT_GIB=${toString cfg.limitGiB}
      CAP_RATE=${lib.escapeShellArg cfg.rate}
      DEFAULT_INTERVAL=${toString cfg.intervalSeconds}
      STATE_FILE="/run/traffic-cap/state"
      CAPPED_FILE="/run/traffic-cap/capped"

      usage() {
        cat <<EOF
      Usage: traffic-cap [-w [seconds]] [-h]
        (no args)        Show current monthly outbound traffic and cap status
        -w, --watch [s]  Watch live outbound traffic every s seconds (default: ''${DEFAULT_INTERVAL}s)
        -h, --help       Show this help
      EOF
      }

      watch=0
      interval="$DEFAULT_INTERVAL"
      while (( $# > 0 )); do
        case "$1" in
          -w|--watch)
            watch=1
            if (( $# > 1 )) && [[ "$2" != -* ]]; then
              interval="$2"
              shift 2
            else
              shift
            fi
            ;;
          -h|--help)
            usage
            exit 0
            ;;
          *)
            usage >&2
            exit 2
            ;;
        esac
      done

      if [[ ! "$interval" =~ ^[0-9]+([.][0-9]+)?$ ]] || awk -v i="$interval" 'BEGIN { exit !(i <= 0) }'; then
        echo "Invalid watch interval: $interval" >&2
        exit 2
      fi

      trap 'exit 0' INT TERM

      read_snapshot() {
        local m="" mtx="" ptx="" cap="" cur_tx="" live_tx="" status=""
        if [ ! -r "$STATE_FILE" ] || ! IFS=$'\t' read -r m mtx ptx cap <"$STATE_FILE" 2>/dev/null; then
          return 1
        fi
        if [[ -z "$m" || -z "$mtx" || "$mtx" == *[!0-9]* || -z "$ptx" || "$ptx" == *[!0-9]* ]]; then
          return 1
        fi

        live_tx="$mtx"
        if { read -r cur_tx <"/sys/class/net/$IFACE/statistics/tx_bytes"; } 2>/dev/null \
          && [[ -n "$cur_tx" && "$cur_tx" != *[!0-9]* ]] \
          && (( cur_tx >= ptx )); then
          live_tx=$((mtx + cur_tx - ptx))
        fi

        if [[ "$cap" == "1" || -e "$CAPPED_FILE" ]]; then
          status="CAPPED ($CAP_RATE)"
        else
          status="OK"
        fi
        printf '%s\t%s\t%s\n' "$m" "$live_tx" "$status"
      }

      format_line() {
        local m="$1" bytes="$2" status="$3" prev_bytes="$4" dt="$5" prefix="$6"
        awk -v m="$m" -v b="$bytes" -v lim="$LIMIT_GIB" -v st="$status" \
            -v pb="$prev_bytes" -v dt="$dt" -v pfx="$prefix" '
          BEGIN {
            gib = b / 1073741824.0
            pct = (b * 100.0) / (lim * 1073741824.0)
            rate_str = ""
            if (dt > 0 && pb >= 0 && b >= pb) {
              bps = (b - pb) / dt
              mbps = (bps * 8.0) / 1000000.0
              if (bps >= 1048576.0) {
                rate_str = sprintf(" | rate=%.2f MiB/s (%.2f Mbps)", bps / 1048576.0, mbps)
              } else {
                rate_str = sprintf(" | rate=%.1f KiB/s (%.2f Mbps)", bps / 1024.0, mbps)
              }
            }
            printf "%s%s: %.2f / %d GiB (%.1f%%)%s | status=%s\n", pfx, m, gib, lim, pct, rate_str, st
          }'
      }

      if (( watch == 0 )); then
        if ! snap=$(read_snapshot); then
          if [[ -e "$CAPPED_FILE" ]]; then
            echo "traffic-cap state unavailable | status=CAPPED ($CAP_RATE)" >&2
          else
            echo "traffic-cap state unavailable (daemon not seeded yet; check systemctl status traffic-cap)" >&2
          fi
          exit 1
        fi
        IFS=$'\t' read -r m live_tx status <<<"$snap"
        format_line "$m" "$live_tx" "$status" -1 0 ""
        exit 0
      fi

      prev_sample=-1
      prev_ts=""
      while true; do
        now_ts="$EPOCHREALTIME"
        printf -v now_hms '%(%H:%M:%S)T ' -1
        if snap=$(read_snapshot); then
          IFS=$'\t' read -r m live_tx status <<<"$snap"
          dt=0
          if [[ -n "$prev_ts" ]]; then
            dt=$(awk -v a="$now_ts" -v b="$prev_ts" 'BEGIN { printf "%.6f", a - b }')
          fi
          format_line "$m" "$live_tx" "$status" "$prev_sample" "$dt" "$now_hms"
          prev_sample="$live_tx"
          prev_ts="$now_ts"
        else
          echo "''${now_hms}waiting for traffic-cap state..."
          prev_sample=-1
          prev_ts=""
        fi
        sleep "$interval"
      done
    '';
  };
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

    showOnLogin = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Print traffic-cap status once when starting an interactive login shell.";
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

    environment.systemPackages = [ trafficCapCli ];

    programs.fish.loginShellInit = lib.mkIf cfg.showOnLogin ''
      if status is-interactive
        set -l _traffic_cap_line (${trafficCapCli}/bin/traffic-cap 2>/dev/null); and test -n "$_traffic_cap_line"; and printf '[traffic-cap] %s\n' "$_traffic_cap_line"
        true
      end
    '';

    programs.bash.loginShellInit = lib.mkIf cfg.showOnLogin ''
      case $- in
        *i*)
          if _traffic_cap_line=$(${trafficCapCli}/bin/traffic-cap 2>/dev/null) && [ -n "$_traffic_cap_line" ]; then
            printf '[traffic-cap] %s\n' "$_traffic_cap_line"
          fi
          unset _traffic_cap_line
          ;;
      esac
    '';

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
