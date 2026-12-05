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

if [[ "$MODE" != "outbound" && "$MODE" != "max" ]]; then
  echo "ERROR: unsupported TRAFFIC_CAP_MODE='$MODE' (expected 'outbound' or 'max')" >&2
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
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$state_month" "$month_rx" "$prev_rx" "$month_tx" "$prev_tx" "${capped:-0}" >"$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

load_state() {
  local m="" mrx="" prx="" mtx="" ptx="" cap=""
  [[ -r "$STATE_FILE" ]] || return 1
  IFS=$'\t' read -r m mrx prx mtx ptx cap <"$STATE_FILE" || return 1
  if [[ ! "$m" =~ ^[0-9]{4}-[0-9]{2}$ ]] \
    || [[ ! "$mrx" =~ ^(0|[1-9][0-9]*)$ ]] \
    || [[ ! "$prx" =~ ^(0|[1-9][0-9]*)$ ]] \
    || [[ ! "$mtx" =~ ^(0|[1-9][0-9]*)$ ]] \
    || [[ ! "$ptx" =~ ^(0|[1-9][0-9]*)$ ]] \
    || [[ "$cap" != "0" && "$cap" != "1" ]]; then
    return 1
  fi
  state_month="$m"
  month_rx="$mrx"
  prev_rx="$prx"
  month_tx="$mtx"
  prev_tx="$ptx"
  capped="$cap"
  seeded=1
  echo "resumed state ($state_month, mode=$MODE): rx=${month_rx} tx=${month_tx} bytes, capped=${capped}"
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

advance_counter() {
  local label="$1" month_val="$2" prev_val="$3" cur_val="$4"
  if (( cur_val >= prev_val )); then
    printf '%s' "$((month_val + cur_val - prev_val))"
  else
    echo "WARN: $IFACE $label counter reset ($prev_val -> $cur_val); adding post-reset bytes" >&2
    printf '%s' "$((month_val + cur_val))"
  fi
}

effective_bytes() {
  if [[ "$MODE" == "max" ]] && (( month_rx > month_tx )); then
    printf '%s' "$month_rx"
  else
    printf '%s' "$month_tx"
  fi
}

seed_from_vnstat() {
  local cur_rx="$1"
  local cur_tx="$2"
  local cur_month="$3"
  local cur_year=$((10#${cur_month%-*}))
  local cur_mon=$((10#${cur_month#*-}))
  local vnstat_json="" vnstat_out="" last_year="" last_mon="" last_rx="" last_tx=""
  local vnstat_days_json="" vnstat_days=""

  if ! vnstat_json=$(vnstat -i "$IFACE" --json m 2>/dev/null); then
    return 1
  fi
  if ! vnstat_out=$(jq -r '(.interfaces[0].traffic.month[-1] // empty) | "\(.date.year)\t\(.date.month)\t\(.rx)\t\(.tx)"' <<<"$vnstat_json" 2>/dev/null); then
    return 1
  fi
  if [[ -z "$vnstat_out" ]]; then
    return 1
  fi

  IFS=$'\t' read -r last_year last_mon last_rx last_tx <<<"$vnstat_out"
  if [[ -z "$last_year" || "$last_year" == *[!0-9]* ]] \
    || [[ -z "$last_mon" || "$last_mon" == *[!0-9]* ]] \
    || [[ -z "$last_rx" || "$last_rx" == *[!0-9]* ]] \
    || [[ -z "$last_tx" || "$last_tx" == *[!0-9]* ]]; then
    return 1
  fi

  if (( last_year > cur_year || (last_year == cur_year && last_mon > cur_mon) )); then
    return 1
  fi

  if (( last_year == cur_year && last_mon == cur_mon )); then
    month_rx="$last_rx"
    month_tx="$last_tx"
  else
    # New month before vnstat's monthly row rotated; sum any saved daily rows for cur_month if present.
    if ! vnstat_days_json=$(vnstat -i "$IFACE" --json d 2>/dev/null); then
      return 1
    fi
    if ! vnstat_days=$(jq -r --argjson y "$cur_year" --argjson m "$cur_mon" \
      '([.interfaces[0].traffic.day[]? | select(.date.year == $y and .date.month == $m)] | if length == 0 then "0\t0" else "\(map(.rx) | add // 0)\t\(map(.tx) | add // 0)" end)' \
      <<<"$vnstat_days_json" 2>/dev/null); then
      return 1
    fi
    IFS=$'\t' read -r month_rx month_tx <<<"$vnstat_days"
    if [[ ! "$month_rx" =~ ^(0|[1-9][0-9]*)$ || ! "$month_tx" =~ ^(0|[1-9][0-9]*)$ ]]; then
      return 1
    fi
  fi

  state_month="$cur_month"
  prev_rx="$cur_rx"
  prev_tx="$cur_tx"
  seeded=1

  local eff
  eff=$(effective_bytes)
  local mib=$((eff / 1024 / 1024))
  local pct=$((eff * 100 / LIMIT_BYTES))
  if [[ "$MODE" == "max" ]]; then
    echo "seeded baseline ($state_month, mode=max): rx=${month_rx} tx=${month_tx} eff=${eff} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
  else
    echo "seeded baseline ($state_month, mode=outbound): ${month_tx} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
  fi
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

  if (( seeded == 0 )); then
    if ! seed_from_vnstat "$cur_rx" "$cur_tx" "$cur_month"; then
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
      month_rx=0
      prev_rx="$cur_rx"
      month_tx=0
      prev_tx="$cur_tx"
    elif [[ "$cur_month" < "$state_month" ]]; then
      log_warn_once "clock_back" "clock moved backwards ($state_month -> $cur_month); forcing fail-closed reseed"
      seeded=0
      engage_cap "clock moved backwards"
      sleep_interval
      continue
    else
      month_rx=$(advance_counter rx_bytes "$month_rx" "$prev_rx" "$cur_rx")
      prev_rx="$cur_rx"
      month_tx=$(advance_counter tx_bytes "$month_tx" "$prev_tx" "$cur_tx")
      prev_tx="$cur_tx"
    fi
  fi

  eff_bytes=$(effective_bytes)
  if (( eff_bytes >= LIMIT_BYTES )); then
    mib=$((eff_bytes / 1024 / 1024))
    pct=$((eff_bytes * 100 / LIMIT_BYTES))
    if [[ "$MODE" == "max" ]]; then
      if (( month_rx > month_tx )); then
        dir="inbound"
      else
        dir="outbound"
      fi
      engage_cap "max(rx,tx) ${dir} ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
    else
      engage_cap "outbound ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
    fi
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
    if [[ "$MODE" == "max" ]]; then
      echo "traffic ($state_month, mode=max): rx=${month_rx} tx=${month_tx} eff=${eff_bytes} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap (capped=${capped})"
    else
      echo "outbound traffic ($state_month): ${month_tx} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap (capped=${capped})"
    fi
  fi

  sleep_interval
done
