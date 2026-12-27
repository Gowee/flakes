#!/usr/bin/env bash
# Lightweight Gravity registry & NAT-endpoint sync helper (SSH-only).
#
# Subcommands:
#   auth       Generate /run/gravity/authorized_keys from registry.json Ed25519 keys.
#   serve              SSH ForceCommand serving only: registry | registry-dynamic | endpoints-dynamic.
#   endpoints-dynamic  Parse swanctl --list-sas and emit unaddressed /run/gravity/endpoints-dynamic.json.
#   merge              Fetch peer endpoints-dynamic.json, cross-check, and emit /run/gravity/registry-dynamic.json.
set -euo pipefail

REGISTRY="${GRAVITY_REGISTRY:-/var/lib/gravity/registry.json}"
RUN_DIR="${GRAVITY_RUN_DIR:-/run/gravity}"
AUTH_KEYS="${GRAVITY_AUTH_KEYS:-${RUN_DIR}/authorized_keys}"
ENDPOINTS_FILE="${RUN_DIR}/endpoints-dynamic.json"
DYNAMIC_FILE="${RUN_DIR}/registry-dynamic.json"
REGISTRY_LINK="${RUN_DIR}/registry.json"
SERVE_BIN="${GRAVITY_SYNC_SERVE_BIN:-/run/current-system/sw/bin/gravity-sync}"

OBSERVER_NAME="${GRAVITY_OBSERVER_NAME:-$(uname -n)}"
OBSERVER_FQDN="${GRAVITY_OBSERVER_FQDN:-$OBSERVER_NAME}"
MAX_AGE="${GRAVITY_SYNC_MAX_AGE:-300}"
MIN_OBSERVERS="${GRAVITY_SYNC_MIN_OBSERVERS:-2}"
OBSERVERS="${GRAVITY_SYNC_OBSERVERS:-}"
IPSEC_KEY="${GRAVITY_IPSEC_KEY:-}"
KNOWN_HOSTS="${GRAVITY_KNOWN_HOSTS:-}"
APPLY_TO_IPSEC="${GRAVITY_SYNC_APPLY:-0}"
MAX_FETCH_BYTES="${GRAVITY_SYNC_MAX_BYTES:-524288}"
MAX_JOBS="${GRAVITY_SYNC_MAX_JOBS:-4}"

TMPDIR_WORK=""
AUTH_TMP=""
OUT_TMP=""
cleanup() {
  [ -n "$TMPDIR_WORK" ] && rm -rf "$TMPDIR_WORK"
  [ -n "$AUTH_TMP" ] && rm -f "$AUTH_TMP"
  [ -n "$OUT_TMP" ] && rm -f "$OUT_TMP"
  return 0
}
trap cleanup EXIT

ensure_dirs() {
  mkdir -p "$RUN_DIR"
  chmod 0755 "$RUN_DIR"
  if [ -e "$REGISTRY" ] && [ "$(readlink -f "$REGISTRY_LINK" 2>/dev/null || true)" != "$(readlink -f "$REGISTRY")" ]; then
    ln -sfn "$REGISTRY" "$REGISTRY_LINK"
  fi
}

cmd_auth() {
  [ -s "$REGISTRY" ] || {
    echo "gravity-sync auth: missing or empty $REGISTRY" >&2
    exit 1
  }
  ensure_dirs

  TMPDIR_WORK="$(mktemp -d)"
  AUTH_TMP="$(mktemp "${RUN_DIR}/.authorized_keys.XXXXXX")"

  jq -r '.[] | select(.organization and .public_key) | [.organization, .public_key] | @tsv' "$REGISTRY" >"$TMPDIR_WORK/keys.tsv"

  local -A seen_keys=()
  while IFS=$'\t' read -r org pem <&3; do
    local safe_org der_file pub_file der_len header b64
    safe_org="$(printf '%s' "$org" | tr -cd 'A-Za-z0-9._-')"
    [ -n "$safe_org" ] || safe_org="unknown"

    pub_file="$TMPDIR_WORK/pub.pem"
    der_file="$TMPDIR_WORK/pub.der"
    printf '%s\n' "$pem" | sed 's/\\n/\n/g' >"$pub_file"

    if ! openssl pkey -pubin -in "$pub_file" -outform DER -out "$der_file" </dev/null 2>/dev/null; then
      echo "gravity-sync auth: skipping invalid public_key for org=$safe_org" >&2
      continue
    fi

    der_len="$(wc -c <"$der_file")"
    header="$(od -An -tx1 -N12 "$der_file" | tr -d ' \n')"
    # Ed25519 SubjectPublicKeyInfo DER is exactly 44 bytes: 12-byte header + 32-byte raw key.
    if [ "$der_len" -ne 44 ] || [ "$header" != "302a300506032b6570032100" ]; then
      echo "gravity-sync auth: skipping non-Ed25519 key for org=$safe_org" >&2
      continue
    fi

    b64="$( (printf '\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20'; tail -c 32 "$der_file") | base64 -w0 )"
    if [ -n "${seen_keys[$b64]+x}" ]; then
      continue
    fi
    seen_keys["$b64"]=1
    printf 'restrict,command="%s serve" ssh-ed25519 %s %s\n' "$SERVE_BIN" "$b64" "$safe_org"
  done 3<"$TMPDIR_WORK/keys.tsv" >"$AUTH_TMP"

  if [ ! -s "$AUTH_TMP" ]; then
    echo "gravity-sync auth: no valid Ed25519 keys found in $REGISTRY; keeping existing $AUTH_KEYS" >&2
    exit 1
  fi

  chmod 0644 "$AUTH_TMP"
  mv -f "$AUTH_TMP" "$AUTH_KEYS"
  AUTH_TMP=""
}

cmd_serve() {
  local req="${SSH_ORIGINAL_COMMAND:-}"
  case "$req" in
    registry)
      exec cat "$REGISTRY_LINK"
      ;;
    registry-dynamic)
      exec cat "$DYNAMIC_FILE"
      ;;
    endpoints-dynamic)
      exec cat "$ENDPOINTS_FILE"
      ;;
    *)
      echo "usage: ssh gravity@<host> {registry|registry-dynamic|endpoints-dynamic}" >&2
      exit 1
      ;;
  esac
}

cmd_endpoints_dynamic() {
  [ -s "$REGISTRY" ] || {
    echo "gravity-sync endpoints-dynamic: missing or empty $REGISTRY" >&2
    exit 1
  }
  ensure_dirs

  local sas_file now entry_count prev_ts
  TMPDIR_WORK="$(mktemp -d)"
  OUT_TMP="$(mktemp "${RUN_DIR}/.endpoints-dynamic.XXXXXX")"
  sas_file="$TMPDIR_WORK/sas"
  now="$(date +%s)"

  if ! timeout 15 swanctl --list-sas >"$sas_file" 2>/dev/null; then
    echo "gravity-sync endpoints-dynamic: swanctl --list-sas failed" >&2
    exit 1
  fi

  awk '
    function trim(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      return s
    }
    function parse_dn(dn,    n, i, kv, p, o, cn, sn) {
      o = ""; cn = ""; sn = ""
      n = split(dn, kv, ",")
      for (i = 1; i <= n; i++) {
        p = index(kv[i], "=")
        if (p == 0) continue
        k = trim(substr(kv[i], 1, p - 1))
        v = trim(substr(kv[i], p + 1))
        if (k == "O") o = v
        else if (k == "CN") cn = v
        else if (k == "serialNumber" || k == "SN") sn = v
      }
      if (o != "" && cn != "" && sn != "") {
        return o "\t" cn "\t" sn
      }
      return ""
    }
    /^[^[:space:]][^:]*: #[0-9]+, [A-Z_]+, IKEv2/ {
      state = $3
      sub(/,$/, "", state)
      in_est = (state == "ESTABLISHED")
      next
    }
    in_est && /^  remote / {
      if (match($0, /\x27[^\x27]+\x27/)) {
        dn = substr($0, RSTART + 1, RLENGTH - 2)
        id = parse_dn(dn)
        if (id != "" && match($0, /@ [^[:space:]\[]+\[[0-9]+\]/)) {
          ep = substr($0, RSTART + 2, RLENGTH - 2)
          b = index(ep, "[")
          ip = tolower(substr(ep, 1, b - 1))
          port = substr(ep, b + 1, length(ep) - b - 1)
          af = (index(ip, ":") > 0) ? "ip6" : "ip4"
          if (port + 0 >= 1024 && port + 0 <= 65535) {
            key = id "\t" af "\t" ip "\t" port
            if (!seen[key]++) print key
          }
        }
      }
      in_est = 0
      next
    }
    /^[^[:space:]]/ {
      in_est = 0
    }
  ' "$sas_file" | jq -c -R -s \
    --arg observer "$OBSERVER_NAME" \
    --argjson ts "$now" \
    --slurpfile reg "$REGISTRY" '
      ($reg[0]
        | reduce .[] as $o ({};
            reduce ($o.nodes // [])[] as $n (.;
              reduce ($n.endpoints // [])[] as $e (.;
                if ($e.address == null or $e.address == "") then
                  .[$o.organization + "\u0000" + $n.common_name + "\u0000" + ($e.serial_number | tostring)] = $e.address_family
                else . end
              )
            )
          )
      ) as $noaddr |
      {
        observer: $observer,
        ts: $ts,
        entries: (
          split("\n")
          | map(select(length > 0) | split("\t"))
          | map({
              org: .[0],
              cn: .[1],
              sn: .[2],
              af: .[3],
              ip: .[4],
              port: (.[5] | tonumber)
            })
          | map(select($noaddr[.org + "\u0000" + .cn + "\u0000" + .sn] == .af))
          | sort_by(.org, .cn, .sn, .af, .ip, .port)
        )
      }
    ' >"$OUT_TMP"

  entry_count="$(jq '.entries | length' "$OUT_TMP")"
  if [ "$entry_count" -eq 0 ] && [ -s "$ENDPOINTS_FILE" ]; then
    prev_ts="$(jq -r '.ts // 0' "$ENDPOINTS_FILE" 2>/dev/null || echo 0)"
    if [ $((now - prev_ts)) -le "$MAX_AGE" ]; then
      echo "gravity-sync endpoints-dynamic: empty SA snapshot; preserving fresh $ENDPOINTS_FILE" >&2
      exit 0
    fi
  fi

  chmod 0644 "$OUT_TMP"
  mv -f "$OUT_TMP" "$ENDPOINTS_FILE"
  OUT_TMP=""
}

fetch_peer() {
  local src="$1" out="$2" raw="$2.raw" tag="$3"
  local size limit_plus_one
  limit_plus_one=$((MAX_FETCH_BYTES + 1))

  case "$src" in
    ssh://*)
      local host="${src#ssh://}"
      # Skip self so nodes never spawn sshd sessions against themselves.
      if [ "$host" = "$OBSERVER_FQDN" ] || [ "$host" = "$OBSERVER_NAME" ] || [ "${host%%.*}" = "$OBSERVER_NAME" ]; then
        return 1
      fi
      [ -n "$IPSEC_KEY" ] && [ -r "$IPSEC_KEY" ] || return 1

      local -a ssh_opts=(
        -o BatchMode=yes
        -o ConnectTimeout=5
        -o Compression=yes
        -o ControlMaster=no
        -o IdentitiesOnly=yes
        -o ServerAliveInterval=5
        -o ServerAliveCountMax=1
      )
      if [ -n "$KNOWN_HOSTS" ] && [ -r "$KNOWN_HOSTS" ]; then
        ssh_opts+=(-o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")
      else
        return 1
      fi

      timeout 10 ssh "${ssh_opts[@]}" -i "$IPSEC_KEY" "gravity@${host}" endpoints-dynamic </dev/null 2>/dev/null |
        head -c "$limit_plus_one" >"$raw" || return 1
      ;;
    http://*|https://*)
      curl -fsS --max-time 5 --max-filesize "$MAX_FETCH_BYTES" "$src" 2>/dev/null |
        head -c "$limit_plus_one" >"$raw" || return 1
      ;;
    *)
      return 1
      ;;
  esac

  size="$(wc -c <"$raw")"
  if [ "$size" -eq 0 ] || [ "$size" -gt "$MAX_FETCH_BYTES" ]; then
    rm -f "$raw"
    return 1
  fi

  # Bind observer identity to the configured source rather than peer self-report.
  if jq -e -c --arg src "$tag" '
      select((.ts | type == "number") and (.entries | type == "array"))
      | { observer: $src, ts: .ts, entries: .entries }
    ' "$raw" >"$out" 2>/dev/null; then
    rm -f "$raw"
    return 0
  fi
  rm -f "$raw"
  return 1
}

cmd_merge() {
  [ -s "$REGISTRY" ] || {
    echo "gravity-sync merge: missing or empty $REGISTRY" >&2
    exit 1
  }
  ensure_dirs

  local now obs_dir i=0 prev_hash="" new_hash="" running=0
  TMPDIR_WORK="$(mktemp -d)"
  OUT_TMP="$(mktemp "${RUN_DIR}/.registry-dynamic.XXXXXX")"
  obs_dir="$TMPDIR_WORK/obs"
  mkdir -p "$obs_dir"
  now="$(date +%s)"

  if [ -s "$ENDPOINTS_FILE" ]; then
    jq -c --arg src "$OBSERVER_FQDN" \
      'select((.ts | type == "number") and (.entries | type == "array")) | { observer: $src, ts: .ts, entries: .entries }' \
      "$ENDPOINTS_FILE" >"$obs_dir/local.json" 2>/dev/null || rm -f "$obs_dir/local.json"
  fi

  local -a observers=()
  if [ -n "$OBSERVERS" ]; then
    read -ra observers <<< "$OBSERVERS"
  fi

  local src tag
  for src in "${observers[@]}"; do
    [ -n "$src" ] || continue
    i=$((i + 1))
    tag="${src#ssh://}"
    fetch_peer "$src" "$obs_dir/peer_${i}.json" "$tag" &
    running=$((running + 1))
    if [ "$running" -ge "$MAX_JOBS" ]; then
      wait -n || true
      running=$((running - 1))
    fi
  done
  wait || true

  local -a valid_files=()
  local f
  for f in "$obs_dir"/*.json; do
    [ -s "$f" ] && valid_files+=("$f")
  done

  if [ "${#valid_files[@]}" -eq 0 ]; then
    # Keep previous dynamic registry on total transient outage if still newer than baseline.
    if [ -s "$DYNAMIC_FILE" ] && [ "$DYNAMIC_FILE" -nt "$REGISTRY" ]; then
      echo "gravity-sync merge: no valid observations fetched; preserving $DYNAMIC_FILE" >&2
      exit 0
    fi
    cp "$REGISTRY" "$OUT_TMP"
  else
    jq -s \
      --argjson now "$now" \
      --argjson max_age "$MAX_AGE" \
      --argjson min_obs "$MIN_OBSERVERS" \
      --slurpfile reg "$REGISTRY" '
        def is_ip4: test("^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$");
        def is_ip6: contains(":") and test("^[0-9a-f:]+$");
        (
          [ .[]
            | select(($now - .ts) <= $max_age and (.ts - $now) <= 60)
            | .observer as $obs
            | (.entries // [])[]
            | select(
                (.org | type == "string") and
                (.cn | type == "string") and
                (.sn | type == "string") and
                (.af == "ip4" or .af == "ip6") and
                (.ip | type == "string") and
                (.port | type == "number") and
                (.port >= 1024 and .port <= 65535)
              )
            | .ip |= ascii_downcase
            | select((.af == "ip4" and (.ip | is_ip4)) or (.af == "ip6" and (.ip | is_ip6)))
            | { key: (.org + "\u0000" + .cn + "\u0000" + .sn + "\u0000" + .af), observer: $obs, ip: .ip, port: .port }
          ]
          | group_by(.key)
          | map(
              (map(.observer) | unique | length) as $n_obs |
              (map({ ip, port }) | unique) as $pairs |
              select($n_obs >= $min_obs and ($pairs | length) == 1) |
              { (.[0].key): $pairs[0] }
            )
          | add // {}
        ) as $resolved |
        $reg[0]
        | map(
            .organization as $org |
            .nodes |= ((. // []) | map(
              .common_name as $cn |
              .endpoints |= ((. // []) | map(
                if (.address == null or .address == "") then
                  ($resolved[$org + "\u0000" + $cn + "\u0000" + (.serial_number | tostring) + "\u0000" + .address_family]) as $hit |
                  if $hit != null then
                    . + { address: $hit.ip, port: $hit.port }
                  else . end
                else . end
              ))
            ))
          )
      ' "${valid_files[@]}" >"$OUT_TMP"
  fi

  chmod 0644 "$OUT_TMP"
  if [ -s "$DYNAMIC_FILE" ]; then
    prev_hash="$(sha256sum "$DYNAMIC_FILE" | awk '{print $1}')"
  fi
  new_hash="$(sha256sum "$OUT_TMP" | awk '{print $1}')"
  mv -f "$OUT_TMP" "$DYNAMIC_FILE"
  OUT_TMP=""

  if [ "$APPLY_TO_IPSEC" = "1" ] && [ "$prev_hash" != "$new_hash" ]; then
    /run/current-system/systemd/bin/systemctl reload-or-restart --no-block gravity-ipsec || true
  fi
}

case "${1:-}" in
  auth) cmd_auth ;;
  serve) cmd_serve ;;
  endpoints-dynamic) cmd_endpoints_dynamic ;;
  merge) cmd_merge ;;
  *)
    echo "Usage: $0 {auth|serve|endpoints-dynamic|merge}" >&2
    exit 2
    ;;
esac
