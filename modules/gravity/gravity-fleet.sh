# Fleet-wide Gravity status & diagnostics runner over SSH.
# Wrapped by flake.nix packages.<system>.gravity with:
#   GRAVITY_FLEET_HOSTS, GRAVITY_INFRA_DOMAIN, GRAVITY_FLEET_ASSETS

export LC_ALL=C

FLEET_HOSTS="${GRAVITY_FLEET_HOSTS:-}"
OWN_ORGS="${GRAVITY_OWN_ORGS:-gowee gowee-isolated}"
INFRA_DOMAIN="${GRAVITY_INFRA_DOMAIN:-rua.st}"
FLEET_ASSETS="${GRAVITY_FLEET_ASSETS:-}"

OPT_HOSTS=""
OPT_JUMP=""
OPT_FALLBACK=0
OPT_NO_MESH=0
OPT_JSON=0
OPT_NO_COLOR=0
TARGET_HOST=""
CMD=""
PASSTHRU=()

usage() {
  cat <<EOF
Usage:
  gravity [status|diag] [--hosts a,b] [--jump bastion] [--fallback] [--no-mesh] [--json] [--no-color]
  gravity <host> [gravity-subcommand...]

Known hosts: ${FLEET_HOSTS:-none}

Note: --fallback streams local flake-eval metadata + gravity.sh over SSH instead
of invoking the deployed binary on the host (reflects current flake config).

Examples:
  nix run .#gravity                    # Fleet-wide status + mesh matrix across all hosts
  nix run .#gravity -- diag            # Run diagnostics across all hosts
  nix run .#gravity -- --hosts nah0,nah1,tyo2
  nix run .#gravity -- nah1            # Show full status on nah1
  nix run .#gravity -- tyo3 diag       # Run diagnostics on tyo3
  nix run .#gravity -- nah1 blackhole  # Run transit blackhole probe on nah1
  nix run .#gravity -- tyo4 pause      # Temporarily stop & runtime-mask Gravity until resume/reboot
  nix run .#gravity -- tyo4 resume     # Unmask & restart Gravity after pause
EOF
}

is_known_host() {
  local needle="$1" h
  for h in $FLEET_HOSTS; do
    [[ "$h" == "$needle" ]] && return 0
  done
  return 1
}

resolve_target() {
  local h="$1"
  if [[ "$h" == *@* || "$h" == *.* ]]; then
    printf '%s' "$h"
  else
    printf 'root@%s.%s' "$h" "$INFRA_DOMAIN"
  fi
}

while (( $# > 0 )); do
  if [[ "$CMD" == "single" ]]; then
    PASSTHRU+=("$1")
    shift
    continue
  fi
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    status|fleet-status)
      if [[ -z "$CMD" ]]; then
        CMD="fleet-status"
      else
        echo "Unexpected argument: $1" >&2
        exit 2
      fi
      shift
      ;;
    diag|check)
      if [[ -z "$CMD" ]]; then
        CMD="fleet-diag"
      else
        echo "Unexpected argument: $1" >&2
        exit 2
      fi
      shift
      ;;
    --hosts)
      if (( $# < 2 )); then
        echo "Missing argument for --hosts" >&2
        exit 2
      fi
      OPT_HOSTS="$2"
      shift 2
      ;;
    -J|--jump)
      if (( $# < 2 )); then
        echo "Missing argument for $1" >&2
        exit 2
      fi
      OPT_JUMP="$2"
      shift 2
      ;;
    --fallback)
      OPT_FALLBACK=1
      shift
      ;;
    --no-mesh)
      OPT_NO_MESH=1
      shift
      ;;
    --json)
      OPT_JSON=1
      shift
      ;;
    --no-color)
      OPT_NO_COLOR=1
      shift
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "$CMD" ]] && { is_known_host "$1" || [[ "$1" == *@* || "$1" == *.* ]]; }; then
        CMD="single"
        TARGET_HOST="$1"
        (( OPT_JSON == 1 )) && PASSTHRU+=("--json")
        (( OPT_NO_COLOR == 1 )) && PASSTHRU+=("--no-color")
        shift
      else
        echo "Unexpected argument: $1" >&2
        usage >&2
        exit 2
      fi
      ;;
  esac
done

[[ -z "$CMD" ]] && CMD="fleet-status"

C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW=""
if (( OPT_NO_COLOR == 0 && OPT_JSON == 0 )) && [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
fi

ssh_base_opts=(-o ConnectTimeout=6)
[[ -n "$OPT_JUMP" ]] && ssh_base_opts+=(-J "$(resolve_target "$OPT_JUMP")")

has_fallback_assets() {
  local h="$1"
  [[ -n "$FLEET_ASSETS" && -r "$FLEET_ASSETS/gravity.sh" && -r "$FLEET_ASSETS/hosts/${h}.env" ]]
}

run_remote_json() {
  local h="$1" target="$2" subcmd="$3" out_file="$4" err_file="$5"
  local rc=0

  if (( OPT_FALLBACK == 1 )) && has_fallback_assets "$h"; then
    # shellcheck disable=SC2029
    cat "$FLEET_ASSETS/hosts/${h}.env" "$FLEET_ASSETS/gravity.sh" \
      | ssh -o BatchMode=yes "${ssh_base_opts[@]}" "$target" "bash -s -- --json ${subcmd}" \
        >"$out_file" 2>"$err_file" || rc=$?
    return "$rc"
  fi

  # shellcheck disable=SC2029
  ssh -o BatchMode=yes "${ssh_base_opts[@]}" "$target" "gravity --json ${subcmd}" \
    >"$out_file" 2>"$err_file" || rc=$?
  if (( rc != 127 )); then
    return "$rc"
  fi

  if has_fallback_assets "$h"; then
    rc=0
    # shellcheck disable=SC2029
    cat "$FLEET_ASSETS/hosts/${h}.env" "$FLEET_ASSETS/gravity.sh" \
      | ssh -o BatchMode=yes "${ssh_base_opts[@]}" "$target" "bash -s -- --json ${subcmd}" \
        >"$out_file" 2>"$err_file" || rc=$?
    return "$rc"
  fi

  return 127
}

if [[ "$CMD" == "single" ]]; then
  target=$(resolve_target "$TARGET_HOST")
  ssh_opts=("${ssh_base_opts[@]}")
  [[ -t 0 && -t 1 ]] && ssh_opts+=(-t)
  remote_cmd="gravity"
  for arg in "${PASSTHRU[@]}"; do
    remote_cmd+=" $(printf '%q' "$arg")"
  done

  if (( OPT_FALLBACK == 1 )) && has_fallback_assets "$TARGET_HOST"; then
    fallback_args=""
    for arg in "${PASSTHRU[@]}"; do
      fallback_args+=" $(printf '%q' "$arg")"
    done
    # shellcheck disable=SC2029
    cat "$FLEET_ASSETS/hosts/${TARGET_HOST}.env" "$FLEET_ASSETS/gravity.sh" \
      | ssh "${ssh_base_opts[@]}" "$target" "bash -s --${fallback_args}"
    exit $?
  fi

  rc=0
  # shellcheck disable=SC2029
  ssh "${ssh_opts[@]}" "$target" "$remote_cmd" || rc=$?
  if (( rc == 127 )) && has_fallback_assets "$TARGET_HOST"; then
    fallback_args=""
    for arg in "${PASSTHRU[@]}"; do
      fallback_args+=" $(printf '%q' "$arg")"
    done
    # shellcheck disable=SC2029
    cat "$FLEET_ASSETS/hosts/${TARGET_HOST}.env" "$FLEET_ASSETS/gravity.sh" \
      | ssh "${ssh_base_opts[@]}" "$target" "bash -s --${fallback_args}"
    exit $?
  fi
  exit "$rc"
fi

# Build host list (trim whitespace around entries)
HOSTS=()
if [[ -n "$OPT_HOSTS" ]]; then
  IFS=',' read -ra _raw_hosts <<<"$OPT_HOSTS"
  for h in "${_raw_hosts[@]}"; do
    h="${h#"${h%%[![:space:]]*}"}"
    h="${h%"${h##*[![:space:]]}"}"
    [[ -n "$h" ]] && HOSTS+=("$h")
  done
else
  for h in $FLEET_HOSTS; do
    HOSTS+=("$h")
  done
fi

if (( ${#HOSTS[@]} == 0 )); then
  echo "No Gravity hosts configured." >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

subcmd="status"
[[ "$CMD" == "fleet-diag" ]] && subcmd="diag"

# Query all hosts in parallel
pids=()
for h in "${HOSTS[@]}"; do
  (
    target=$(resolve_target "$h")
    out_file="$TMP_DIR/${h}.json"
    err_file="$TMP_DIR/${h}.err"
    rc_file="$TMP_DIR/${h}.rc"
    rc=0
    run_remote_json "$h" "$target" "$subcmd" "$out_file" "$err_file" || rc=$?
    printf '%s\n' "$rc" >"$rc_file"
  ) &
  pids+=("$!")
done

for pid in "${pids[@]}"; do
  wait "$pid" || true
done

if (( OPT_JSON == 1 )); then
  items=()
  for h in "${HOSTS[@]}"; do
    rc=$(cat "$TMP_DIR/${h}.rc" 2>/dev/null || echo 1)
    if [[ -s "$TMP_DIR/${h}.json" ]] && jq -e . "$TMP_DIR/${h}.json" >/dev/null 2>&1; then
      items+=("$(cat "$TMP_DIR/${h}.json")")
    else
      err_msg=$(head -n 1 "$TMP_DIR/${h}.err" 2>/dev/null || echo "unreachable")
      items+=("$(jq -n --arg host "$h" --arg err "$err_msg" --argjson rc "$rc" '{host: $host, error: $err, exit_code: $rc}')")
    fi
  done
  printf '%s\n' "${items[@]}" | jq -s '.'
  exit 0
fi

if [[ "$CMD" == "fleet-diag" ]]; then
  overall_fail=0
  for h in "${HOSTS[@]}"; do
    rc=$(cat "$TMP_DIR/${h}.rc" 2>/dev/null || echo 1)
    out_file="$TMP_DIR/${h}.json"
    printf '%s==> %s%s\n' "$C_BOLD" "$h" "$C_RESET"
    if [[ -s "$out_file" ]] && jq -e '.diag' "$out_file" >/dev/null 2>&1; then
      while IFS=$'\t' read -r lvl nm det; do
        case "$lvl" in
          PASS) badge="${C_GREEN}PASS${C_RESET}" ;;
          WARN) badge="${C_YELLOW}WARN${C_RESET}" ;;
          FAIL) badge="${C_RED}FAIL${C_RESET}" ;;
          *) badge="$lvl" ;;
        esac
        printf '  [%s] %-16s %s\n' "$badge" "$nm" "$det"
      done < <(jq -r '.diag.checks[] | "\(.level)\t\(.name)\t\(.detail)"' "$out_file")
      if (( rc != 0 )); then
        overall_fail=1
      fi
    else
      err_msg=$(head -n 1 "$TMP_DIR/${h}.err" 2>/dev/null || echo "ssh failed")
      (( rc == 127 )) && err_msg="gravity CLI not deployed on host (run colmena apply)"
      printf '  [%sFAIL%s] %-16s %s\n' "$C_RED" "$C_RESET" "ssh" "$err_msg"
      overall_fail=1
    fi
    echo
  done
  if (( overall_fail != 0 )); then
    exit 1
  fi
  exit 0
fi

# Render fleet summary table
printf '%sGravity Fleet Status (%d hosts)%s\n' "$C_BOLD" "${#HOSTS[@]}" "$C_RESET"
printf '%s%-8s %-15s %-6s %-8s %-12s %-6s %-31s %s%s\n' \
  "$C_BOLD" "HOST" "ORG" "UNITS" "GN UP" "IPSEC(E/C)" "BABEL" "EXIT" "DIAG" "$C_RESET"

alerts_buf=""
valid_json_files=()
for h in "${HOSTS[@]}"; do
  rc=$(cat "$TMP_DIR/${h}.rc" 2>/dev/null || echo 1)
  out_file="$TMP_DIR/${h}.json"
  if [[ -s "$out_file" ]] && jq -e '.host' "$out_file" >/dev/null 2>&1; then
    valid_json_files+=("$out_file")
    row=$(jq -r '[
      .host,
      (if .org == "" then "-" else .org end),
      "\(.units.healthy)/\(.units.total)",
      "\(.links.gn_up)/\(.links.gn_total)",
      "\(.ipsec.established)/\(.ipsec.connecting)",
      (.babel.neighbors | tostring),
      (if (.babel.exit_detail? != null) then
        (if .babel.exit_detail.kind == "peer" then
          "\(.babel.exit_detail.peer)" + (if .babel.exit_detail.rtt_ms != null then " (\(.babel.exit_detail.rtt_ms)ms)" else "" end)
        elif .babel.exit_detail.kind == "local" then "local exit"
        elif .babel.exit_detail.kind == "disabled" then "disabled"
        else "none" end)
      else .babel.exit end),
      (if (.paused // false) then "PAUSED" elif .capped then "CAPPED" else "OK" end),
      .diag.pass,
      .diag.warn,
      .diag.fail
    ] | @tsv' "$out_file")
    IFS=$'\t' read -r r_host r_org r_units r_gn r_ipsec r_babel r_exit r_cap r_pass r_warn r_fail <<<"$row"
    diag_col="${C_GREEN}PASS(${r_pass})${C_RESET}"
    if [[ "$r_cap" == "PAUSED" ]]; then
      diag_col="${C_YELLOW}PAUSED${C_RESET}"
    elif [[ "$r_cap" == "CAPPED" ]]; then
      diag_col="${C_YELLOW}CAPPED${C_RESET}"
    elif (( r_fail > 0 )); then
      diag_col="${C_RED}FAIL(${r_fail}F,${r_warn}W)${C_RESET}"
    elif (( r_warn > 0 )); then
      diag_col="${C_YELLOW}WARN(${r_warn}W)${C_RESET}"
    fi
    printf '%-8s %-15.15s %-6s %-8s %-12s %-6s %-31.31s %s\n' \
      "$r_host" "$r_org" "$r_units" "$r_gn" "$r_ipsec" "$r_babel" "$r_exit" "$diag_col"

    host_alerts=$(jq -r --arg h "$h" '.diag.checks[] | select(.level == "WARN" or .level == "FAIL") | "\($h)\t\(.level)\t\(.name)\t\(.detail)"' "$out_file")
    [[ -n "$host_alerts" ]] && alerts_buf+="${host_alerts}"$'\n'
  else
    err_msg=$(head -n 1 "$TMP_DIR/${h}.err" 2>/dev/null || echo "unreachable")
    (( rc == 127 )) && err_msg="not deployed"
    printf '%s%-8s %-15s %-6s %-8s %-12s %-6s %-31.31s%s %s\n' \
      "$C_DIM" "$h" "-" "-" "-" "-" "-" "$err_msg" "$C_RESET" "${C_RED}ERR(${rc})${C_RESET}"
  fi
done

# Fleet mesh matrix across queried nodes and seen own-org peers
if (( OPT_NO_MESH == 0 && ${#valid_json_files[@]} >= 1 )); then
  echo
  printf '%sFleet Mesh Matrix (best link: cost/rtt):%s\n' "$C_BOLD" "$C_RESET"
  matrix_tsv=$(jq -rs --arg hosts "${HOSTS[*]}" --arg own_orgs "$OWN_ORGS" '
    ($hosts | split(" ") | map(select(length > 0))) as $all |
    ($own_orgs | split(" ") | map(select(length > 0))) as $own |
    (map({(.host): .}) | add) as $by_host |
    ($all | map(select($by_host[.] != null))) as $queried |
    (
      [
        .[] | .peers[]? |
        select(.cn != "-" and .cn != "(any)" and (.org as $o | $own | index($o))) |
        .cn
      ] | unique | map(select(. as $c | $queried | index($c) | not)) | sort
    ) as $extra_org |
    ($queried + $extra_org) as $cols |
    [
      .[] | .host as $src |
      .peers[]? |
      select(
        .cn != "-" and .cn != "(any)" and
        (
          (.org as $o | $own | index($o)) or
          (.cn as $c | $queried | index($c))
        ) and
        (.cn as $c | $cols | index($c))
      ) |
      {
        src: $src,
        dst: .cn,
        cost: (if .babel_cost == null then 999999 else .babel_cost end),
        label: (
          if .ike_state != "ESTABLISHED" then "DOWN"
          elif .rx_packets == 0 and .tx_packets > 0 then "0-RX"
          elif .babel_cost == null then "NO-BBL"
          elif .babel_cost >= 65535 then "INF"
          elif .rtt_ms == null then "\(.babel_cost)"
          else "\(.babel_cost)/\(.rtt_ms | round)ms"
          end
        )
      }
    ] | sort_by(.cost) |
    reduce .[] as $e ({}; if .["\($e.src)|\($e.dst)"] == null then .["\($e.src)|\($e.dst)"] = $e.label else . end) as $best |
    (
      ["FROM->TO"] + $cols | @tsv
    ),
    (
      $queried[] as $s |
      [$s] + [
        $cols[] as $d |
        if $s == $d then "-"
        else ($best["\($s)|\($d)"] // "miss")
        end
      ] | @tsv
    )
  ' "${valid_json_files[@]}")

  row_idx=0
  while IFS=$'\t' read -r line; do
    if (( row_idx == 0 )); then
      printf '%s' "$C_BOLD"
    fi
    IFS=$'\t' read -ra cols <<<"$line"
    printf '%-8s' "${cols[0]}"
    for (( i = 1; i < ${#cols[@]}; i++ )); do
      cell="${cols[$i]}"
      printf ' %-11s' "$cell"
    done
    if (( row_idx == 0 )); then
      printf '%s' "$C_RESET"
    fi
    printf '\n'
    row_idx=$((row_idx + 1))
  done <<<"$matrix_tsv"
fi

if [[ -n "$alerts_buf" ]]; then
  echo
  printf '%sAlerts:%s\n' "$C_BOLD" "$C_RESET"
  while IFS=$'\t' read -r ah alvl aname adet; do
    [[ -z "$ah" ]] && continue
    badge="${C_YELLOW}WARN${C_RESET}"
    [[ "$alvl" == "FAIL" ]] && badge="${C_RED}FAIL${C_RESET}"
    printf '  %-6s [%s] %-16s %s\n' "$ah" "$badge" "$aname" "$adet"
  done <<<"$alerts_buf"
fi
