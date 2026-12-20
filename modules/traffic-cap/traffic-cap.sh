#!/usr/bin/env bash
set -euo pipefail

IFACE="${TRAFFIC_CAP_IFACE:?}"
MODE="${TRAFFIC_CAP_MODE:-outbound}"
LIMIT_GIB="${TRAFFIC_CAP_LIMIT_GIB:?}"
RATE="${TRAFFIC_CAP_RATE:?}"
BURST="${TRAFFIC_CAP_BURST:?}"
LATENCY="${TRAFFIC_CAP_LATENCY:-400ms}"
INTERVAL="${TRAFFIC_CAP_INTERVAL:-5}"
HEARTBEAT_EVERY="${TRAFFIC_CAP_HEARTBEAT_TICKS:-360}"
MANAGE_GRAVITY="${TRAFFIC_CAP_MANAGE_GRAVITY:-1}"
SYSTEMCTL="${TRAFFIC_CAP_SYSTEMCTL:-/run/current-system/systemd/bin/systemctl}"
RUN_DIR="${TRAFFIC_CAP_RUN_DIR:-/run/traffic-cap}"

if [[ "$MODE" != "outbound" && "$MODE" != "max" && "$MODE" != "hourly-max" ]]; then
  echo "ERROR: unsupported TRAFFIC_CAP_MODE='$MODE' (expected 'outbound', 'max', or 'hourly-max')" >&2
  exit 1
fi
if [[ ! "$LIMIT_GIB" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: invalid TRAFFIC_CAP_LIMIT_GIB='$LIMIT_GIB' (expected positive integer)" >&2
  exit 1
fi

STATE_FILE="$RUN_DIR/state"
CAPPED_FILE="$RUN_DIR/capped"
LIMIT_BYTES=$((LIMIT_GIB * 1024 * 1024 * 1024))

seeded=0
state_month=""
state_hour=""
prev_hours_max=0
hour_rx=0
hour_tx=0
month_rx=0
prev_rx=0
month_tx=0
prev_tx=0
capped=""
warn_state=""
tick_count=0
sleep_pid=""

cleanup() {
  if [[ -n "$sleep_pid" ]]; then
    kill "$sleep_pid" 2>/dev/null || true
  fi
  exit 0
}
trap cleanup TERM INT

log_warn_once() {
  local key="$1"
  shift
  if [[ "$warn_state" != "$key" ]]; then
    warn_state="$key"
    echo "WARN: $*"
  fi
}

has_our_qdisc() {
  [[ "$(tc qdisc show dev "$IFACE" root 2>/dev/null)" == *"qdisc tbf 1: root"* ]]
}

apply_tc_cap() {
  if has_our_qdisc; then
    return 0
  fi
  if ! tc qdisc replace dev "$IFACE" root handle 1: tbf rate "$RATE" burst "$BURST" latency "$LATENCY" 2>/dev/null; then
    log_warn_once "tc_apply" "failed to apply tc qdisc cap on $IFACE (rate=$RATE burst=$BURST)"
    return 1
  fi
}

clear_tc_cap() {
  if has_our_qdisc; then
    tc qdisc del dev "$IFACE" root 2>/dev/null || true
  fi
}

stop_gravity() {
  if [[ "$MANAGE_GRAVITY" == "1" ]]; then
    # Stop bird first (bounding client wait) so Babel withdrawals flush over live gn* tunnels.
    timeout 5 "$SYSTEMCTL" stop bird.service 2>/dev/null || true
    "$SYSTEMCTL" stop --no-block \
      gravity-registry.timer \
      gravity-registry.service \
      gravity-ipsec.service \
      strongswan-swanctl.service 2>/dev/null || true
  fi
}

start_gravity() {
  if [[ "$MANAGE_GRAVITY" == "1" ]]; then
    "$SYSTEMCTL" start --no-block \
      strongswan-swanctl.service \
      gravity-ipsec.service \
      bird.service \
      gravity-registry.timer 2>/dev/null || true
  fi
}

write_state() {
  local tmp="${STATE_FILE}.tmp"
  mkdir -p "$RUN_DIR"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$state_month" "$state_hour" "$prev_hours_max" "$hour_rx" "$hour_tx" \
    "$month_rx" "$prev_rx" "$month_tx" "$prev_tx" "${capped:-0}" >"$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

is_uint() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

load_state() {
  local m="" h="" phm="" hrx="" htx="" mrx="" prx="" mtx="" ptx="" cap="" cur_m="" cur_h=""
  [[ -r "$STATE_FILE" ]] || return 1
  IFS=$'\t' read -r m h phm hrx htx mrx prx mtx ptx cap <"$STATE_FILE" || return 1
  if [[ ! "$m" =~ ^[0-9]{4}-[0-9]{2}$ || ! "$h" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]] \
    || ! is_uint "$phm" || ! is_uint "$hrx" || ! is_uint "$htx" \
    || ! is_uint "$mrx" || ! is_uint "$prx" || ! is_uint "$mtx" || ! is_uint "$ptx" \
    || [[ "$cap" != "0" && "$cap" != "1" ]]; then
    return 1
  fi
  # If the daemon was down across an hour/month boundary, reseed from vnstat so
  # intervening hours stay separated in vnstat's hourly buckets instead of merging.
  printf -v cur_m '%(%Y-%m)T' -1
  printf -v cur_h '%(%Y-%m-%d-%H)T' -1
  if [[ "$m" != "$cur_m" || "$h" != "$cur_h" ]]; then
    return 1
  fi
  state_month="$m"
  state_hour="$h"
  prev_hours_max="$phm"
  hour_rx="$hrx"
  hour_tx="$htx"
  month_rx="$mrx"
  prev_rx="$prx"
  month_tx="$mtx"
  prev_tx="$ptx"
  capped="$cap"
  seeded=1
  echo "resumed state ($state_month $state_hour, mode=$MODE): eff_base=${prev_hours_max} hour_rx=${hour_rx} hour_tx=${hour_tx} month_rx=${month_rx} month_tx=${month_tx} bytes, capped=${capped}"
}

engage_cap() {
  local reason="$1"
  mkdir -p "$RUN_DIR"
  : >"$CAPPED_FILE"
  apply_tc_cap || true
  if [[ "$capped" != "1" ]]; then
    echo "CAP ENGAGED ($reason): setting $IFACE handle 1: tbf rate=$RATE burst=$BURST"
    stop_gravity
    capped=1
  fi
}

clear_cap() {
  local was_capped=0
  if [[ "$capped" == "1" || -e "$CAPPED_FILE" ]]; then
    was_capped=1
  fi
  rm -f "$CAPPED_FILE"
  clear_tc_cap
  if (( was_capped == 1 )); then
    echo "CAP CLEARED: removed tc cap on $IFACE and restoring gravity"
    start_gravity
  fi
  capped=0
}

read_iface_stat() {
  local stat="$1"
  local val=""
  if ! { read -r val <"/sys/class/net/$IFACE/statistics/$stat"; } 2>/dev/null; then
    return 1
  fi
  if [[ -z "$val" || "$val" == *[!0-9]* ]]; then
    return 1
  fi
  printf '%s' "$val"
}

calc_delta() {
  local label="$1" prev_val="$2" cur_val="$3"
  if (( cur_val >= prev_val )); then
    printf '%s' "$((cur_val - prev_val))"
  else
    echo "WARN: $IFACE $label counter reset ($prev_val -> $cur_val); adding post-reset bytes" >&2
    printf '%s' "$cur_val"
  fi
}

effective_bytes() {
  case "$MODE" in
    hourly-max)
      if (( hour_rx > hour_tx )); then
        printf '%s' "$((prev_hours_max + hour_rx))"
      else
        printf '%s' "$((prev_hours_max + hour_tx))"
      fi
      ;;
    max)
      if (( month_rx > month_tx )); then
        printf '%s' "$month_rx"
      else
        printf '%s' "$month_tx"
      fi
      ;;
    outbound)
      printf '%s' "$month_tx"
      ;;
  esac
}

seed_from_vnstat() {
  local cur_rx="$1"
  local cur_tx="$2"
  local cur_month="$3"
  local cur_hour_key="$4"
  local cur_year=$((10#${cur_month%-*}))
  local cur_mon=$((10#${cur_month#*-}))
  local cur_day=$((10#${cur_hour_key:8:2}))
  local cur_hr=$((10#${cur_hour_key:11:2}))
  local now_ts="" vnstat_json="" vnstat_out=""
  local seed_phm="" seed_hrx="" seed_htx="" seed_mrx="" seed_mtx=""

  printf -v now_ts '%(%s)T' -1
  if ! vnstat_json=$(vnstat -i "$IFACE" --json 2>/dev/null); then
    return 1
  fi

  # Single atomic jq pass over hour + day + month tables:
  # - Require a valid monthly/hourly baseline and reject future-skewed DB timestamps (RTC offset).
  # - For days whose early hours were pruned before HourlyDays was raised, estimate the missing
  #   prefix as max(day.rx - sum(hour.rx), day.tx - sum(hour.tx)) so all 3 cases fold uniformly.
  if ! vnstat_out=$(jq -r \
    --argjson y "$cur_year" \
    --argjson m "$cur_mon" \
    --argjson d "$cur_day" \
    --argjson h "$cur_hr" \
    --argjson now "$now_ts" '
    def max2(a; b): if a > b then a else b end;
    (.interfaces[0] // empty) as $iface
    | ($iface.updated.timestamp // 0) as $upd_ts
    | ($iface.traffic // {}) as $t
    | ($t.month[-1] // null) as $last_m
    | ([$t.hour[]? | select(.date.year == $y and .date.month == $m)] ) as $hours
    | ([$t.day[]?  | select(.date.year == $y and .date.month == $m and .date.day <= $d)]) as $days
    | select($upd_ts <= ($now + 120))
    | select($last_m != null or ($hours | length) > 0)
    | select($last_m == null or ($last_m.date.year < $y) or ($last_m.date.year == $y and $last_m.date.month <= $m))
    | (if $last_m != null and $last_m.date.year == $y and $last_m.date.month == $m then
        [$last_m.rx, $last_m.tx]
      else
        [($days | map(.rx) | add // 0), ($days | map(.tx) | add // 0)]
      end) as [$mrx, $mtx]
    | ($hours | map(select(.date.day == $d and .time.hour == $h)) | .[0] // {rx: 0, tx: 0}) as $cur_hb
    | ($days | map(
        . as $day_row
        | ($hours | map(select(.date.day == $day_row.date.day))) as $dh
        | ($dh | map(.rx) | add // 0) as $sum_hrx
        | ($dh | map(.tx) | add // 0) as $sum_htx
        | (if $day_row.rx > $sum_hrx then $day_row.rx - $sum_hrx else 0 end) as $gap_rx
        | (if $day_row.tx > $sum_htx then $day_row.tx - $sum_htx else 0 end) as $gap_tx
        | max2($gap_rx; $gap_tx)
      ) | add // 0) as $gap_max
    | ($hours
        | map(select(.date.day < $d or (.date.day == $d and .time.hour < $h)))
        | map(max2(.rx; .tx))
        | add // 0) as $past_h_max
    | "\($gap_max + $past_h_max)\t\($cur_hb.rx)\t\($cur_hb.tx)\t\($mrx)\t\($mtx)"
  ' <<<"$vnstat_json" 2>/dev/null); then
    return 1
  fi
  if [[ -z "$vnstat_out" ]]; then
    return 1
  fi

  IFS=$'\t' read -r seed_phm seed_hrx seed_htx seed_mrx seed_mtx <<<"$vnstat_out"
  if ! is_uint "$seed_phm" || ! is_uint "$seed_hrx" || ! is_uint "$seed_htx" \
    || ! is_uint "$seed_mrx" || ! is_uint "$seed_mtx"; then
    return 1
  fi

  state_month="$cur_month"
  state_hour="$cur_hour_key"
  prev_hours_max="$seed_phm"
  hour_rx="$seed_hrx"
  hour_tx="$seed_htx"
  month_rx="$seed_mrx"
  month_tx="$seed_mtx"
  prev_rx="$cur_rx"
  prev_tx="$cur_tx"
  seeded=1

  local eff mib pct
  eff=$(effective_bytes)
  mib=$((eff / 1024 / 1024))
  pct=$((eff * 100 / LIMIT_BYTES))
  case "$MODE" in
    hourly-max)
      echo "seeded baseline ($state_month $state_hour, mode=hourly-max): past_hours=${prev_hours_max} cur_hour=(rx=${hour_rx}, tx=${hour_tx}) eff=${eff} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
      ;;
    max)
      echo "seeded baseline ($state_month, mode=max): rx=${month_rx} tx=${month_tx} eff=${eff} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
      ;;
    outbound)
      echo "seeded baseline ($state_month, mode=outbound): ${month_tx} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
      ;;
  esac
}

sleep_interval() {
  sleep "$INTERVAL" &
  sleep_pid=$!
  wait "$sleep_pid" || true
  sleep_pid=""
}

load_state || true

while true; do
  if ! cur_rx=$(read_iface_stat rx_bytes) || ! cur_tx=$(read_iface_stat tx_bytes); then
    log_warn_once "read_stats" "failed to read /sys/class/net/$IFACE/statistics/{rx,tx}_bytes; clamping conservatively"
    engage_cap "iface stats unreadable"
    (( seeded == 1 )) && write_state
    sleep_interval
    continue
  fi

  printf -v cur_month '%(%Y-%m)T' -1
  printf -v cur_hour '%(%Y-%m-%d-%H)T' -1

  if (( seeded == 0 )); then
    if ! seed_from_vnstat "$cur_rx" "$cur_tx" "$cur_month" "$cur_hour"; then
      log_warn_once "vnstat_seed" "vnstat baseline not ready yet for $IFACE; clamping conservatively until ready"
      engage_cap "vnstat not ready"
      sleep_interval
      continue
    fi
    warn_state=""
  else
    if [[ "$cur_month" > "$state_month" ]]; then
      echo "month rollover: $state_month -> $cur_month (resetting monthly counters)"
      state_month="$cur_month"
      state_hour="$cur_hour"
      prev_hours_max=0
      hour_rx=0
      hour_tx=0
      month_rx=0
      month_tx=0
      prev_rx="$cur_rx"
      prev_tx="$cur_tx"
    elif [[ "$cur_month" < "$state_month" || "$cur_hour" < "$state_hour" ]]; then
      log_warn_once "clock_back" "clock moved backwards ($state_hour -> $cur_hour); forcing fail-closed reseed"
      seeded=0
      engage_cap "clock moved backwards"
      sleep_interval
      continue
    else
      d_rx=$(calc_delta rx_bytes "$prev_rx" "$cur_rx")
      d_tx=$(calc_delta tx_bytes "$prev_tx" "$cur_tx")
      prev_rx="$cur_rx"
      prev_tx="$cur_tx"
      month_rx=$((month_rx + d_rx))
      month_tx=$((month_tx + d_tx))

      if [[ "$cur_hour" > "$state_hour" ]]; then
        if (( hour_rx > hour_tx )); then
          prev_hours_max=$((prev_hours_max + hour_rx))
        else
          prev_hours_max=$((prev_hours_max + hour_tx))
        fi
        hour_rx="$d_rx"
        hour_tx="$d_tx"
        state_hour="$cur_hour"
      else
        hour_rx=$((hour_rx + d_rx))
        hour_tx=$((hour_tx + d_tx))
      fi
    fi
  fi

  eff_bytes=$(effective_bytes)
  if (( eff_bytes >= LIMIT_BYTES )); then
    mib=$((eff_bytes / 1024 / 1024))
    pct=$((eff_bytes * 100 / LIMIT_BYTES))
    case "$MODE" in
      hourly-max)
        engage_cap "hourly-max ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
        ;;
      max)
        if (( month_rx > month_tx )); then dir="inbound"; else dir="outbound"; fi
        engage_cap "max(rx,tx) ${dir} ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
        ;;
      outbound)
        engage_cap "outbound ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
        ;;
    esac
  else
    clear_cap
    if [[ "$warn_state" != "clock_back" ]]; then
      warn_state=""
    fi
  fi

  write_state

  tick_count=$((tick_count + 1))
  if (( HEARTBEAT_EVERY > 0 && tick_count % HEARTBEAT_EVERY == 0 )); then
    mib=$((eff_bytes / 1024 / 1024))
    pct=$((eff_bytes * 100 / LIMIT_BYTES))
    echo "traffic ($state_month $state_hour, mode=$MODE): eff=${eff_bytes} (${mib} MiB, ${pct}% of ${LIMIT_GIB}GiB) rx=${month_rx} tx=${month_tx} capped=${capped}"
  fi

  sleep_interval
done
