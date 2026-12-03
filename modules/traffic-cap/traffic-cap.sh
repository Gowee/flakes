#!/usr/bin/env bash
set -euo pipefail

IFACE="${TRAFFIC_CAP_IFACE:?}"
LIMIT_GIB="${TRAFFIC_CAP_LIMIT_GIB:?}"
RATE="${TRAFFIC_CAP_RATE:?}"
BURST="${TRAFFIC_CAP_BURST:?}"
LATENCY="${TRAFFIC_CAP_LATENCY:-400ms}"
INTERVAL="${TRAFFIC_CAP_INTERVAL:-5}"
HEARTBEAT_EVERY="${TRAFFIC_CAP_HEARTBEAT_TICKS:-360}"
MANAGE_GRAVITY="${TRAFFIC_CAP_MANAGE_GRAVITY:-1}"
SYSTEMCTL="${TRAFFIC_CAP_SYSTEMCTL:-/run/current-system/systemd/bin/systemctl}"
RUN_DIR="${TRAFFIC_CAP_RUN_DIR:-/run/traffic-cap}"

STATE_FILE="$RUN_DIR/state"
CAPPED_FILE="$RUN_DIR/capped"
LIMIT_BYTES=$((LIMIT_GIB * 1024 * 1024 * 1024))

seeded=0
state_month=""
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
  printf '%s\t%s\t%s\t%s\n' "$state_month" "$month_tx" "$prev_tx" "${capped:-0}" >"$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

load_state() {
  local m="" mtx="" ptx="" cap=""
  [[ -r "$STATE_FILE" ]] || return 1
  IFS=$'\t' read -r m mtx ptx cap <"$STATE_FILE" || return 1
  if [[ ! "$m" =~ ^[0-9]{4}-[0-9]{2}$ ]] \
    || [[ -z "$mtx" || "$mtx" == *[!0-9]* ]] \
    || [[ -z "$ptx" || "$ptx" == *[!0-9]* ]] \
    || [[ "$cap" != "0" && "$cap" != "1" ]]; then
    return 1
  fi
  state_month="$m"
  month_tx="$mtx"
  prev_tx="$ptx"
  capped="$cap"
  seeded=1
  echo "resumed state ($state_month): ${month_tx} bytes, capped=${capped}"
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

read_tx_bytes() {
  local val=""
  if ! { read -r val <"/sys/class/net/$IFACE/statistics/tx_bytes"; } 2>/dev/null; then
    return 1
  fi
  if [[ -z "$val" || "$val" == *[!0-9]* ]]; then
    return 1
  fi
  printf '%s' "$val"
}

seed_from_vnstat() {
  local cur_tx="$1"
  local cur_month="$2"
  local cur_year=$((10#${cur_month%-*}))
  local cur_mon=$((10#${cur_month#*-}))
  local vnstat_json="" vnstat_out="" last_year="" last_mon="" last_tx=""

  if ! vnstat_json=$(vnstat -i "$IFACE" --json m 2>/dev/null); then
    return 1
  fi
  if ! vnstat_out=$(jq -r '(.interfaces[0].traffic.month[-1] // empty) | "\(.date.year)\t\(.date.month)\t\(.tx)"' <<<"$vnstat_json" 2>/dev/null); then
    return 1
  fi
  if [[ -z "$vnstat_out" ]]; then
    return 1
  fi

  IFS=$'\t' read -r last_year last_mon last_tx <<<"$vnstat_out"
  if [[ -z "$last_year" || "$last_year" == *[!0-9]* ]] \
    || [[ -z "$last_mon" || "$last_mon" == *[!0-9]* ]] \
    || [[ -z "$last_tx" || "$last_tx" == *[!0-9]* ]]; then
    return 1
  fi

  if (( last_year > cur_year || (last_year == cur_year && last_mon > cur_mon) )); then
    return 1
  fi

  if (( last_year == cur_year && last_mon == cur_mon )); then
    month_tx="$last_tx"
  else
    # New month before vnstat's monthly row rotated; sum any saved daily rows for cur_month if present.
    month_tx=$(vnstat -i "$IFACE" --json d 2>/dev/null \
      | jq -r --argjson y "$cur_year" --argjson m "$cur_mon" \
        '[.interfaces[0].traffic.day[]? | select(.date.year == $y and .date.month == $m) | .tx] | add // 0' 2>/dev/null || echo 0)
    if [[ -z "$month_tx" || "$month_tx" == *[!0-9]* ]]; then
      month_tx=0
    fi
  fi

  state_month="$cur_month"
  prev_tx="$cur_tx"
  seeded=1

  local mib=$((month_tx / 1024 / 1024))
  local pct=$((month_tx * 100 / LIMIT_BYTES))
  echo "seeded baseline ($state_month): ${month_tx} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap"
}

sleep_interval() {
  sleep "$INTERVAL" &
  sleep_pid=$!
  wait "$sleep_pid" || true
  sleep_pid=""
}

load_state || true

while true; do
  if ! cur_tx=$(read_tx_bytes); then
    log_warn_once "read_tx" "failed to read /sys/class/net/$IFACE/statistics/tx_bytes; clamping conservatively"
    engage_cap "tx_bytes unreadable"
    (( seeded == 1 )) && write_state
    sleep_interval
    continue
  fi

  printf -v cur_month '%(%Y-%m)T' -1

  if (( seeded == 0 )); then
    if ! seed_from_vnstat "$cur_tx" "$cur_month"; then
      log_warn_once "vnstat_seed" "vnstat baseline not ready yet for $IFACE; clamping conservatively until ready"
      engage_cap "vnstat not ready"
      sleep_interval
      continue
    fi
    warn_state=""
  else
    if [[ "$cur_month" > "$state_month" ]]; then
      echo "month rollover: $state_month -> $cur_month (resetting monthly tx counter)"
      state_month="$cur_month"
      month_tx=0
      prev_tx="$cur_tx"
    elif [[ "$cur_month" < "$state_month" ]]; then
      log_warn_once "clock_back" "clock moved backwards ($state_month -> $cur_month); keeping counter"
      prev_tx="$cur_tx"
    elif (( cur_tx >= prev_tx )); then
      month_tx=$((month_tx + cur_tx - prev_tx))
      prev_tx="$cur_tx"
    else
      echo "WARN: $IFACE tx_bytes counter reset ($prev_tx -> $cur_tx); adding post-reset bytes"
      month_tx=$((month_tx + cur_tx))
      prev_tx="$cur_tx"
    fi
  fi

  if (( month_tx >= LIMIT_BYTES )); then
    mib=$((month_tx / 1024 / 1024))
    pct=$((month_tx * 100 / LIMIT_BYTES))
    engage_cap "outbound ${mib} MiB (${pct}% of ${LIMIT_GIB}GiB)"
  else
    clear_cap
    if [[ "$warn_state" != "clock_back" ]]; then
      warn_state=""
    fi
  fi

  write_state

  tick_count=$((tick_count + 1))
  if (( HEARTBEAT_EVERY > 0 && tick_count % HEARTBEAT_EVERY == 0 )); then
    mib=$((month_tx / 1024 / 1024))
    pct=$((month_tx * 100 / LIMIT_BYTES))
    echo "outbound traffic ($state_month): ${month_tx} bytes (${mib} MiB), ${pct}% of ${LIMIT_GIB}GiB cap (capped=${capped})"
  fi

  sleep_interval
done
