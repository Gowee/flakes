#!/usr/bin/env bash
# Terminate active initiator CONNECTING IKE_SAs whose cached remote IP no longer
# matches any literal IP currently loaded in `swanctl --list-conns`.
#
# `ranet` resolves peer hostnames via DNS and loads literal IPs into charon
# via VICI `load-conn`, while `keyingtries=0` causes charon to keep retrying an
# already-created CONNECTING IKE_SA against its originally bound IP forever.
# Running this after `ranet up` (and re-running `ranet up` when anything is
# pruned) clears drifted CONNECTING SAs on the same cycle without disturbing
# ESTABLISHED tunnels, passive handshakes, or retries to offline peers whose
# IP has not changed.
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

# Emit "<ike_id> <conn_name> <cached_ip>" for each stale initiator CONNECTING SA.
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
        sub(/\[[0-9]+\]$/, "", addr)
        addr = tolower(addr)
        if (is_ip(addr)) {
          has_ip[conn] = 1
          valid[conn, addr] = 1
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
    if (match($0, /@ [^[:space:]\[]+/)) {
      ip = substr($0, RSTART + 2, RLENGTH - 2)
      ip = tolower(ip)
      if (is_ip(ip) && has_ip[sa_conn] && !((sa_conn, ip) in valid)) {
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
