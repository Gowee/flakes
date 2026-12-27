#!/usr/bin/env bash
# Terminate active initiator CONNECTING IKE_SAs whose cached remote IP/port no
# longer matches any literal endpoint currently loaded in `swanctl --list-conns`.
#
# `ranet` resolves peer hostnames via DNS and loads literal IPs into charon
# via VICI `load-conn`, while `keyingtries=0` causes charon to keep retrying an
# already-created CONNECTING IKE_SA against its originally bound IP/port forever.
# Running this after `ranet up` (and re-running `ranet up` when anything is
# pruned) clears drifted CONNECTING SAs on the same cycle without disturbing
# ESTABLISHED tunnels, passive handshakes, or retries to offline peers whose
# endpoint has not changed.
set -euo pipefail

DRY_RUN=0
if [ "$#" -eq 1 ] && [ "$1" = "--dry-run" ]; then
  DRY_RUN=1
elif [ "$#" -gt 0 ]; then
  echo "Usage: $0 [--dry-run]" >&2
  exit 2
fi

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

CONNS_FILE="$TMPDIR_WORK/conns"
SAS_FILE="$TMPDIR_WORK/sas"

if ! timeout 15 swanctl --list-conns >"$CONNS_FILE" 2>/dev/null; then
  echo "warning: swanctl --list-conns failed; skipping stale SA prune" >&2
  exit 0
fi
if ! timeout 15 swanctl --list-sas >"$SAS_FILE" 2>/dev/null; then
  echo "warning: swanctl --list-sas failed; skipping stale SA prune" >&2
  exit 0
fi

[ -s "$CONNS_FILE" ] && [ -s "$SAS_FILE" ] || exit 0

# Emit "<ike_id> <conn_name> <cached_endpoint>" for each stale initiator CONNECTING SA.
awk '
  function is_ip(s) {
    return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ ||
            (s ~ /^[0-9a-f:]+$/ && s ~ /:/) ||
            s ~ /^[0-9a-f:]+:[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)
  }

  FNR == NR {
    if ($0 ~ /^[^[:space:]][^:]*: IKEv2,/) {
      conn = $1
      sub(/:$/, "", conn)
      next
    }
    if (conn != "" && $0 ~ /^  remote: /) {
      val = $0
      sub(/^  remote: */, "", val)
      n = split(val, parts, /,/)
      for (i = 1; i <= n; i++) {
        addr = parts[i]
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", addr)
        port = ""
        if (match(addr, /\[[0-9]+\]$/)) {
          port = substr(addr, RSTART + 1, RLENGTH - 2)
          addr = substr(addr, 1, RSTART - 1)
        }
        addr = tolower(addr)
        if (is_ip(addr)) {
          has_ip[conn] = 1
          valid_ip[conn, addr] = 1
          if (port != "") {
            has_ep[conn, addr] = 1
            valid_ep[conn, addr, port] = 1
          }
        }
      }
      next
    }
    if ($0 ~ /^[^[:space:]]/) {
      conn = ""
    }
    next
  }

  /^[^[:space:]][^:]*: #[0-9]+, CONNECTING, IKEv2, .*_i\*/ {
    sa_conn = $1
    sub(/:$/, "", sa_conn)
    sa_id = $2
    gsub(/[#,:]/, "", sa_id)
    in_sa = (sa_conn != "" && sa_id ~ /^[0-9]+$/)
    next
  }

  in_sa && /^  remote / {
    if (match($0, /@ [^[:space:]\[]+\[[0-9]+\]/)) {
      ep = substr($0, RSTART + 2, RLENGTH - 2)
      b = index(ep, "[")
      ip = tolower(substr(ep, 1, b - 1))
      port = substr(ep, b + 1, length(ep) - b - 1)
      if (is_ip(ip) && has_ip[sa_conn]) {
        if (((sa_conn, ip) in has_ep && !((sa_conn, ip, port) in valid_ep)) ||
            (!((sa_conn, ip) in has_ep) && !((sa_conn, ip) in valid_ip))) {
          print sa_id, sa_conn, ip "[" port "]"
        }
      }
    } else if (match($0, /@ [^[:space:]\[]+/)) {
      ip = tolower(substr($0, RSTART + 2, RLENGTH - 2))
      if (is_ip(ip) && has_ip[sa_conn] && !((sa_conn, ip) in valid_ip)) {
        print sa_id, sa_conn, ip
      }
    }
    in_sa = 0
    next
  }

  /^[^[:space:]]/ {
    in_sa = 0
  }
' "$CONNS_FILE" "$SAS_FILE" | while read -r ike_id conn_name cached_ip; do
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "would terminate stale CONNECTING SA ${conn_name}#${ike_id} (cached=${cached_ip})"
  else
    echo "terminating stale CONNECTING SA ${conn_name}#${ike_id} (cached=${cached_ip})"
    timeout 3 swanctl --terminate --force --ike-id "$ike_id" >/dev/null 2>&1 || true
  fi
done
