# Gravity overlay network status and diagnostics utility.
# Invoked via Nix-generated wrapper in modules/gravity/default.nix which sets GRAVITY_* env vars.

export LC_ALL=C

HOST="${GRAVITY_HOST:-$(uname -n)}"
TABLE="${GRAVITY_TABLE:-200}"
STATEFUL_TABLE="${GRAVITY_STATEFUL_TABLE:-201}"
STATELES_TABLE="${GRAVITY_STATELES_TABLE:-202}"
ADDRESSES="${GRAVITY_ADDRESSES:-}"
IPSEC_ENABLED="${GRAVITY_IPSEC_ENABLED:-0}"
ORG="${GRAVITY_ORG:-}"
CN="${GRAVITY_CN:-$HOST}"
BIRD_ENABLED="${GRAVITY_BIRD_ENABLED:-0}"
BIRD_EXIT="${GRAVITY_BIRD_EXIT:-0}"
BIRD_PREFIX="${GRAVITY_BIRD_PREFIX:-}"
SRV6_ENABLED="${GRAVITY_SRV6_ENABLED:-0}"
SRV6_PREFIX="${GRAVITY_SRV6_PREFIX:-}"
DIVI_ENABLED="${GRAVITY_DIVI_ENABLED:-0}"
DIVI_PREFIX="${GRAVITY_DIVI_PREFIX:-}"
ANYCAST_PLAT_ENABLED="${GRAVITY_ANYCAST_PLAT_ENABLED:-0}"
ANYCAST_PLAT_PREFIX="${GRAVITY_ANYCAST_PLAT_PREFIX:-}"
RELOAD_ENABLED="${GRAVITY_RELOAD_ENABLED:-0}"
SYNC_ENABLED="${GRAVITY_SYNC_ENABLED:-0}"
RANET_ENABLED="${GRAVITY_RANET_ENABLED:-0}"
BLACKHOLE_TIMER="${GRAVITY_BLACKHOLE_TIMER:-0}"
TRAFFIC_CAP_ENABLED="${GRAVITY_TRAFFIC_CAP_ENABLED:-0}"
BLACKHOLE_SCRIPT="${GRAVITY_BLACKHOLE_SCRIPT:-}"
BACKBONE_PREFIX="${GRAVITY_BACKBONE_PREFIX:-2a0c:b641:69c::/48}"
OWN_ORGS="${GRAVITY_OWN_ORGS:-gowee gowee-isolated}"
if [[ -n "$ORG" ]] && [[ " $OWN_ORGS " != *" $ORG "* ]]; then
  OWN_ORGS="${OWN_ORGS:+${OWN_ORGS} }${ORG}"
fi
REGISTRY_FILE="${GRAVITY_REGISTRY_FILE:-/var/lib/gravity/registry.json}"
KERNEL_VERSION="$(uname -r)"
IS_ROOT=0
(( EUID == 0 )) && IS_ROOT=1

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

CMD=""
OPT_ALL=0
OPT_ORG=""
OPT_CONNECTING=0
OPT_MISSING=0
OPT_ACTIVE=0
OPT_ALL_LINKS=0
OPT_JSON=0
OPT_NO_COLOR=0
OPT_WATCH_INTERVAL=5
OPT_ROUTE_PREFIX=""

usage() {
  cat <<'EOF'
Usage: gravity [command] [options]

Commands:
  status              Show overlay status summary and health (default)
  diag                Run Gravity configuration and runtime diagnostics
  peers               Show IPsec SAs and Babel neighbors
  routes              Show Babel routing table (enriched with peer CN)
  blackhole           Run Babel transit blackhole probe (check-blackhole.sh)
  pause               Stop and runtime-mask routing/IPsec/timers until resume/reboot
  resume              Unmask and restart runtime-paused Gravity units
  watch [seconds]     Continuously refresh status (default: 5s)

Options:
  --all               Show all peers/routes instead of filtered summary
  --org <name>        Filter peers by organization (with 'peers')
  --connecting        Include CONNECTING SAs (with 'peers')
  --missing           Show only gn* links missing Babel/SA or 0-RX (with 'peers')
  --active            Run active transit & fleet ping probes (with 'diag')
  --all-links         Test every link per peer (with 'blackhole' or 'diag --active')
  --prefix <substr>   Filter routes by prefix substring (with 'routes')
  --json              Output JSON (with 'status' or 'diag')
  --no-color          Disable ANSI colors
  -h, --help          Show this help
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --all)
      OPT_ALL=1
      shift
      ;;
    --org)
      if (( $# < 2 )); then
        echo "Missing argument for --org" >&2
        exit 2
      fi
      OPT_ORG="$2"
      shift 2
      ;;
    --connecting)
      OPT_CONNECTING=1
      shift
      ;;
    --missing)
      OPT_MISSING=1
      shift
      ;;
    --active)
      OPT_ACTIVE=1
      shift
      ;;
    --all-links)
      OPT_ALL_LINKS=1
      shift
      ;;
    --prefix)
      if (( $# < 2 )); then
        echo "Missing argument for --prefix" >&2
        exit 2
      fi
      OPT_ROUTE_PREFIX="$2"
      shift 2
      ;;
    --json)
      OPT_JSON=1
      shift
      ;;
    --no-color)
      OPT_NO_COLOR=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "$CMD" ]]; then
        case "$1" in
          status|diag|check|peers|routes|blackhole|pause|resume|watch)
            CMD="$1"
            [[ "$CMD" == "check" ]] && CMD="diag"
            ;;
          *)
            echo "Unknown command: $1" >&2
            usage >&2
            exit 2
            ;;
        esac
      elif [[ "$CMD" == "watch" ]]; then
        OPT_WATCH_INTERVAL="$1"
      else
        echo "Unexpected argument: $1" >&2
        usage >&2
        exit 2
      fi
      shift
      ;;
  esac
done

[[ -z "$CMD" ]] && CMD="status"

if [[ "$CMD" == "watch" ]]; then
  if [[ ! "$OPT_WATCH_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]] || awk -v i="$OPT_WATCH_INTERVAL" 'BEGIN { exit !(i <= 0) }'; then
    echo "Invalid watch interval: $OPT_WATCH_INTERVAL" >&2
    exit 2
  fi
fi

# Colors
C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW=""
init_colors() {
  if (( OPT_NO_COLOR == 0 && OPT_JSON == 0 )) && [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
  fi
}

fmt_bytes() {
  local b="${1:-0}"
  awk -v b="$b" 'BEGIN {
    if (b >= 1099511627776) printf "%.1fT", b / 1099511627776
    else if (b >= 1073741824) printf "%.1fG", b / 1073741824
    else if (b >= 1048576) printf "%.1fM", b / 1048576
    else if (b >= 1024) printf "%.1fK", b / 1024
    else printf "%dB", b
  }'
}

fmt_age() {
  local s="${1:-0}"
  if (( s < 60 )); then
    printf '%ds' "$s"
  elif (( s < 3600 )); then
    printf '%dm' "$((s / 60))"
  elif (( s < 86400 )); then
    printf '%dh%dm' "$((s / 3600))" "$(((s % 3600) / 60))"
  else
    printf '%dd%dh' "$((s / 86400))" "$(((s % 86400) / 3600))"
  fi
}

version_ge() {
  local a="$1" b="$2"
  [[ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | head -n 1)" == "$b" ]]
}

# Global state populated by collect_all()
CAPPED=0
PAUSED=0
PAUSED_UNITS=""
REG_EXISTS=0
REG_VALID=0
REG_AGE_S=-1
REG_ORGS=0
REG_NODES=0
REG_OWN_ORG_PEERS=0

LINKS_JSON="[]"
GN_LINKS_TSV=""
GN_TOTAL=0
GN_UP=0

UNITS_TSV=""
UNITS_TOTAL=0
UNITS_OK=0
UNITS_FAILED=""
UNITS_SHOW_ERR=""

SAS_TSV=""
SA_EST_TOTAL=0
SA_CONN_TOTAL=0
SA_V4_EST=0
SA_V6_EST=0
SWANCTL_ERR=""

BABEL_PROTOS_TSV=""
BABEL_NBRS_TSV=""
BABEL_ROUTES_TSV=""
BIRDC_ERR=""
BABEL_NBR_TOTAL=0
BABEL_BEST_TOTAL=0

JOINED_PEERS_TSV=""
EXIT_SUMMARY=""
EXIT_KIND="none"
EXIT_PEER=""
EXIT_IFACE=""
EXIT_COST="null"
EXIT_RTT_MS="null"
BGP_VULTR_STATE=""

DIAG_CHECKS_TSV=""
DIAG_PASS=0
DIAG_WARN=0
DIAG_FAIL=0

add_diag() {
  local level="$1" name="$2" detail="$3"
  DIAG_CHECKS_TSV+="${level}"$'\t'"${name}"$'\t'"${detail}"$'\n'
  case "$level" in
    PASS) DIAG_PASS=$((DIAG_PASS + 1)) ;;
    WARN) DIAG_WARN=$((DIAG_WARN + 1)) ;;
    FAIL) DIAG_FAIL=$((DIAG_FAIL + 1)) ;;
  esac
}

is_unit_runtime_masked() {
  local u="$1"
  [[ -L "/run/systemd/system/${u}" && "$(readlink "/run/systemd/system/${u}" 2>/dev/null || true)" == "/dev/null" ]]
}

collect_pause_units() {
  PAUSE_TIMERS=()
  PAUSE_SERVICES=()
  PAUSE_START_UNITS=()
  PAUSE_MASK_UNITS=()

  if [[ "$RELOAD_ENABLED" == "1" ]]; then
    PAUSE_TIMERS+=("gravity-registry.timer")
    PAUSE_SERVICES+=("gravity-registry.service")
  fi
  if [[ "$BLACKHOLE_TIMER" == "1" ]]; then
    PAUSE_TIMERS+=("gravity-blackhole-check.timer")
    PAUSE_SERVICES+=("gravity-blackhole-check.service")
  fi
  if [[ "$SYNC_ENABLED" == "1" ]]; then
    PAUSE_TIMERS+=("gravity-sync.timer")
    PAUSE_SERVICES+=("gravity-sync.service" "gravity-sync-auth.service")
    PAUSE_START_UNITS+=("gravity-sync-auth.service")
  fi
  if [[ "$BIRD_ENABLED" == "1" ]]; then
    PAUSE_SERVICES+=("bird.service")
    PAUSE_START_UNITS+=("bird.service")
  fi
  if [[ "$IPSEC_ENABLED" == "1" ]]; then
    # Include charon-kernel.service explicitly because PartOf=strongswan-swanctl.service
    # stops it indirectly when strongswan-swanctl stops.
    PAUSE_SERVICES+=("gravity-ipsec.service" "strongswan-swanctl.service" "charon-kernel.service")
    PAUSE_START_UNITS+=("gravity-ipsec.service" "strongswan-swanctl.service" "charon-kernel.service")
  fi
  if (( ${#PAUSE_TIMERS[@]} > 0 )); then
    PAUSE_START_UNITS+=("${PAUSE_TIMERS[@]}")
    PAUSE_MASK_UNITS+=("${PAUSE_TIMERS[@]}")
  fi
  if (( ${#PAUSE_SERVICES[@]} > 0 )); then
    PAUSE_MASK_UNITS+=("${PAUSE_SERVICES[@]}")
  fi
  return 0
}

cmd_pause() {
  if (( IS_ROOT == 0 )); then
    echo "gravity pause must run as root" >&2
    exit 2
  fi
  local -a PAUSE_TIMERS=() PAUSE_SERVICES=() PAUSE_START_UNITS=() PAUSE_MASK_UNITS=()
  collect_pause_units
  if (( ${#PAUSE_MASK_UNITS[@]} == 0 )); then
    echo "No manageable Gravity units enabled on ${HOST}."
    return 0
  fi

  local stop_rc=0
  # Stop and runtime-mask timers first so nothing triggers mid-shutdown, while
  # keeping service After= definitions intact for the graceful stop below.
  if (( ${#PAUSE_TIMERS[@]} > 0 )); then
    systemctl stop -- "${PAUSE_TIMERS[@]}" || stop_rc=$?
    systemctl mask --runtime -- "${PAUSE_TIMERS[@]}" || stop_rc=$?
  fi
  # Single stop call preserves transitive reverse-After= ordering:
  # bird.service -> gravity-ipsec.service -> strongswan-swanctl.service.
  # Still mask even if stop reported an error so units are not left half-active/restarting.
  if (( ${#PAUSE_SERVICES[@]} > 0 )); then
    systemctl stop -- "${PAUSE_SERVICES[@]}" || stop_rc=$?
    systemctl mask --runtime -- "${PAUSE_SERVICES[@]}" || stop_rc=$?
  fi

  printf 'Paused Gravity on %s (runtime-masked until %sresume%s or reboot; VRF/SRv6/tayga/sync-sshd kept up):\n' \
    "$HOST" "$C_BOLD" "$C_RESET"
  printf '  %s\n' "${PAUSE_MASK_UNITS[@]}"
  if (( stop_rc != 0 )); then
    echo "Warning: one or more systemctl stop/mask operations failed (exit ${stop_rc})." >&2
    return "$stop_rc"
  fi
}

cmd_resume() {
  if (( IS_ROOT == 0 )); then
    echo "gravity resume must run as root" >&2
    exit 2
  fi
  local -a PAUSE_TIMERS=() PAUSE_SERVICES=() PAUSE_START_UNITS=() PAUSE_MASK_UNITS=()
  collect_pause_units
  if (( ${#PAUSE_MASK_UNITS[@]} == 0 )); then
    echo "No manageable Gravity units enabled on ${HOST}."
    return 0
  fi

  local -a to_unmask=()
  local u
  for u in "${PAUSE_MASK_UNITS[@]}"; do
    is_unit_runtime_masked "$u" && to_unmask+=("$u")
  done
  if (( ${#to_unmask[@]} > 0 )); then
    systemctl unmask --runtime -- "${to_unmask[@]}"
  fi

  if [[ "$TRAFFIC_CAP_ENABLED" == "1" && -e /run/traffic-cap/capped ]]; then
    echo "Unmasked Gravity units on ${HOST}, but /run/traffic-cap/capped is present; skipping start." >&2
    return 0
  fi

  if (( ${#PAUSE_START_UNITS[@]} > 0 )); then
    systemctl start -- "${PAUSE_START_UNITS[@]}"
  fi

  printf 'Resumed Gravity on %s (started %d units%s):\n' \
    "$HOST" "${#PAUSE_START_UNITS[@]}" \
    "$( (( ${#to_unmask[@]} > 0 )) && printf ', unmasked %d' "${#to_unmask[@]}" || printf '' )"
  if (( ${#PAUSE_START_UNITS[@]} > 0 )); then
    printf '  %s\n' "${PAUSE_START_UNITS[@]}"
  fi
}

collect_traffic_cap() {
  CAPPED=0
  if [[ "$TRAFFIC_CAP_ENABLED" == "1" && -e /run/traffic-cap/capped ]]; then
    CAPPED=1
  fi
  PAUSED=0
  PAUSED_UNITS=""
  local -a PAUSE_TIMERS=() PAUSE_SERVICES=() PAUSE_START_UNITS=() PAUSE_MASK_UNITS=()
  collect_pause_units
  local u
  for u in "${PAUSE_MASK_UNITS[@]}"; do
    if is_unit_runtime_masked "$u"; then
      PAUSED=1
      PAUSED_UNITS+="${PAUSED_UNITS:+, }${u}"
    fi
  done
}

collect_registry() {
  REG_EXISTS=0
  REG_VALID=0
  REG_AGE_S=-1
  REG_ORGS=0
  REG_NODES=0
  REG_OWN_ORG_PEERS=0

  if [[ -s "$REGISTRY_FILE" ]]; then
    REG_EXISTS=1
    local mtime now
    if mtime=$(stat -c %Y "$REGISTRY_FILE" 2>/dev/null); then
      now=$(date +%s)
      REG_AGE_S=$((now - mtime))
    fi
    local reg_summary
    if reg_summary=$(jq -r --arg org "$ORG" --arg cn "$CN" '
      if type == "array" then
        [
          length,
          ([.[].nodes[]?] | length),
          ([.[] | select(.organization? == $org) | .nodes[]?.common_name | select(. != $cn)] | unique | length)
        ] | @tsv
      else
        error("unexpected registry type")
      end
    ' "$REGISTRY_FILE" 2>/dev/null); then
      REG_VALID=1
      IFS=$'\t' read -r REG_ORGS REG_NODES REG_OWN_ORG_PEERS <<<"$reg_summary"
    fi
  fi
}

collect_units() {
  local -a units=(
    "gravity-rules.service"
    "sys-subsystem-net-devices-gravity.device"
  )
  [[ "$RANET_ENABLED" == "1" ]] && units+=("gravity.service")
  if [[ "$IPSEC_ENABLED" == "1" ]]; then
    units+=("strongswan-swanctl.service" "charon-kernel.service" "gravity-ipsec.service")
  fi
  [[ "$BIRD_ENABLED" == "1" ]] && units+=("bird.service")
  [[ "$SRV6_ENABLED" == "1" ]] && units+=("gravity-srv6.service")
  [[ "$DIVI_ENABLED" == "1" ]] && units+=("tayga@divi.service" "tayga@nat64.service")
  [[ "$ANYCAST_PLAT_ENABLED" == "1" ]] && units+=("tayga@plat.service")
  [[ "$RELOAD_ENABLED" == "1" ]] && units+=("gravity-registry.timer" "gravity-registry.service")
  [[ "$BLACKHOLE_TIMER" == "1" ]] && units+=("gravity-blackhole-check.timer" "gravity-blackhole-check.service")
  [[ "$SYNC_ENABLED" == "1" ]] && units+=("gravity-sync.timer" "gravity-sync.service" "gravity-sync-auth.service")

  UNITS_TSV=""
  UNITS_TOTAL=0
  UNITS_OK=0
  UNITS_FAILED=""
  UNITS_SHOW_ERR=""

  local show_out=""
  if ! show_out=$(systemctl show --property=Id,ActiveState,SubState,Result,ConditionResult -- "${units[@]}" 2>&1); then
    UNITS_SHOW_ERR="${show_out%%$'\n'*}"
    return 0
  fi

  local masked_list="" u health _a _s _r
  for u in "${units[@]}"; do
    is_unit_runtime_masked "$u" && masked_list+=" ${u} "
  done

  local parsed
  parsed=$(awk -v capped="$CAPPED" -v masked_list="$masked_list" '
    function flush() {
      if (id == "") return
      is_oneshot_timer_svc = (id == "gravity-registry.service" || id == "gravity-blackhole-check.service" || id == "gravity-sync.service" || id == "gravity-sync-auth.service")
      is_cap_managed = (id == "bird.service" || id == "strongswan-swanctl.service" || id == "charon-kernel.service" || id == "gravity-ipsec.service" || id == "gravity-registry.timer" || id == "gravity-registry.service")
      is_rt_masked = (index(masked_list, " " id " ") > 0)
      if (is_rt_masked && active != "active") {
        health = "paused"
      } else if (capped == "1" && is_cap_managed && active != "active") {
        health = "capped"
      } else if (cond == "no" && active == "inactive") {
        health = "skipped"
      } else if (is_oneshot_timer_svc) {
        if (active == "active" || active == "activating" || (active == "inactive" && (result == "success" || result == ""))) {
          health = "ok"
        } else {
          health = "fail"
        }
      } else {
        if (active == "active") {
          health = "ok"
        } else {
          health = "fail"
        }
      }
      printf "%s\t%s\t%s\t%s\t%s\n", id, health, active, sub_st, (result != "" ? result : "-")
      id = ""; active = ""; sub_st = ""; result = ""; cond = ""
    }
    /^$/ { flush(); next }
    /^Id=/ { id = substr($0, 4); next }
    /^ActiveState=/ { active = substr($0, 13); next }
    /^SubState=/ { sub_st = substr($0, 10); next }
    /^Result=/ { result = substr($0, 8); next }
    /^ConditionResult=/ { cond = substr($0, 17); next }
    END { flush() }
  ' <<<"$show_out")

  UNITS_TSV="$parsed"
  while IFS=$'\t' read -r u health _a _s _r; do
    [[ -z "$u" ]] && continue
    UNITS_TOTAL=$((UNITS_TOTAL + 1))
    if [[ "$health" == "ok" || "$health" == "capped" || "$health" == "paused" || "$health" == "skipped" ]]; then
      UNITS_OK=$((UNITS_OK + 1))
    else
      UNITS_FAILED+="${UNITS_FAILED:+, }${u}(${_a}/${_r})"
    fi
  done <<<"$UNITS_TSV"
}

collect_links() {
  LINKS_JSON=$(ip -j -d -s link show 2>/dev/null || printf '[]')

  GN_LINKS_TSV=$(jq -r '
    .[] | select(.ifname | test("^(gn|swan)")) |
    [
      .ifname,
      (if ((.flags // []) | index("UP")) != null then "UP" else "DOWN" end),
      (.mtu // 0),
      (.master // "-"),
      (.linkinfo.info_data.if_id // "-"),
      (.stats64.rx.bytes // 0),
      (.stats64.tx.bytes // 0),
      (.stats64.rx.packets // 0),
      (.stats64.tx.packets // 0),
      (.stats64.rx.errors // 0),
      (.stats64.tx.errors // 0),
      (([.altnames[]? | select(startswith("Peer: "))] | .[0]) // "-")
    ] | @tsv
  ' <<<"$LINKS_JSON" 2>/dev/null || true)

  GN_TOTAL=0
  GN_UP=0
  local ifname up _rest
  while IFS=$'\t' read -r ifname up _rest; do
    [[ -z "$ifname" ]] && continue
    GN_TOTAL=$((GN_TOTAL + 1))
    [[ "$up" == "UP" ]] && GN_UP=$((GN_UP + 1))
  done <<<"$GN_LINKS_TSV"
}

collect_sas() {
  SAS_TSV=""
  SA_EST_TOTAL=0
  SA_CONN_TOTAL=0
  SA_V4_EST=0
  SA_V6_EST=0
  SWANCTL_ERR=""

  [[ "$IPSEC_ENABLED" != "1" ]] && return 0
  if (( IS_ROOT == 0 )); then
    SWANCTL_ERR="requires root"
    return 0
  fi

  local raw=""
  if ! raw=$(swanctl --list-sas 2>&1); then
    SWANCTL_ERR="${raw%%$'\n'*}"
    return 0
  fi

  SAS_TSV=$(awk '
    function norm_gn(hex,   h) {
      h = tolower(hex)
      sub(/^0x/, "", h)
      while (length(h) < 8) h = "0" h
      return "gn" h
    }
    function emit(state_c, iface_c) {
      if (ike_name == "") return
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n",
        peer_org, peer_cn, family, ike_state, state_c, iface_c,
        remote_ip, est_s, rx_b, tx_b, rx_p, tx_p, ike_id
    }
    function flush_ike() {
      if (ike_name == "") return
      if (has_child && !child_emitted) {
        emit(child_state, child_iface)
      } else if (!has_child) {
        emit("-", "-")
      }
    }
    /^[^[:space:]].*: #[0-9]+,/ {
      flush_ike()
      ike_name = $1; sub(/:$/, "", ike_name)
      split($0, p, ", ")
      ike_id = p[1]; sub(/^.*#/, "", ike_id)
      ike_state = p[2]
      remote_ip = "-"; family = "-"
      peer_org = "-"; peer_cn = "-"
      est_s = 0
      has_child = 0; child_emitted = 0
      child_state = "-"; child_iface = "-"
      rx_b = 0; tx_b = 0; rx_p = 0; tx_p = 0
      next
    }
    /^[[:space:]]+remote[[:space:]]+/ {
      if (match($0, /'\''[^'\'']*'\''/)) {
        rid = substr($0, RSTART + 1, RLENGTH - 2)
        if (rid == "%any") {
          peer_org = "-"
          peer_cn = "(any)"
        } else {
          if (match(rid, /O=[^,]+/)) peer_org = substr(rid, RSTART + 2, RLENGTH - 2)
          if (match(rid, /CN=[^,]+/)) peer_cn = substr(rid, RSTART + 3, RLENGTH - 3)
        }
      }
      if (match($0, /@ [^[]+/)) {
        remote_ip = substr($0, RSTART + 2, RLENGTH - 2)
        family = (index(remote_ip, ":") > 0 ? "ip6" : "ip4")
      }
      next
    }
    /^[[:space:]]+established [0-9]+s ago/ {
      if (match($0, /established [0-9]+s/)) {
        est_s = substr($0, RSTART + 12, RLENGTH - 13) + 0
      }
      next
    }
    /^[[:space:]]+[^[:space:]]+: #[0-9]+, reqid [0-9]+,/ {
      if (has_child && !child_emitted) {
        emit(child_state, child_iface)
      }
      has_child = 1
      child_emitted = 0
      split($0, cp, ", ")
      child_state = cp[3]
      child_iface = "-"
      rx_b = 0; tx_b = 0; rx_p = 0; tx_p = 0
      next
    }
    /^[[:space:]]+in[[:space:]]+/ {
      if (match($0, /\|0x[0-9a-fA-F]+/)) {
        child_iface = norm_gn(substr($0, RSTART + 1, RLENGTH - 1))
      }
      if (match($0, /[0-9]+ bytes,[[:space:]]*[0-9]+ packets/)) {
        s = substr($0, RSTART, RLENGTH)
        split(s, nums, /[^0-9]+/)
        rx_b = nums[1] + 0
        rx_p = nums[2] + 0
      }
      next
    }
    /^[[:space:]]+out[[:space:]]+/ {
      if (child_iface == "-" && match($0, /\|0x[0-9a-fA-F]+/)) {
        child_iface = norm_gn(substr($0, RSTART + 1, RLENGTH - 1))
      }
      if (match($0, /[0-9]+ bytes,[[:space:]]*[0-9]+ packets/)) {
        s = substr($0, RSTART, RLENGTH)
        split(s, nums, /[^0-9]+/)
        tx_b = nums[1] + 0
        tx_p = nums[2] + 0
      }
      emit(child_state, child_iface)
      child_emitted = 1
      next
    }
    END { flush_ike() }
  ' <<<"$raw")

  local sa_counts
  sa_counts=$(awk -F'\t' '
    !seen[$13]++ {
      if ($4 == "ESTABLISHED") {
        est++
        if ($3 == "ip4") v4++
        else if ($3 == "ip6") v6++
      } else if ($4 == "CONNECTING") {
        conn++
      }
    }
    END { printf "%d\t%d\t%d\t%d\n", est+0, conn+0, v4+0, v6+0 }
  ' <<<"$SAS_TSV")
  IFS=$'\t' read -r SA_EST_TOTAL SA_CONN_TOTAL SA_V4_EST SA_V6_EST <<<"$sa_counts"
}

collect_babel() {
  local include_protos="${1:-1}"
  BABEL_PROTOS_TSV=""
  BABEL_NBRS_TSV=""
  BABEL_ROUTES_TSV=""
  BIRDC_ERR=""
  BABEL_NBR_TOTAL=0
  BABEL_BEST_TOTAL=0
  BGP_VULTR_STATE=""

  [[ "$BIRD_ENABLED" != "1" ]] && return 0
  if (( IS_ROOT == 0 )); then
    BIRDC_ERR="requires root"
    return 0
  fi

  if [[ "$include_protos" == "1" ]]; then
    local protos_raw=""
    if ! protos_raw=$(birdc "show protocols" 2>&1); then
      BIRDC_ERR="${protos_raw%%$'\n'*}"
      return 0
    fi

    BABEL_PROTOS_TSV=$(awk '
      /^BIRD / || /^Name / || /^$/ { next }
      {
        info = ""
        for (i = 6; i <= NF; i++) info = info (info == "" ? "" : " ") $i
        printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $5, (info == "" ? "-" : info)
      }
    ' <<<"$protos_raw")

    BGP_VULTR_STATE=$(awk -F'\t' '$1 == "vultr" { print $4 ( $6 != "-" ? " (" $6 ")" : "" ); exit }' <<<"$BABEL_PROTOS_TSV")
  fi

  local nbrs_raw=""
  if ! nbrs_raw=$(birdc "show babel neighbors" 2>&1); then
    [[ "$include_protos" != "1" ]] && BIRDC_ERR="${nbrs_raw%%$'\n'*}"
    nbrs_raw=""
  fi
  if [[ -n "$nbrs_raw" ]]; then
    BABEL_NBRS_TSV=$(awk '
      /^BIRD / || /^babel/ || /^IP address/ || /^$/ { next }
      NF >= 7 && $2 ~ /^(gn|swan)/ {
        rtt = (NF >= 8 ? $8 : "-")
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, $1, $3, $4, $5, $6, $7, rtt
      }
    ' <<<"$nbrs_raw")
  fi

  local routes_raw=""
  if routes_raw=$(birdc "show babel routes" 2>/dev/null); then
    BABEL_ROUTES_TSV=$(awk '
      /^BIRD / || /^babel/ || /^Prefix/ || /^$/ { next }
      {
        if ($2 == "from") {
          pfx = $1 " from " $3
          idx = 4
        } else {
          pfx = $1
          idx = 2
        }
        nh = $(idx)
        iface = $(idx + 1)
        metric = $(idx + 2)
        f = $(idx + 3)
        if (f == "*" || f == "+") {
          flag = f
          seqno = $(idx + 4)
          expires = $(idx + 5)
        } else {
          flag = "-"
          seqno = $(idx + 3)
          expires = $(idx + 4)
        }
        if (iface ~ /^(gn|swan)/) {
          printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", pfx, nh, iface, metric, flag, seqno, expires
        }
      }
    ' <<<"$routes_raw")
  fi

  local _if _rest
  while IFS=$'\t' read -r _if _rest; do
    [[ -z "$_if" ]] && continue
    BABEL_NBR_TOTAL=$((BABEL_NBR_TOTAL + 1))
  done <<<"$BABEL_NBRS_TSV"

  BABEL_BEST_TOTAL=$(awk -F'\t' '$5 == "*" { c++ } END { print c + 0 }' <<<"$BABEL_ROUTES_TSV")
}

correlate_peers() {
  local compute_exit="${1:-1}"
  # Build unified peer table keyed by interface name (plus any SA without interface).
  # Output columns:
  # 1:org 2:cn 3:iface 4:link_up 5:fam 6:ike_st 7:child_st 8:cost 9:nbr_routes
  # 10:hellos 11:rtt 12:rx_b 13:tx_b 14:rx_p 15:tx_p 16:best_routes 17:remote_ip 18:est_s
  # 19:lnk_rxb 20:lnk_txb
  local tmp_links="$TMP_DIR/links.tsv" tmp_sas="$TMP_DIR/sas.tsv" tmp_nbrs="$TMP_DIR/nbrs.tsv" tmp_routes="$TMP_DIR/routes.tsv"

  printf '%s\n' "$GN_LINKS_TSV" >"$tmp_links"
  printf '%s\n' "$SAS_TSV" >"$tmp_sas"
  printf '%s\n' "$BABEL_NBRS_TSV" >"$tmp_nbrs"
  printf '%s\n' "$BABEL_ROUTES_TSV" >"$tmp_routes"

  JOINED_PEERS_TSV=$(awk -F'\t' '
    FILENAME == ARGV[1] {
      if ($1 == "") next
      lnk_seen[$1] = 1
      lnk_up[$1] = $2
      lnk_rxb[$1] = $6; lnk_txb[$1] = $7
      lnk_rxp[$1] = $8; lnk_txp[$1] = $9
      lnk_alt[$1] = $12
      if ($12 ~ /^Peer: /) {
        if (match($12, /O=[^,]+/)) lnk_org[$1] = substr($12, RSTART + 2, RLENGTH - 2)
        if (match($12, /CN=[^, ]+/)) lnk_cn[$1] = substr($12, RSTART + 3, RLENGTH - 3)
      }
      next
    }
    FILENAME == ARGV[2] {
      if ($1 == "") next
      iface = $6
      if (iface != "-" && ($4 == "ESTABLISHED" || !(iface in sa_ike))) {
        sa_org[iface] = $1
        sa_cn[iface] = $2
        sa_fam[iface] = $3
        sa_ike[iface] = $4
        sa_cst[iface] = $5
        sa_rip[iface] = $7
        sa_est[iface] = $8
        sa_rxb[iface] = $9
        sa_txb[iface] = $10
        sa_rxp[iface] = $11
        sa_txp[iface] = $12
      }
      next
    }
    FILENAME == ARGV[3] {
      if ($1 == "") next
      nbr_cost[$1] = $3
      nbr_routes[$1] = $4
      nbr_hellos[$1] = $5
      nbr_rtt[$1] = $8
      next
    }
    FILENAME == ARGV[4] {
      if ($1 == "" || $5 != "*") next
      best_cnt[$3]++
      next
    }
    END {
      for (ifc in lnk_seen) {
        org = (ifc in sa_org ? sa_org[ifc] : (ifc in lnk_org ? lnk_org[ifc] : "-"))
        cn = (ifc in sa_cn ? sa_cn[ifc] : (ifc in lnk_cn ? lnk_cn[ifc] : "-"))
        fam = (ifc in sa_fam ? sa_fam[ifc] : "-")
        ike = (ifc in sa_ike ? sa_ike[ifc] : "-")
        cst = (ifc in sa_cst ? sa_cst[ifc] : "-")
        cost = (ifc in nbr_cost ? nbr_cost[ifc] : "-")
        nrt = (ifc in nbr_routes ? nbr_routes[ifc] : "-")
        hel = (ifc in nbr_hellos ? nbr_hellos[ifc] : "-")
        rtt = (ifc in nbr_rtt ? nbr_rtt[ifc] : "-")
        rxb = (ifc in sa_rxb ? sa_rxb[ifc] : lnk_rxb[ifc])
        txb = (ifc in sa_txb ? sa_txb[ifc] : lnk_txb[ifc])
        rxp = (ifc in sa_rxp ? sa_rxp[ifc] : lnk_rxp[ifc])
        txp = (ifc in sa_txp ? sa_txp[ifc] : lnk_txp[ifc])
        brc = (ifc in best_cnt ? best_cnt[ifc] : 0)
        rip = (ifc in sa_rip ? sa_rip[ifc] : "-")
        est = (ifc in sa_est ? sa_est[ifc] : 0)
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%s\t%s\t%s\n",
          org, cn, ifc, lnk_up[ifc], fam, ike, cst, cost, nrt, hel, rtt, rxb, txb, rxp, txp, brc, rip, est, lnk_rxb[ifc], lnk_txb[ifc]
      }
    }
  ' "$tmp_links" "$tmp_sas" "$tmp_nbrs" "$tmp_routes" | sort -t$'\t' -k1,1 -k2,2 -k5,5)

  # Determine exit summary + structured exit fields
  EXIT_KIND="none"
  EXIT_PEER=""
  EXIT_IFACE=""
  EXIT_COST="null"
  EXIT_RTT_MS="null"
  [[ "$compute_exit" != "1" ]] && return 0
  if [[ "$BIRD_ENABLED" != "1" ]]; then
    EXIT_KIND="disabled"
    EXIT_SUMMARY="disabled"
  elif [[ "$BIRD_EXIT" == "1" ]]; then
    EXIT_KIND="local"
    EXIT_SUMMARY="local exit (bgp vultr: ${BGP_VULTR_STATE:-unknown})"
  else
    local exit_line
    exit_line=$(awk -F'\t' -v pfx="::/0 from ${BACKBONE_PREFIX}" '$1 == pfx && $5 == "*" { print $3 "\t" $4; exit }' <<<"$BABEL_ROUTES_TSV")
    if [[ -n "$exit_line" ]]; then
      local e_ifc e_cost e_info e_peer e_rtt
      IFS=$'\t' read -r e_ifc e_cost <<<"$exit_line"
      e_info=$(awk -F'\t' -v i="$e_ifc" '$3 == i {
        p = ($1 != "-" ? $1 "/" $2 : $2)
        print p "\t" $11
        exit
      }' <<<"$JOINED_PEERS_TSV")
      IFS=$'\t' read -r e_peer e_rtt <<<"$e_info"
      EXIT_KIND="peer"
      EXIT_PEER="${e_peer:-$e_ifc}"
      EXIT_IFACE="$e_ifc"
      EXIT_COST="$e_cost"
      if [[ -n "$e_rtt" && "$e_rtt" != "-" ]]; then
        EXIT_RTT_MS=$(awk -v r="$e_rtt" 'BEGIN { printf "%.1f", r }')
        EXIT_SUMMARY="via ${EXIT_PEER} rtt=${EXIT_RTT_MS}ms (${e_ifc}, cost=${e_cost})"
      else
        EXIT_SUMMARY="via ${EXIT_PEER} (${e_ifc}, cost=${e_cost})"
      fi
    else
      EXIT_SUMMARY="none (no ::/0 from ${BACKBONE_PREFIX})"
    fi
  fi
}

run_passive_diag() {
  DIAG_CHECKS_TSV=""
  DIAG_PASS=0
  DIAG_WARN=0
  DIAG_FAIL=0

  # 1. Traffic-cap / runtime pause
  if (( CAPPED == 1 )); then
    add_diag "WARN" "traffic-cap" "cap engaged (/run/traffic-cap/capped present); Gravity units intentionally paused"
  elif [[ "$TRAFFIC_CAP_ENABLED" == "1" ]]; then
    add_diag "PASS" "traffic-cap" "uncapped"
  fi
  if (( PAUSED == 1 )); then
    add_diag "WARN" "paused" "runtime-masked via 'gravity pause' (${PAUSED_UNITS}); run 'gravity resume' or reboot"
  fi

  # 2. Systemd units
  if [[ -n "$UNITS_SHOW_ERR" ]]; then
    add_diag "FAIL" "systemd-units" "systemctl show failed: ${UNITS_SHOW_ERR}"
  elif (( UNITS_TOTAL == 0 )); then
    add_diag "FAIL" "systemd-units" "no systemd unit status collected"
  elif [[ -n "$UNITS_FAILED" ]]; then
    add_diag "FAIL" "systemd-units" "${UNITS_OK}/${UNITS_TOTAL} ok; unhealthy: ${UNITS_FAILED}"
  else
    add_diag "PASS" "systemd-units" "${UNITS_OK}/${UNITS_TOTAL} healthy"
  fi

  # 3. Registry
  if [[ "$RELOAD_ENABLED" == "1" || "$IPSEC_ENABLED" == "1" || "$RANET_ENABLED" == "1" ]]; then
    if (( REG_EXISTS == 0 )); then
      add_diag "FAIL" "registry" "missing or empty: $REGISTRY_FILE"
    elif (( REG_VALID == 0 )); then
      add_diag "FAIL" "registry" "invalid JSON in $REGISTRY_FILE"
    elif [[ "$RELOAD_ENABLED" == "1" ]] && (( REG_AGE_S > 3600 )); then
      add_diag "WARN" "registry" "stale ($(fmt_age "$REG_AGE_S") old; ${REG_ORGS} orgs, ${REG_NODES} nodes)"
    else
      add_diag "PASS" "registry" "valid (${REG_ORGS} orgs, ${REG_NODES} nodes, age $(fmt_age "$REG_AGE_S"))"
    fi
  fi

  # 4. Kernel sysctls
  local sysctl_bad=""
  check_sysctl() {
    local key="$1" want="$2" got="missing" path=""
    path="/proc/sys/${key//./\/}"
    if [[ -r "$path" ]]; then
      read -r got <"$path" || got="unreadable"
    fi
    if [[ "$got" != "$want" ]]; then
      sysctl_bad+="${sysctl_bad:+, }${key}=${got}(want ${want})"
    fi
  }
  check_sysctl "net.vrf.strict_mode" "1"
  check_sysctl "net.ipv4.tcp_l3mdev_accept" "0"
  check_sysctl "net.ipv4.udp_l3mdev_accept" "0"
  check_sysctl "net.ipv4.raw_l3mdev_accept" "0"
  check_sysctl "net.ipv4.conf.all.forwarding" "1"
  check_sysctl "net.ipv6.conf.all.forwarding" "1"
  if version_ge "$KERNEL_VERSION" "6.19"; then
    check_sysctl "net.ipv4.icmp_errors_extension_mask" "1"
    check_sysctl "net.ipv6.icmp.errors_extension_mask" "1"
  fi
  if [[ -n "$sysctl_bad" ]]; then
    add_diag "FAIL" "sysctls" "$sysctl_bad"
  else
    add_diag "PASS" "sysctls" "VRF/forwarding/l3mdev sysctls match"
  fi

  if (( FTCP_ACTIVE == 1 )); then
    if (( FTCP_CSUM_ERR > 0 )); then
      add_diag "FAIL" "ftcp-tcx" "${FTCP_EST}/${FTCP_TOTAL} EST, tx_csum_err=${FTCP_CSUM_ERR} (rx=${FTCP_RX_RW}, tx=${FTCP_TX_FULL}+${FTCP_TX_INCR}, mtu_skip=${FTCP_MTU_SKIP})"
    elif (( FTCP_MTU_SKIP > 0 )); then
      add_diag "WARN" "ftcp-tcx" "${FTCP_EST}/${FTCP_TOTAL} EST, rx=${FTCP_RX_RW} tx=${FTCP_TX_FULL}+${FTCP_TX_INCR} err=0 mtu_skip=${FTCP_MTU_SKIP}"
    else
      add_diag "PASS" "ftcp-tcx" "${FTCP_EST}/${FTCP_TOTAL} EST, rx=${FTCP_RX_RW} tx=${FTCP_TX_FULL}+${FTCP_TX_INCR} err=0 mtu_skip=0"
    fi
  fi

  # 5. Core VRF and TUN devices
  local dev_bad=""
  dev_bad=$(jq -r --arg tbl "$TABLE" --arg sful "$STATEFUL_TABLE" --arg sles "$STATELES_TABLE" --arg divi "$DIVI_ENABLED" --arg plat "$ANYCAST_PLAT_ENABLED" '
    def find($n): [.[] | select(.ifname == $n)] | .[0];
    def is_up: ((.flags // []) | index("UP")) != null;
    [
      (find("gravity") as $g |
        if $g == null then "gravity:missing"
        elif ($g | is_up | not) then "gravity:DOWN"
        elif $g.linkinfo.info_kind != "vrf" then "gravity:not-vrf"
        elif (($g.linkinfo.info_data.table | tostring) != $tbl) then "gravity:table=" + ($g.linkinfo.info_data.table | tostring)
        elif (($g.group | tostring) != "1") then "gravity:group=" + ($g.group | tostring)
        else empty end),
      (find("stateful") as $sf |
        if $sf == null then "stateful:missing"
        elif ($sf | is_up | not) then "stateful:DOWN"
        elif (($sf.linkinfo.info_data.table | tostring) != $sful) then "stateful:table=" + ($sf.linkinfo.info_data.table | tostring)
        else empty end),
      (find("stateles") as $sl |
        if $sl == null then "stateles:missing"
        elif ($sl | is_up | not) then "stateles:DOWN"
        elif (($sl.linkinfo.info_data.table | tostring) != $sles) then "stateles:table=" + ($sl.linkinfo.info_data.table | tostring)
        else empty end),
      (if $divi == "1" then
        (find("divi") as $d |
          if $d == null then "divi:missing"
          elif ($d | is_up | not) then "divi:DOWN"
          elif $d.mtu != 1380 then "divi:mtu=" + ($d.mtu | tostring)
          else empty end),
        (find("nat64") as $n |
          if $n == null then "nat64:missing"
          elif ($n | is_up | not) then "nat64:DOWN"
          elif $n.mtu != 1380 then "nat64:mtu=" + ($n.mtu | tostring)
          else empty end)
      else empty end),
      (if $plat == "1" then
        (find("plat") as $p |
          if $p == null then "plat:missing"
          elif ($p | is_up | not) then "plat:DOWN"
          elif $p.mtu != 1380 then "plat:mtu=" + ($p.mtu | tostring)
          else empty end)
      else empty end)
    ] | join(", ")
  ' <<<"$LINKS_JSON" 2>/dev/null || echo "jq-error")
  local divi_str=""
  [[ "$DIVI_ENABLED" == "1" ]] && divi_str=", divi, nat64"
  [[ "$ANYCAST_PLAT_ENABLED" == "1" ]] && divi_str+=", plat"
  if [[ -n "$dev_bad" ]]; then
    add_diag "FAIL" "core-devices" "$dev_bad"
  else
    add_diag "PASS" "core-devices" "gravity(t${TABLE},grp=1), stateful(t${STATEFUL_TABLE}), stateles(t${STATELES_TABLE})${divi_str} up"
  fi

  # 6. Mesh local route in VRF table
  if [[ -n "$ADDRESSES" ]]; then
    local vrf_local_raw missing_addrs="" addr_ip
    vrf_local_raw=$(ip -j -6 route show table "$TABLE" type local 2>/dev/null || echo "[]")
    for a in $ADDRESSES; do
      addr_ip="${a%%/*}"
      if ! jq -e --arg ip "$addr_ip" 'any(.[]; .dst == $ip)' <<<"$vrf_local_raw" >/dev/null 2>&1; then
        missing_addrs+="${missing_addrs:+, }${addr_ip}"
      fi
    done
    if [[ -n "$missing_addrs" ]]; then
      add_diag "FAIL" "vrf-local-route" "missing local route in table ${TABLE} for: ${missing_addrs} (try: networkctl reconfigure gravity)"
    else
      add_diag "PASS" "vrf-local-route" "mesh local route(s) present in table ${TABLE}"
    fi
  fi

  # 7. IP rules
  local r4 r6 rule_bad=""
  r4=$(ip -j -4 rule show 2>/dev/null || echo "[]")
  r6=$(ip -j -6 rule show 2>/dev/null || echo "[]")
  if jq -e 'any(.[]; .priority == 0)' <<<"$r4" >/dev/null 2>&1; then
    rule_bad+="${rule_bad:+, }ip4:pref0-present"
  fi
  if jq -e 'any(.[]; .priority == 0)' <<<"$r6" >/dev/null 2>&1; then
    rule_bad+="${rule_bad:+, }ip6:pref0-present"
  fi
  if ! jq -e 'any(.[]; .priority == 2000 and has("l3mdev") and .action == "unreachable")' <<<"$r6" >/dev/null 2>&1; then
    rule_bad+="${rule_bad:+, }ip6:missing-pref2000-l3mdev"
  fi
  if ! jq -e 'any(.[]; .priority == 3000 and .table == "local")' <<<"$r6" >/dev/null 2>&1; then
    rule_bad+="${rule_bad:+, }ip6:missing-pref3000-local"
  fi
  if [[ "$SRV6_ENABLED" == "1" ]]; then
    if ! jq -e 'any(.[]; .priority == 500 and (.table == "localsid" or .table == 100))' <<<"$r6" >/dev/null 2>&1; then
      rule_bad+="${rule_bad:+, }ip6:missing-pref500-localsid"
    fi
  fi
  local srv6_str=""
  [[ "$SRV6_ENABLED" == "1" ]] && srv6_str=", localsid(500)"
  if [[ -n "$rule_bad" ]]; then
    add_diag "FAIL" "ip-rules" "$rule_bad"
  else
    add_diag "PASS" "ip-rules" "pref 0 removed; l3mdev(2000), local(3000)${srv6_str} ok"
  fi

  # 8. SRv6 localsid table
  if [[ "$SRV6_ENABLED" == "1" && -n "$SRV6_PREFIX" ]]; then
    local lsid_json lsid_bad=""
    lsid_json=$(ip -j -6 route show table localsid 2>/dev/null || echo "[]")
    lsid_bad=$(jq -r --arg pfx "$SRV6_PREFIX" '
      [
        (if any(.[]; .type == "blackhole" and .dst == "default") then empty else "missing blackhole default" end),
        (if any(.[]; .dst == ($pfx + "6::1") and .encap.action == "End.DT6") then empty else "missing " + $pfx + "6::1 End.DT6" end),
        (if any(.[]; .dst == ($pfx + "6::2") and .encap.action == "End") then empty else "missing " + $pfx + "6::2 End" end),
        (if any(.[]; .dst == ($pfx + "6::3") and .encap.action == "End.DT6") then empty else "missing " + $pfx + "6::3 End.DT6" end)
      ] | join(", ")
    ' <<<"$lsid_json" 2>/dev/null || echo "localsid-parse-error")
    if [[ -n "$lsid_bad" ]]; then
      add_diag "FAIL" "srv6-localsid" "$lsid_bad"
    else
      add_diag "PASS" "srv6-localsid" "all 4 localsid routes installed (${SRV6_PREFIX}6::{1,2,3} + blackhole)"
    fi
  fi

  # 9. SADR / divi return-path fibmatch leak check
  local probe_src="" probe_dst="" bb_stem="${BACKBONE_PREFIX%%::/*}:" bb_probe="${BACKBONE_PREFIX%%::/*}::1"
  if [[ "$DIVI_ENABLED" == "1" && -n "$DIVI_PREFIX" ]]; then
    probe_src="${DIVI_PREFIX%%::/*}::1"
  elif [[ -n "$ADDRESSES" ]]; then
    probe_src="${ADDRESSES%% *}"
    probe_src="${probe_src%%/*}"
  fi
  if [[ -n "$BABEL_ROUTES_TSV" ]]; then
    probe_dst=$(awk -F'\t' -v self="${BIRD_PREFIX:-NONE}" -v stem="$bb_stem" '
      $5 == "*" && index($1, stem) == 1 && $1 ~ /::\/60 from / {
        split($1, a, " ")
        if (a[1] != self) {
          sub(/::\/60$/, "::1", a[1])
          print a[1]
          exit
        }
      }
    ' <<<"$BABEL_ROUTES_TSV")
  fi
  [[ -z "$probe_dst" ]] && probe_dst="$bb_probe"

  if [[ -n "$probe_src" ]]; then
    local fm_out fm_dev
    if fm_out=$(ip -j -6 route get fibmatch "$probe_dst" from "$probe_src" 2>&1); then
      fm_dev=$(jq -r '.[0].dev // "unknown"' <<<"$fm_out" 2>/dev/null || echo "unknown")
      if [[ "$fm_dev" == "gravity" ]]; then
        add_diag "PASS" "sadr-fibmatch" "fibmatch ${probe_dst} from ${probe_src} -> dev gravity"
      else
        add_diag "FAIL" "sadr-fibmatch" "LEAK: fibmatch ${probe_dst} from ${probe_src} -> dev ${fm_dev} (expected gravity; try: networkctl reconfigure gravity or reboot)"
      fi
    else
      add_diag "FAIL" "sadr-fibmatch" "fibmatch failed for ${probe_dst} from ${probe_src}: ${fm_out}"
    fi
  fi

  # 10. nftables loop prevention
  if (( IS_ROOT == 0 )); then
    add_diag "WARN" "nft-loop-guard" "skipped (requires root)"
  else
    local nft_out="" nft_res=""
    if nft_out=$(nft -j list table inet gravity-loop-prevention 2>&1); then
      nft_res=$(jq -r '
        [.nftables[]? | select(.rule) | .rule.expr[]? | select(.counter) | .counter] | .[0] |
        if . == null then "missing-counter" else "\(.packets)\t\(.bytes)" end
      ' <<<"$nft_out" 2>/dev/null || echo "parse-error")
      if [[ "$nft_res" == "missing-counter" || "$nft_res" == "parse-error" ]]; then
        add_diag "WARN" "nft-loop-guard" "table present but counter parse failed"
      else
        local drop_pkts drop_bytes
        IFS=$'\t' read -r drop_pkts drop_bytes <<<"$nft_res"
        if (( drop_pkts > 0 )); then
          add_diag "WARN" "nft-loop-guard" "dropped ${drop_pkts} looped outer ESP packet(s) ($(fmt_bytes "$drop_bytes"))"
        else
          add_diag "PASS" "nft-loop-guard" "active (0 looped packets dropped)"
        fi
      fi
    else
      add_diag "WARN" "nft-loop-guard" "unable to read inet gravity-loop-prevention (${nft_out%%$'\n'*})"
    fi
  fi

  # 11. IPsec & Babel consistency (skip deep peer checks when intentionally traffic-capped, paused, or unprivileged)
  if (( CAPPED == 0 && PAUSED == 0 )); then
    if [[ "$IPSEC_ENABLED" == "1" ]]; then
      if (( IS_ROOT == 0 )); then
        add_diag "WARN" "ipsec-sas" "skipped (requires root)"
      elif [[ -n "$SWANCTL_ERR" ]]; then
        add_diag "FAIL" "ipsec-sas" "swanctl failed: $SWANCTL_ERR"
      elif (( SA_EST_TOTAL == 0 )); then
        add_diag "FAIL" "ipsec-sas" "0 established IKE SAs (${SA_CONN_TOTAL} connecting)"
      else
        add_diag "PASS" "ipsec-sas" "${SA_EST_TOTAL} established (v4=${SA_V4_EST}, v6=${SA_V6_EST}), ${SA_CONN_TOTAL} connecting"
      fi
    fi

    if [[ "$BIRD_ENABLED" == "1" ]]; then
      if (( IS_ROOT == 0 )); then
        add_diag "WARN" "babel-routing" "skipped (requires root)"
      elif [[ -n "$BIRDC_ERR" ]]; then
        add_diag "FAIL" "babel-routing" "birdc failed: $BIRDC_ERR"
      else
        local babel_up
        babel_up=$(awk -F'\t' '$2 == "Babel" { print $4; exit }' <<<"$BABEL_PROTOS_TSV")
        if [[ "$babel_up" != "up" ]]; then
          add_diag "FAIL" "babel-routing" "babel protocol state is '${babel_up:-missing}'"
        elif (( BABEL_NBR_TOTAL == 0 )); then
          add_diag "FAIL" "babel-routing" "0 active Babel neighbors"
        else
          add_diag "PASS" "babel-routing" "${BABEL_NBR_TOTAL} neighbors, ${BABEL_BEST_TOTAL} best routes"
        fi

        if [[ "$BIRD_EXIT" == "1" ]]; then
          if [[ "$BGP_VULTR_STATE" == up* ]]; then
            add_diag "PASS" "exit-bgp" "vultr BGP ${BGP_VULTR_STATE}"
          else
            add_diag "FAIL" "exit-bgp" "vultr BGP state: ${BGP_VULTR_STATE:-missing}"
          fi
        elif [[ "$EXIT_KIND" == "none" ]]; then
          add_diag "WARN" "exit-route" "no best ::/0 from ${BACKBONE_PREFIX} exit route"
        else
          add_diag "PASS" "exit-route" "$EXIT_SUMMARY"
        fi
      fi
    fi

    # Cross-check gn* links <-> SA <-> Babel (scoped to local faults + own-org peers to avoid third-party alert fatigue)
    if (( IS_ROOT == 1 )) && [[ -n "$JOINED_PEERS_TSV" ]] && [[ "$IPSEC_ENABLED" == "1" || "$BIRD_ENABLED" == "1" ]]; then
      local link_issues
      link_issues=$(awk -F'\t' -v ipsec="$IPSEC_ENABLED" -v bird="$BIRD_ENABLED" -v own_orgs="$OWN_ORGS" '
        BEGIN {
          n = split(own_orgs, arr, /[[:space:]]+/)
          for (i = 1; i <= n; i++) if (arr[i] != "") own[arr[i]] = 1
        }
        {
          is_own = ($1 in own)
          has_sa = (ipsec != "1" || $6 != "-")
          if ($4 != "UP") down++
          if (ipsec == "1" && $6 == "-") no_sa++

          if (is_own) {
            if (ipsec == "1" && $6 == "ESTABLISHED" && $7 == "INSTALLED" && ($14 + 0) == 0 && ($15 + 0) > 0) own_zrx++
            if (bird == "1" && has_sa) {
              if ($8 == "-") own_nobabel++
              else {
                if (($8 + 0) >= 65535) own_unreach++
                if (($10 + 0) < 12) own_lossy++
              }
            }
          } else {
            ext_bad = 0
            if (ipsec == "1" && $6 == "ESTABLISHED" && $7 == "INSTALLED" && ($14 + 0) == 0 && ($15 + 0) > 0) ext_bad = 1
            if (bird == "1" && has_sa) {
              if ($8 == "-" || ($8 + 0) >= 65535 || ($10 + 0) < 12) ext_bad = 1
            }
            if (ext_bad) ext_deg++
          }
        }
        END {
          printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\n", down+0, no_sa+0, own_zrx+0, own_nobabel+0, own_unreach+0, own_lossy+0, ext_deg+0
        }
      ' <<<"$JOINED_PEERS_TSV")
      local n_down n_nosa n_zrx n_nobabel n_unreach n_lossy n_ext_deg
      IFS=$'\t' read -r n_down n_nosa n_zrx n_nobabel n_unreach n_lossy n_ext_deg <<<"$link_issues"
      local anom="" ext_note=""
      (( n_down > 0 )) && anom+="${anom:+, }${n_down} link(s) DOWN"
      (( n_nosa > 0 )) && anom+="${anom:+, }${n_nosa} gn* missing SA"
      (( n_zrx > 0 )) && anom+="${anom:+, }${n_zrx} own tunnel(s) 0-RX"
      (( n_nobabel > 0 )) && anom+="${anom:+, }${n_nobabel} own link(s) missing Babel nbr"
      (( n_unreach > 0 )) && anom+="${anom:+, }${n_unreach} own Babel cost>=65535"
      (( n_lossy > 0 )) && anom+="${anom:+, }${n_lossy} own lossy (hellos<12)"
      (( n_ext_deg > 0 )) && ext_note="; ${n_ext_deg} ext peer(s) degraded"
      if [[ -n "$anom" ]]; then
        add_diag "WARN" "tunnel-health" "${anom}${ext_note} (inspect with: gravity peers --missing)"
      else
        add_diag "PASS" "tunnel-health" "own-org healthy (${GN_TOTAL} gn* links${ext_note})"
      fi
    fi
  fi
}

collect_ftcp() {
  FTCP_ACTIVE=0
  FTCP_EST=0
  FTCP_TOTAL=0
  FTCP_RX_RW=0
  FTCP_TX_FULL=0
  FTCP_TX_INCR=0
  FTCP_CSUM_ERR=0
  FTCP_MTU_SKIP=0
  FTCP_GSO_SKIP=0
  FTCP_FRAG_SKIP=0
  FTCP_ERR=""

  [[ -d /sys/fs/bpf/ftcp-tcx ]] || return 0
  local bin=""
  if command -v ftcp-tcx >/dev/null 2>&1; then
    bin=$(command -v ftcp-tcx)
  elif [[ -x /run/current-system/sw/bin/ftcp-tcx ]]; then
    bin="/run/current-system/sw/bin/ftcp-tcx"
  else
    return 0
  fi
  if (( IS_ROOT == 0 )); then
    FTCP_ERR="requires root"
    return 0
  fi

  local out=""
  if ! out=$("$bin" status /sys/fs/bpf/ftcp-tcx 2>&1); then
    FTCP_ERR="${out%%$'\n'*}"
    return 0
  fi
  FTCP_ACTIVE=1
  local parsed
  parsed=$(awk '
    /^GLOBAL / {
      for (i = 2; i <= NF; i++) {
        split($i, kv, "=")
        g[kv[1]] = kv[2] + 0
      }
    }
    /^PEER / {
      tot++
      for (i = 2; i <= NF; i++) {
        if ($i == "state=EST") est++
      }
    }
    END {
      printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n",
        est+0, tot+0,
        g["rx_rw"]+0, g["tx_csum_full"]+0, g["tx_csum_incr"]+0,
        g["tx_csum_err"]+0, g["tx_mtu_skip"]+0, g["tx_gso_skip"]+0, g["tx_frag_skip"]+0
    }
  ' <<<"$out")
  IFS=$'\t' read -r FTCP_EST FTCP_TOTAL FTCP_RX_RW FTCP_TX_FULL FTCP_TX_INCR FTCP_CSUM_ERR FTCP_MTU_SKIP FTCP_GSO_SKIP FTCP_FRAG_SKIP <<<"$parsed"
}

collect_peer_data() {
  collect_links
  collect_sas
  collect_babel 0
  correlate_peers 0
}

collect_all() {
  collect_traffic_cap
  collect_registry
  collect_units
  collect_links
  collect_sas
  collect_babel 1
  collect_ftcp
  correlate_peers 1
  run_passive_diag
}

print_diag_rows() {
  local level name detail badge
  while IFS=$'\t' read -r level name detail; do
    [[ -z "$level" ]] && continue
    case "$level" in
      PASS) badge="${C_GREEN}PASS${C_RESET}" ;;
      WARN) badge="${C_YELLOW}WARN${C_RESET}" ;;
      FAIL) badge="${C_RED}FAIL${C_RESET}" ;;
      *) badge="$level" ;;
    esac
    printf '  [%s] %-16s %s\n' "$badge" "$name" "$detail"
  done <<<"$DIAG_CHECKS_TSV"
}

print_peer_table() {
  local filter_mode="$1" # "summary", "all", "missing", "org:<name>"
  local show_conn="${2:-0}"

  printf '%s%-15s %-15s %-12s %-4s %-12s %-6s %-6s %-8s %-15s %-6s%s\n' \
    "$C_BOLD" "ORG" "PEER" "IFACE" "FAM" "SA" "COST" "HELLO" "RTT" "IF RX/TX" "ROUTES" "$C_RESET"

  # Render in a single awk pass to avoid per-row subshell forks for fmt_bytes/RTT formatting.
  awk -F'\t' \
    -v filter_mode="$filter_mode" \
    -v own_orgs="$OWN_ORGS" \
    -v c_reset="$C_RESET" \
    -v c_dim="$C_DIM" \
    -v c_red="$C_RED" \
    -v c_yellow="$C_YELLOW" '
    function fmt_bytes(b) {
      if (b >= 1099511627776) return sprintf("%.1fT", b / 1099511627776)
      if (b >= 1073741824) return sprintf("%.1fG", b / 1073741824)
      if (b >= 1048576) return sprintf("%.1fM", b / 1048576)
      if (b >= 1024) return sprintf("%.1fK", b / 1024)
      return sprintf("%dB", b)
    }
    BEGIN {
      n = split(own_orgs, arr, /[[:space:]]+/)
      for (i = 1; i <= n; i++) if (arr[i] != "") own[arr[i]] = 1
      target_org = ""
      if (index(filter_mode, "org:") == 1) target_org = substr(filter_mode, 5)
      shown = 0; omitted = 0; omitted_bad = 0
    }
    $3 == "" { next }
    {
      org = $1; cn = $2; ifc = $3; up = $4; fam = $5; ike = $6; cst = $7
      cost = $8; hel = $10; rtt = $11; rxp = $14 + 0; txp = $15 + 0
      brc = $16 + 0; lnk_rxb = $19 + 0; lnk_txb = $20 + 0

      is_bad = 0
      if (up != "UP" || ike != "ESTABLISHED" || cost == "-") {
        is_bad = 1
      } else if (rxp == 0 && txp > 0) {
        is_bad = 1
      } else if (cost + 0 >= 65535 || hel + 0 < 12) {
        is_bad = 1
      }

      if (filter_mode == "missing") {
        if (!is_bad) next
      } else if (target_org != "") {
        if (org != target_org) next
      } else if (filter_mode == "summary") {
        if (!(org in own) && up == "UP" && ike != "-") {
          omitted++
          if (is_bad) omitted_bad++
          next
        }
      }

      sa_str = ike
      if (up != "UP") {
        sa_str = "IF_DOWN"
      } else if (ike == "ESTABLISHED" && cst == "INSTALLED") {
        sa_str = (rxp == 0 && txp > 0 ? "0-RX" : "ESTABLISHED")
      }

      rtt_str = (rtt != "-" ? sprintf("%.1fms", rtt + 0) : "-")
      hel_str = (hel != "-" ? hel "/16" : "-")
      traf_str = fmt_bytes(lnk_rxb) "/" fmt_bytes(lnk_txb)

      line_color = ""
      if (is_bad) {
        line_color = c_yellow
        if (up != "UP" || ike == "-") line_color = c_red
      }

      printf "%s%-15.15s %-15.15s %-12s %-4s %-12s %-6s %-6s %-8s %-15s %-6d%s\n", \
        line_color, org, cn, ifc, fam, sa_str, cost, hel_str, rtt_str, traf_str, brc, c_reset
      shown++
    }
    END {
      if (shown == 0) {
        printf "  %s(no matching tunnels)%s\n", c_dim, c_reset
      }
      if (omitted > 0) {
        if (omitted_bad > 0) {
          printf "  %s... and %d external peer link(s) (%d degraded; inspect: gravity peers --missing)%s\n", c_dim, omitted, omitted_bad, c_reset
        } else {
          printf "  %s... and %d external peer link(s) (use: gravity peers or gravity --all)%s\n", c_dim, omitted, c_reset
        }
      }
    }
  ' <<<"$JOINED_PEERS_TSV"

  if (( show_conn == 1 && SA_CONN_TOTAL > 0 )); then
    printf '\n%sConnecting SAs (%d):%s\n' "$C_BOLD" "$SA_CONN_TOTAL" "$C_RESET"
    printf '%s%-15s %-15s %-5s %-12s %-38s%s\n' "$C_BOLD" "ORG" "PEER" "FAM" "STATE" "REMOTE" "$C_RESET"
    awk -F'\t' '$4 == "CONNECTING" { printf "%-15.15s %-15.15s %-5s %-12s %-38s\n", $1, $2, $3, $4, $7 }' <<<"$SAS_TSV"
  fi
}

print_routes_table() {
  if [[ -n "$BIRDC_ERR" ]]; then
    echo "birdc unavailable: $BIRDC_ERR" >&2
    return 1
  fi
  if [[ -z "$BABEL_ROUTES_TSV" ]]; then
    echo "(no babel routes)"
    return 0
  fi

  local tmp_peers="$TMP_DIR/routes_peers.tsv" tmp_routes="$TMP_DIR/routes_list.tsv"
  printf '%s\n' "$JOINED_PEERS_TSV" >"$tmp_peers"
  printf '%s\n' "$BABEL_ROUTES_TSV" >"$tmp_routes"

  printf '%s%-40s %-24s %-11s %-6s %-8s %-8s%s\n' \
    "$C_BOLD" "PREFIX" "NEXT-HOP PEER" "IFACE" "COST" "RTT" "EXPIRY" "$C_RESET"

  awk -F'\t' -v all="$OPT_ALL" -v filt="$OPT_ROUTE_PREFIX" -v bb="::/0 from ${BACKBONE_PREFIX}" '
    FILENAME == ARGV[1] {
      if ($3 != "") {
        peer[$3] = ($1 != "-" ? $1 "/" $2 : $2)
        rtt[$3] = ($11 != "-" ? sprintf("%.1fms", $11) : "-")
      }
      next
    }
    FILENAME == ARGV[2] {
      if ($1 == "") next
      if (!all && $5 != "*") next
      if (filt != "" && index($1, filt) == 0) next
      if (!all && filt == "" && $1 ~ /^::\/0 from / && $1 != bb) next
      p = ($3 in peer ? peer[$3] : "unknown")
      r = ($3 in rtt ? rtt[$3] : "-")
      printf "%-40.40s %-24.24s %-11s %-6s %-8s %-8s %s\n",
        $1, p, $3, $4, r, $7, ($5 == "*" ? "*" : $5)
    }
  ' "$tmp_peers" "$tmp_routes"
}

run_active_probes() {
  echo
  printf '%sActive Probes%s\n' "$C_BOLD" "$C_RESET"

  if (( IS_ROOT == 0 )); then
    echo "  Skipped active probes (requires root)"
    return 0
  fi

  if (( CAPPED == 1 )); then
    echo "  Skipped active probes (traffic-cap active)"
    return 0
  fi
  if (( PAUSED == 1 )); then
    echo "  Skipped active probes (paused via 'gravity pause')"
    return 0
  fi

  local vrf_exec="ip vrf exec gravity"
  local src_ip=""
  if [[ -n "$ADDRESSES" ]]; then
    src_ip="${ADDRESSES%% *}"
    src_ip="${src_ip%%/*}"
  fi

  if [[ "$BIRD_ENABLED" == "1" && -n "$BABEL_ROUTES_TSV" ]]; then
    local targets bb_stem="${BACKBONE_PREFIX%%::/*}:"
    targets=$(awk -F'\t' -v self="${BIRD_PREFIX:-NONE}" -v stem="$bb_stem" '
      $5 == "*" && index($1, stem) == 1 && $1 ~ /::\/60 from ::\/0$/ {
        split($1, a, " ")
        if (a[1] != self) {
          sub(/::\/60$/, "::1", a[1])
          print a[1] "\t" $3 "\t" $4
        }
      }
    ' <<<"$BABEL_ROUTES_TSV" | sort -u)

    if [[ -n "$targets" ]]; then
      printf '  %sFleet /60 mesh reachability:%s\n' "$C_BOLD" "$C_RESET"
      local tip tif tcost p_out rtt_val ping_cmd_src=()
      [[ -n "$src_ip" ]] && ping_cmd_src=(-I "$src_ip")
      while IFS=$'\t' read -r tip tif tcost; do
        [[ -z "$tip" ]] && continue
        if p_out=$($vrf_exec ping -6 -c 2 -W 1 "${ping_cmd_src[@]}" "$tip" 2>&1); then
          rtt_val=$(awk -F'/' '/rtt|round-trip/ { printf "%.1fms", $5 }' <<<"$p_out")
          printf '    [%sOK%s]   %-28s via %-11s (cost=%-4s rtt=%s)\n' \
            "$C_GREEN" "$C_RESET" "$tip" "$tif" "$tcost" "${rtt_val:-ok}"
        else
          printf '    [%sFAIL%s] %-28s via %-11s (cost=%s)\n' \
            "$C_RED" "$C_RESET" "$tip" "$tif" "$tcost"
        fi
      done <<<"$targets"
    fi
  fi

  if [[ -n "$BLACKHOLE_SCRIPT" && -r "$BLACKHOLE_SCRIPT" ]]; then
    echo
    printf '  %sTransit blackhole screen:%s\n' "$C_BOLD" "$C_RESET"
    local -a bh_args=()
    (( OPT_ALL_LINKS == 1 )) && bh_args+=("--all-links")
    sh "$BLACKHOLE_SCRIPT" "${bh_args[@]}" | awk '{print "    " $0}' || true
  fi
}

render_status() {
  local health_badge
  if (( DIAG_FAIL > 0 )); then
    health_badge="${C_RED}FAIL (${DIAG_FAIL} fail, ${DIAG_WARN} warn)${C_RESET}"
  elif (( DIAG_WARN > 0 )); then
    health_badge="${C_YELLOW}WARN (${DIAG_WARN} warn, ${DIAG_PASS} pass)${C_RESET}"
  else
    health_badge="${C_GREEN}HEALTHY (${DIAG_PASS}/${DIAG_PASS} pass)${C_RESET}"
  fi

  local mesh_disp="${ADDRESSES:-none}"
  local reg_disp="disabled"
  if [[ "$RELOAD_ENABLED" == "1" || "$IPSEC_ENABLED" == "1" || "$RANET_ENABLED" == "1" ]]; then
    if (( REG_VALID == 1 )); then
      reg_disp="${REG_NODES} nodes/${REG_ORGS} orgs, ${REG_OWN_ORG_PEERS} peers in ${ORG:-org} ($(fmt_age "$REG_AGE_S") ago)"
    elif (( REG_EXISTS == 1 )); then
      reg_disp="invalid JSON"
    else
      reg_disp="missing"
    fi
  fi

  local cap_tag=""
  (( CAPPED == 1 )) && cap_tag+=" [TRAFFIC-CAP ENGAGED]"
  (( PAUSED == 1 )) && cap_tag+=" [PAUSED]"

  local ipsec_disp="disabled"
  if [[ "$IPSEC_ENABLED" == "1" ]]; then
    ipsec_disp="${SA_EST_TOTAL} est (v4=${SA_V4_EST}, v6=${SA_V6_EST}), ${SA_CONN_TOTAL} connecting"
  fi
  local babel_disp="disabled"
  if [[ "$BIRD_ENABLED" == "1" ]]; then
    babel_disp="${BABEL_NBR_TOTAL} neighbors  |  ${BABEL_BEST_TOTAL} best routes"
  fi

  printf '%sGravity Overlay Status%s  [%s]\n' "$C_BOLD" "$C_RESET" "$health_badge"
  printf '  Host:      %s  (org=%s, cn=%s, mesh=%s)\n' "$HOST" "${ORG:--}" "$CN" "$mesh_disp"
  printf '  Prefixes:  bird=%s  srv6=%s  divi=%s%s\n' \
    "${BIRD_PREFIX:--}" "${SRV6_PREFIX:+${SRV6_PREFIX}6::/64}" "${DIVI_PREFIX:--}" \
    "${ANYCAST_PLAT_PREFIX:+  plat=${ANYCAST_PLAT_PREFIX}}"
  printf '  Services:  %d/%d healthy%s%s\n' \
    "$UNITS_OK" "$UNITS_TOTAL" \
    "$cap_tag" \
    "${UNITS_FAILED:+ (unhealthy: ${UNITS_FAILED})}"
  printf '  Registry:  %s\n' "$reg_disp"
  printf '  Tunnels:   gn*=%d/%d UP  |  IPsec: %s\n' \
    "$GN_UP" "$GN_TOTAL" "$ipsec_disp"
  printf '  Babel:     %s  |  Exit: %s\n' \
    "$babel_disp" "$EXIT_SUMMARY"
  if (( FTCP_ACTIVE == 1 )); then
    printf '  FakeTCP:   %d/%d EST  |  rx=%d tx=%d+%d err=%d mtu_skip=%d gso=%d frag=%d\n' \
      "$FTCP_EST" "$FTCP_TOTAL" "$FTCP_RX_RW" "$FTCP_TX_FULL" "$FTCP_TX_INCR" \
      "$FTCP_CSUM_ERR" "$FTCP_MTU_SKIP" "$FTCP_GSO_SKIP" "$FTCP_FRAG_SKIP"
  elif [[ -n "$FTCP_ERR" ]]; then
    printf '  FakeTCP:   unavailable (%s)\n' "$FTCP_ERR"
  fi

  echo
  if (( OPT_ALL == 1 )); then
    print_peer_table "all" 0
  else
    print_peer_table "summary" 0
  fi

  if (( DIAG_FAIL > 0 || DIAG_WARN > 0 )); then
    echo
    printf '%sAlerts:%s\n' "$C_BOLD" "$C_RESET"
    local lvl nm det badge
    while IFS=$'\t' read -r lvl nm det; do
      [[ "$lvl" == "WARN" || "$lvl" == "FAIL" ]] || continue
      badge="${C_YELLOW}WARN${C_RESET}"
      [[ "$lvl" == "FAIL" ]] && badge="${C_RED}FAIL${C_RESET}"
      printf '  [%s] %-16s %s\n' "$badge" "$nm" "$det"
    done <<<"$DIAG_CHECKS_TSV"
  fi
}

render_json() {
  local checks_json units_json peers_json
  checks_json=$(jq -Rn '
    [inputs | select(length > 0) | split("\t") | {level: .[0], name: .[1], detail: .[2]}]
  ' <<<"$DIAG_CHECKS_TSV")

  units_json=$(jq -Rn '
    [inputs | select(length > 0) | split("\t") | {unit: .[0], health: .[1], active: .[2], sub: .[3], result: .[4]}]
  ' <<<"$UNITS_TSV")

  peers_json=$(jq -Rn '
    [inputs | select(length > 0) | split("\t") | {
      org: .[0], cn: .[1], iface: .[2], up: .[3], family: .[4],
      ike_state: .[5], child_state: .[6],
      babel_cost: (try (.[7] | tonumber) catch null),
      babel_routes: (try (.[8] | tonumber) catch null),
      hellos: (try (.[9] | tonumber) catch null),
      rtt_ms: (try (.[10] | tonumber) catch null),
      rx_bytes: (try (.[11] | tonumber) catch 0), tx_bytes: (try (.[12] | tonumber) catch 0),
      rx_packets: (try (.[13] | tonumber) catch 0), tx_packets: (try (.[14] | tonumber) catch 0),
      link_rx_bytes: (try (.[18] | tonumber) catch 0), link_tx_bytes: (try (.[19] | tonumber) catch 0),
      best_routes: (try (.[15] | tonumber) catch 0), remote_ip: .[16]
    }]
  ' <<<"$JOINED_PEERS_TSV")

  jq -n \
    --arg host "$HOST" \
    --arg org "$ORG" \
    --arg cn "$CN" \
    --arg addresses "$ADDRESSES" \
    --arg bird_prefix "$BIRD_PREFIX" \
    --arg srv6_prefix "$SRV6_PREFIX" \
    --arg divi_prefix "$DIVI_PREFIX" \
    --arg exit_summary "$EXIT_SUMMARY" \
    --arg exit_kind "$EXIT_KIND" \
    --arg exit_peer "$EXIT_PEER" \
    --arg exit_iface "$EXIT_IFACE" \
    --argjson exit_cost "$EXIT_COST" \
    --argjson exit_rtt_ms "$EXIT_RTT_MS" \
    --argjson capped "$( (( CAPPED == 1 )) && echo true || echo false )" \
    --argjson paused "$( (( PAUSED == 1 )) && echo true || echo false )" \
    --argjson reg_exists "$( (( REG_EXISTS == 1 )) && echo true || echo false )" \
    --argjson reg_valid "$( (( REG_VALID == 1 )) && echo true || echo false )" \
    --argjson reg_age_s "$REG_AGE_S" \
    --argjson reg_orgs "$REG_ORGS" \
    --argjson reg_nodes "$REG_NODES" \
    --argjson reg_own_org_peers "$REG_OWN_ORG_PEERS" \
    --argjson units_total "$UNITS_TOTAL" \
    --argjson units_ok "$UNITS_OK" \
    --argjson gn_total "$GN_TOTAL" \
    --argjson gn_up "$GN_UP" \
    --argjson sa_est "$SA_EST_TOTAL" \
    --argjson sa_conn "$SA_CONN_TOTAL" \
    --argjson sa_v4 "$SA_V4_EST" \
    --argjson sa_v6 "$SA_V6_EST" \
    --argjson babel_nbrs "$BABEL_NBR_TOTAL" \
    --argjson babel_best "$BABEL_BEST_TOTAL" \
    --argjson diag_pass "$DIAG_PASS" \
    --argjson diag_warn "$DIAG_WARN" \
    --argjson diag_fail "$DIAG_FAIL" \
    --argjson ftcp_active "$( (( FTCP_ACTIVE == 1 )) && echo true || echo false )" \
    --argjson ftcp_est "$FTCP_EST" \
    --argjson ftcp_total "$FTCP_TOTAL" \
    --argjson ftcp_rx_rw "$FTCP_RX_RW" \
    --argjson ftcp_tx_full "$FTCP_TX_FULL" \
    --argjson ftcp_tx_incr "$FTCP_TX_INCR" \
    --argjson ftcp_csum_err "$FTCP_CSUM_ERR" \
    --argjson ftcp_mtu_skip "$FTCP_MTU_SKIP" \
    --argjson ftcp_gso_skip "$FTCP_GSO_SKIP" \
    --argjson ftcp_frag_skip "$FTCP_FRAG_SKIP" \
    --argjson checks "$checks_json" \
    --argjson units "$units_json" \
    --argjson peers "$peers_json" \
    '{
      host: $host,
      org: $org,
      cn: $cn,
      addresses: ($addresses | split(" ") | map(select(length > 0))),
      bird_prefix: $bird_prefix,
      srv6_prefix: $srv6_prefix,
      divi_prefix: $divi_prefix,
      capped: $capped,
      paused: $paused,
      registry: {exists: $reg_exists, valid: $reg_valid, age_s: $reg_age_s, orgs: $reg_orgs, nodes: $reg_nodes, own_org_peers: $reg_own_org_peers},
      units: {total: $units_total, healthy: $units_ok, items: $units},
      links: {gn_total: $gn_total, gn_up: $gn_up},
      ipsec: {established: $sa_est, connecting: $sa_conn, v4: $sa_v4, v6: $sa_v6},
      babel: {
        neighbors: $babel_nbrs,
        best_routes: $babel_best,
        exit: $exit_summary,
        exit_detail: {kind: $exit_kind, peer: $exit_peer, iface: $exit_iface, cost: $exit_cost, rtt_ms: $exit_rtt_ms}
      },
      diag: {pass: $diag_pass, warn: $diag_warn, fail: $diag_fail, checks: $checks},
      ftcp: {active: $ftcp_active, est: $ftcp_est, total: $ftcp_total, rx_rw: $ftcp_rx_rw, tx_full: $ftcp_tx_full, tx_incr: $ftcp_tx_incr, csum_err: $ftcp_csum_err, mtu_skip: $ftcp_mtu_skip, gso_skip: $ftcp_gso_skip, frag_skip: $ftcp_frag_skip},
      peers: $peers
    }'
}

init_colors

case "$CMD" in
  status)
    collect_all
    if (( OPT_JSON == 1 )); then
      render_json
    else
      render_status
    fi
    ;;
  diag)
    collect_all
    if (( OPT_JSON == 1 )); then
      render_json
    else
      printf '%sGravity Diagnostics — %s (org=%s, cn=%s)%s\n' "$C_BOLD" "$HOST" "${ORG:--}" "$CN" "$C_RESET"
      print_diag_rows
      if (( OPT_ACTIVE == 1 )); then
        run_active_probes
      else
        printf '\n%sTip:%s run with --active for live mesh pings and transit blackhole screening.\n' "$C_DIM" "$C_RESET"
      fi
    fi
    if (( DIAG_FAIL > 0 )); then
      exit 1
    fi
    ;;
  peers)
    collect_peer_data
    local_mode="all"
    if (( OPT_MISSING == 1 )); then
      local_mode="missing"
    elif [[ -n "$OPT_ORG" ]]; then
      local_mode="org:${OPT_ORG}"
    fi
    print_peer_table "$local_mode" "$OPT_CONNECTING"
    ;;
  routes)
    collect_peer_data
    print_routes_table
    ;;
  blackhole)
    if (( IS_ROOT == 0 )); then
      echo "gravity blackhole must run as root" >&2
      exit 2
    fi
    if [[ -z "$BLACKHOLE_SCRIPT" || ! -r "$BLACKHOLE_SCRIPT" ]]; then
      echo "Blackhole script not available (deploy with colmena apply)" >&2
      exit 1
    fi
    bh_args=()
    (( OPT_ALL_LINKS == 1 )) && bh_args+=("--all-links")
    exec sh "$BLACKHOLE_SCRIPT" "${bh_args[@]}"
    ;;
  pause)
    cmd_pause
    ;;
  resume)
    cmd_resume
    ;;
  watch)
    trap 'rm -rf "$TMP_DIR"; exit 0' INT TERM
    while true; do
      collect_all
      [[ -t 1 ]] && printf '\033[H\033[2J'
      printf '%s[%s]%s ' "$C_DIM" "$(date '+%H:%M:%S')" "$C_RESET"
      render_status
      sleep "$OPT_WATCH_INTERVAL"
    done
    ;;
esac
