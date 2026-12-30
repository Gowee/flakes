usage() {
  echo "Usage: deploy-aliyun [--async] [--allow-dirty] <host> [host...]" >&2
  echo "Valid hosts: $CACHIX_DEPLOY_HOSTS" >&2
}

async_args=()
allow_dirty=0
hosts=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --async) async_args=(--async) ;;
    --allow-dirty) allow_dirty=1 ;;
    --) shift; hosts+=("$@"); break ;;
    -*) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    *) hosts+=("$1") ;;
  esac
  shift
done

if [ "${#hosts[@]}" -eq 0 ]; then
  echo "Specify at least one host (for shared plat_anycast, deploy a single canary host first)." >&2
  usage
  exit 1
fi

read -r -a valid_hosts <<<"$CACHIX_DEPLOY_HOSTS"
if [ "${#valid_hosts[@]}" -eq 0 ]; then
  echo "No hosts have services.cachix-agent.enable = true." >&2
  exit 1
fi

seen=" "
for h in "${hosts[@]}"; do
  ok=0
  for v in "${valid_hosts[@]}"; do
    [ "$h" = "$v" ] && ok=1 && break
  done
  if [ "$ok" -eq 0 ]; then
    echo "Invalid or non-cachix-agent host: $h" >&2
    usage
    exit 1
  fi
  case "$seen" in
    *" $h "*) echo "Duplicate host argument: $h" >&2; exit 1 ;;
  esac
  seen="$seen$h "
done

config_home="${XDG_CONFIG_HOME:-${HOME:-}/.config}"
activate_token="${CACHIX_ACTIVATE_TOKEN:-}"
if [ -z "$activate_token" ] && [ -r "$config_home/cachix/activate-token" ]; then
  activate_token="$(< "$config_home/cachix/activate-token")"
fi
if [ -z "$activate_token" ]; then
  echo "Set CACHIX_ACTIVATE_TOKEN or save it to $config_home/cachix/activate-token" >&2
  exit 1
fi
if [ -z "${CACHIX_AUTH_TOKEN:-}" ] && [ ! -r "$config_home/cachix/cachix.dhall" ]; then
  echo "No Cachix push auth found (set CACHIX_AUTH_TOKEN or configure $config_home/cachix/cachix.dhall)." >&2
  exit 1
fi
command -v nix >/dev/null || { echo "nix not found in PATH" >&2; exit 1; }

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

if [ "$allow_dirty" -eq 0 ]; then
  git_status="$(git status --porcelain)"
  if [ -n "$git_status" ]; then
    echo "Working tree is dirty; commit first (or pass --allow-dirty)." >&2
    exit 1
  fi
fi

spec="$(mktemp)"
trap 'rm -f "$spec"' EXIT

outs=()
entries="{}"
for h in "${hosts[@]}"; do
  echo "==> Building $h..."
  out="$(nix build --no-link --print-out-paths \
    ".#nixosConfigurations.$h.config.system.build.toplevel")"
  echo "    $h -> $out"
  outs+=("$out")
  entries="$(jq --arg h "$h" --arg p "$out" '. + {($h): $p}' <<<"$entries")"
done

echo "==> Pushing ${#outs[@]} closure(s) to berry..."
cachix push berry "${outs[@]}"

jq -n --argjson a "$entries" '{agents: $a}' > "$spec"
echo "==> Activating via Cachix Deploy..."
CACHIX_ACTIVATE_TOKEN="$activate_token" cachix deploy activate "${async_args[@]}" "$spec"
