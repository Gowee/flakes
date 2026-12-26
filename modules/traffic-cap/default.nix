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
      MODE=${lib.escapeShellArg cfg.mode}
      LIMIT_GIB=${toString cfg.limitGiB}
      CAP_RATE=${lib.escapeShellArg cfg.rate}
      DEFAULT_INTERVAL=${toString cfg.intervalSeconds}
      STATE_FILE="/run/traffic-cap/state"
      CAPPED_FILE="/run/traffic-cap/capped"

      usage() {
        cat <<EOF
      Usage: traffic-cap [-w [seconds]] [-h]
        (no args)        Show current monthly traffic and cap status (mode: $MODE)
        -w, --watch [s]  Watch live traffic every s seconds (default: ''${DEFAULT_INTERVAL}s)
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

      read_delta() {
        local stat="$1" prev="$2" cur=""
        if { read -r cur <"/sys/class/net/$IFACE/statistics/$stat"; } 2>/dev/null \
          && [[ -n "$cur" && "$cur" != *[!0-9]* ]] \
          && (( cur >= prev )); then
          printf '%s' "$((cur - prev))"
        else
          printf '0'
        fi
      }

      read_snapshot() {
        local m="" h="" phm="" hrx="" htx="" mrx="" prx="" mtx="" ptx="" cap="" udm="" udb=""
        local drx="" dtx="" live_rx="" live_tx="" live_hrx="" live_htx="" eff="" status="" cloud_bytes="0"
        if [ ! -r "$STATE_FILE" ] || ! IFS=$'\t' read -r m h phm hrx htx mrx prx mtx ptx cap udm udb _ <"$STATE_FILE" 2>/dev/null; then
          return 1
        fi
        if [[ -z "$m" || -z "$h" || ! "$phm" =~ ^(0|[1-9][0-9]*)$ \
          || ! "$hrx" =~ ^(0|[1-9][0-9]*)$ || ! "$htx" =~ ^(0|[1-9][0-9]*)$ \
          || ! "$mrx" =~ ^(0|[1-9][0-9]*)$ || ! "$prx" =~ ^(0|[1-9][0-9]*)$ \
          || ! "$mtx" =~ ^(0|[1-9][0-9]*)$ || ! "$ptx" =~ ^(0|[1-9][0-9]*)$ ]]; then
          return 1
        fi
        if [[ "$udm" == "$m" && "$udb" =~ ^[1-9][0-9]*$ ]]; then
          cloud_bytes="$udb"
        fi

        drx=$(read_delta rx_bytes "$prx")
        dtx=$(read_delta tx_bytes "$ptx")
        live_rx=$((mrx + drx))
        live_tx=$((mtx + dtx))
        live_hrx=$((hrx + drx))
        live_htx=$((htx + dtx))

        case "$MODE" in
          hourly-max)
            if (( live_hrx > live_htx )); then
              eff=$((phm + live_hrx))
            else
              eff=$((phm + live_htx))
            fi
            ;;
          max)
            if (( live_rx > live_tx )); then eff="$live_rx"; else eff="$live_tx"; fi
            ;;
          outbound)
            eff="$live_tx"
            ;;
        esac

        if [[ "$cap" == "1" || -e "$CAPPED_FILE" ]]; then
          status="CAPPED ($CAP_RATE)"
        else
          status="OK"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$m" "$eff" "$live_rx" "$live_tx" "$status" "$cloud_bytes"
      }

      format_line() {
        local m="$1" bytes="$2" rx_bytes="$3" tx_bytes="$4" status="$5" \
          prev_rx="$6" prev_tx="$7" dt="$8" prefix="$9" cloud_bytes="''${10:-0}"
        LC_ALL=C awk -v m="$m" -v b="$bytes" -v rxb="$rx_bytes" -v txb="$tx_bytes" -v mode="$MODE" \
            -v lim="$LIMIT_GIB" -v st="$status" -v prx="$prev_rx" -v ptx="$prev_tx" -v dt="$dt" -v pfx="$prefix" \
            -v cb="$cloud_bytes" '
          function fmt_rate(bps) {
            mbps = (bps * 8.0) / 1000000.0
            if (bps >= 1048576.0) {
              return sprintf("%.2f MiB/s (%.2f Mbps)", bps / 1048576.0, mbps)
            }
            return sprintf("%.1f KiB/s (%.2f Mbps)", bps / 1024.0, mbps)
          }
          BEGIN {
            gib = b / 1073741824.0
            pct = (b * 100.0) / (lim * 1073741824.0)
            detail = ""
            if (mode == "hourly-max") {
              detail = sprintf(", hourly-max, in=%.2f out=%.2f GiB", rxb / 1073741824.0, txb / 1073741824.0)
            } else if (mode == "max") {
              detail = sprintf(", max: in=%.2f out=%.2f GiB", rxb / 1073741824.0, txb / 1073741824.0)
            }
            if (cb > 0) {
              detail = detail sprintf(", cloud=%.2f GiB", cb / 1073741824.0)
            }
            rate_str = ""
            if (mode == "max" || mode == "hourly-max") {
              if (dt > 0 && prx >= 0 && rxb >= prx && ptx >= 0 && txb >= ptx) {
                rate_str = sprintf(" | rate: in=%s out=%s", fmt_rate((rxb - prx) / dt), fmt_rate((txb - ptx) / dt))
              }
            } else if (dt > 0 && ptx >= 0 && txb >= ptx) {
              rate_str = " | rate=" fmt_rate((txb - ptx) / dt)
            }
            printf "%s%s: %.2f / %d GiB (%.1f%%%s)%s | status=%s\n", pfx, m, gib, lim, pct, detail, rate_str, st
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
        IFS=$'\t' read -r m eff live_rx live_tx status cloud_bytes <<<"$snap"
        format_line "$m" "$eff" "$live_rx" "$live_tx" "$status" -1 -1 0 "" "$cloud_bytes"
        exit 0
      fi

      prev_rx=-1
      prev_tx=-1
      prev_ts=""
      while true; do
        now_ts="$EPOCHREALTIME"
        printf -v now_hms '%(%H:%M:%S)T ' -1
        if snap=$(read_snapshot); then
          IFS=$'\t' read -r m eff live_rx live_tx status cloud_bytes <<<"$snap"
          dt=0
          if [[ -n "$prev_ts" ]]; then
            dt=$(LC_ALL=C awk -v a="$now_ts" -v b="$prev_ts" 'BEGIN { printf "%.6f", a - b }')
          fi
          format_line "$m" "$eff" "$live_rx" "$live_tx" "$status" "$prev_rx" "$prev_tx" "$dt" "$now_hms" "$cloud_bytes"
          prev_rx="$live_rx"
          prev_tx="$live_tx"
          prev_ts="$now_ts"
        else
          echo "''${now_hms}waiting for traffic-cap state..."
          prev_rx=-1
          prev_tx=-1
          prev_ts=""
        fi
        sleep "$interval"
      done
    '';
  };
in
{
  options.services.traffic-cap = {
    enable = lib.mkEnableOption "real-time traffic cap daemon";

    interface = lib.mkOption {
      type = lib.types.str;
      default = "eth0";
      description = "Network interface whose traffic is measured and shaped.";
    };

    mode = lib.mkOption {
      type = lib.types.enum [
        "outbound"
        "max"
        "hourly-max"
      ];
      default = "outbound";
      description = "Traffic accounting mode: outbound (tx only), max (max of monthly inbound and outbound), or hourly-max (sum of per-hour max(rx, tx) over the month).";
    };

    limitGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 190;
      description = "Monthly traffic limit in GiB.";
    };

    rate = lib.mkOption {
      type = lib.types.str;
      default = "256kbit";
      description = "Egress rate limit applied via tc tbf when capped (paired with Gravity shutdown when manageGravity is true).";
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

    userdataFloor.enable = lib.mkEnableOption "Aliyun metadata user-data completed-hours traffic floor (requires mode = hourly-max)";
  };

  config = lib.mkIf cfg.enable (
    let
      posixLoginBanner = lib.mkIf cfg.showOnLogin ''
        case $- in
          *i*)
            if _traffic_cap_line=$(${trafficCapCli}/bin/traffic-cap 2>/dev/null) && [ -n "$_traffic_cap_line" ]; then
              printf '[traffic-cap] %s\n' "$_traffic_cap_line"
            fi
            unset _traffic_cap_line
            ;;
        esac
      '';
    in
    {
      assertions = [
        {
          assertion = config.services.vnstat.enable;
          message = "services.traffic-cap requires services.vnstat.enable = true";
        }
        {
          assertion = !cfg.userdataFloor.enable || cfg.mode == "hourly-max";
          message = "services.traffic-cap.userdataFloor requires services.traffic-cap.mode = \"hourly-max\"";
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

      programs.bash.loginShellInit = posixLoginBanner;
      programs.zsh.loginShellInit = posixLoginBanner;

      services.vnstat.settings = {
        UpdateInterval = lib.mkDefault 15;
        SaveInterval = lib.mkDefault 1;
        HourlyDays = lib.mkDefault 62;
      };

      systemd.services = {
        traffic-cap = {
          description = "Traffic Cap";
          after = [ "vnstat.service" ifaceDevice ];
          wants = [ "vnstat.service" ];
          bindsTo = [ ifaceDevice ];
          wantedBy = [ "multi-user.target" ];
          path = [
            pkgs.coreutils
            pkgs.iproute2
            pkgs.jq
            config.services.vnstat.package
          ] ++ lib.optionals cfg.userdataFloor.enable [
            pkgs.curl
          ];
          environment = {
            TRAFFIC_CAP_IFACE = cfg.interface;
            TRAFFIC_CAP_MODE = cfg.mode;
            TRAFFIC_CAP_LIMIT_GIB = toString cfg.limitGiB;
            TRAFFIC_CAP_RATE = cfg.rate;
            TRAFFIC_CAP_BURST = cfg.burst;
            TRAFFIC_CAP_LATENCY = cfg.latency;
            TRAFFIC_CAP_INTERVAL = toString cfg.intervalSeconds;
            TRAFFIC_CAP_MANAGE_GRAVITY = if cfg.manageGravity then "1" else "0";
          } // lib.optionalAttrs cfg.userdataFloor.enable {
            TRAFFIC_CAP_USERDATA_URL = "http://100.100.100.200/latest/user-data";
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
    }
  );
}
