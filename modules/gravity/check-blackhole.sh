#!/bin/sh
# Screen direct Babel peers on a Gravity host for transit/forwarding blackholes.
# Safe: installs a single temporary /128 host route per probe and removes it via trap.
set -eu

ALL_LINKS=0
NTFY_URL_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all-links)
      ALL_LINKS=1
      shift
      ;;
    --ntfy-url-file)
      NTFY_URL_FILE="${2:-}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if ip link show gravity >/dev/null 2>&1; then
  TABLE=$(ip -d link show gravity | awk '/vrf table/ {for(i=1;i<=NF;i++) if($i=="table") print $(i+1)}' | head -n 1)
  TABLE=${TABLE:-200}
  VRF_EXEC="ip vrf exec gravity"
  SRC_IP=$(ip -6 addr show dev gravity scope global | awk '/inet6 / {sub(/\/.*/, "", $2); print $2; exit}')
else
  TABLE="main"
  VRF_EXEC=""
  SRC_IP=""
fi

PING_SRC=""
[ -n "$SRC_IP" ] && PING_SRC="-I $SRC_IP"

TMP_ROUTES=$(mktemp)
TMP_MAP=$(mktemp)
TMP_NBRS=$(mktemp)
TMP_CANARIES=$(mktemp)
TMP_BR=$(mktemp)
TMP_REPORT=$(mktemp)

cleanup() {
  while read -r p; do
    [ -n "$p" ] && ip -6 route del "$p/128" table "$TABLE" 2>/dev/null || true
  done < "$TMP_ROUTES"
  rm -f "$TMP_ROUTES" "$TMP_MAP" "$TMP_NBRS" "$TMP_CANARIES" "$TMP_BR" "$TMP_REPORT"
}
trap cleanup EXIT INT TERM

birdc "show babel routes" > "$TMP_BR"

# Self-originated /60 prefix (metric 0 in babel entries), if present
SELF_PFX=$(birdc "show babel entries" | awk '$1 ~ /^2a0c:b641:69c:.*::\/60$/ && $(NF-3) == 0 {print $1; exit}')

# Map interface -> "O=..., CN=..." (OpenWrt altname first, NixOS swanctl fallback)
ip -d link show | awk '
  /^[0-9]+: (gn|swan)/ { iface=$2; sub(/:$/, "", iface); sub(/@.*/, "", iface) }
  /Peer: O=/ {
    match($0, /Peer: O=[^,]+, CN=[^, ]+/)
    print iface, substr($0, RSTART+6, RLENGTH-6)
  }
' | sort -u > "$TMP_MAP"

if [ ! -s "$TMP_MAP" ] && command -v swanctl >/dev/null 2>&1; then
  swanctl --list-sas | awk '
    /remote '\''/ {
      match($0, /O=[^,]+, CN=[^,]+/)
      peer = substr($0, RSTART, RLENGTH)
    }
    /in  / {
      if (match($0, /0x[0-9a-f]+/)) {
        print "gn" substr($0, RSTART+2, RLENGTH-2), peer
      }
    }
  ' | sort -u > "$TMP_MAP"
fi

# Active Babel neighbors with a meaningful routing table (skip stub/dead links)
birdc "show babel neighbors" | awk 'NR>3 && $3 < 65535 && $4 >= 10 {print $2, $1, $3}' > "$TMP_NBRS"

# Auto-discover up to 4 healthy baseline canary targets (metric 60..260)
awk -v self="$SELF_PFX" '
  /\*/ && $1 ~ /^2a0c:b641:69c:.*::\/60$/ && $1 != self {
    for(i=1;i<=NF;i++) if($i ~ /^(gn|swan)/) {m=$(i+1); break}
    if (m >= 60 && m <= 260) print m, $1
  }
' "$TMP_BR" | sort -n | awk '!seen[$2]++' | head -n 12 | while read -r _m pfx; do
  ip="${pfx%::/60}::1"
  # shellcheck disable=SC2086
  if $VRF_EXEC ping -6 -c 1 -W 1 $PING_SRC "$ip" >/dev/null 2>&1; then
    echo "$ip $pfx" >> "$TMP_CANARIES"
    [ "$(wc -l < "$TMP_CANARIES")" -ge 4 ] && break
  fi
done

if [ ! -s "$TMP_CANARIES" ]; then
  echo "ERROR: could not find any reachable baseline canary targets" >&2
  exit 1
fi

HOST=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)
echo "Host: $HOST | Table: $TABLE | Canaries: $(awk '{printf "%s ", $1}' "$TMP_CANARIES")"
printf "%-14s %-34s %-6s %-6s %-10s %s\n" "IFACE" "PEER" "COST" "LL" "TRANSIT" "DETAIL"

seen=""
blackhole_count=0
while read -r ifname nh cost; do
  peer=$(awk -v i="$ifname" '$1==i {$1=""; sub(/^ /,""); print; exit}' "$TMP_MAP")
  [ -z "$peer" ] && peer="unknown"

  # Skip interfaces that disappeared after the initial birdc snapshot
  if ! ip link show dev "$ifname" >/dev/null 2>&1; then
    printf "%-14s %-34s %-6s %-6s %-10s %s\n" "$ifname" "$peer" "$cost" "-" "SKIP" "interface disappeared"
    continue
  fi

  if [ "$ALL_LINKS" -eq 0 ]; then
    case "$seen" in
      *"|$peer|"*) continue ;;
    esac
    seen="$seen|$peer|"
  fi

  # 1. Link-local ICMPv6 check (some peers filter fe80:: pings yet forward fine)
  if $VRF_EXEC ping -6 -c 1 -W 1 "${nh}%${ifname}" >/dev/null 2>&1; then
    ll="OK"
  else
    ll="FAIL"
  fi

  # 2. Test transit to up to 2 canaries not owned by this peer (cost+5 < metric < 65535)
  #    and not routed back through us (canary metric < self prefix metric via peer)
  self_via_p=$(awk -v i="$ifname" -v p="$SELF_PFX" '$1==p && $0 ~ i {for(k=1;k<=NF;k++) if($k==i){print $(k+1); exit}}' "$TMP_BR")
  tested=0
  passed=0
  gone=0
  detail=""

  while read -r cip cpfx; do
    cm=$(awk -v i="$ifname" -v p="$cpfx" '$1==p && $0 ~ i {for(k=1;k<=NF;k++) if($k==i){print $(k+1); exit}}' "$TMP_BR")
    [ -z "$cm" ] && continue
    [ "$cm" -ge 65535 ] && continue
    [ "$cm" -le $((cost + 5)) ] && continue
    if [ -n "$self_via_p" ] && [ "$cm" -ge "$self_via_p" ]; then
      continue
    fi

    if ! route_err=$(ip -6 route replace "$cip/128" via "$nh" dev "$ifname" table "$TABLE" 2>&1); then
      if ! ip link show dev "$ifname" >/dev/null 2>&1; then
        gone=1
        detail="interface disappeared"
        break
      fi
      echo "WARN: route replace failed on $ifname for $cip: $route_err" >&2
      detail="$detail $cip:ROUTE_ERR"
      continue
    fi
    echo "$cip" > "$TMP_ROUTES"
    tested=$((tested + 1))
    # shellcheck disable=SC2086
    if $VRF_EXEC ping -6 -c 2 -W 1 $PING_SRC "$cip" >/dev/null 2>&1; then
      passed=$((passed + 1))
      ip -6 route del "$cip/128" table "$TABLE" 2>/dev/null || true
      : > "$TMP_ROUTES"
      detail="via $cip"
      break
    fi
    ip -6 route del "$cip/128" table "$TABLE" 2>/dev/null || true
    : > "$TMP_ROUTES"
    detail="$detail $cip:FAIL"
    [ "$tested" -ge 2 ] && break
  done < "$TMP_CANARIES"

  if [ "$gone" -eq 1 ] || [ "$tested" -eq 0 ]; then
    status="SKIP"
  elif [ "$passed" -gt 0 ]; then
    status="OK"
  elif [ "$ll" = "OK" ]; then
    status="BLACKHOLE"
    blackhole_count=$((blackhole_count + 1))
  else
    status="DEAD"
  fi

  line=$(printf "%-14s %-34s %-6s %-6s %-10s %s" "$ifname" "$peer" "$cost" "$ll" "$status" "$detail")
  echo "$line"
  if [ "$status" = "BLACKHOLE" ]; then
    echo "$line" >> "$TMP_REPORT"
  fi
done < "$TMP_NBRS"

if [ "$blackhole_count" -gt 0 ] && [ -n "$NTFY_URL_FILE" ]; then
  if [ ! -r "$NTFY_URL_FILE" ]; then
    echo "ERROR: ntfy URL file is not readable: $NTFY_URL_FILE" >&2
    exit 1
  fi
  ntfy_url=$(tr -d '\r\n' < "$NTFY_URL_FILE")
  if [ -z "$ntfy_url" ]; then
    echo "ERROR: ntfy URL file is empty: $NTFY_URL_FILE" >&2
    exit 1
  fi
  # Pass URL via stdin --config so the secret path stays out of process argv
  TMP_BODY=$(mktemp)
  {
    printf 'Host: %s | Table: %s | Blackholes: %s\n\n' "$HOST" "$TABLE" "$blackhole_count"
    cat "$TMP_REPORT"
  } > "$TMP_BODY"
  {
    printf 'url = "%s"\n' "$ntfy_url"
  } | curl --fail --silent --show-error --max-time 15 \
    --config - \
    -H "Title: Gravity blackhole detected on $HOST ($blackhole_count)" \
    -H "Priority: high" \
    -H "Tags: warning" \
    --data-binary "@$TMP_BODY" \
    >/dev/null
  rm -f "$TMP_BODY"
  echo "Reported $blackhole_count blackhole peer(s) via ntfy"
fi
