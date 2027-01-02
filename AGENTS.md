# Agent Guide — Flakes Workspace

Multi-host NixOS configuration using **Nix Flakes**, **Colmena**, **sops-nix**, **disko**, and **impermanence** (`tyo2`, `tyo3`, `tyo4`, `tyo5`, `tyo6`, `pi0`). Deployed to VPS hosts under the `rua.st` domain plus local `pi0.lan`.

## Hosts

| Host | Status | Special |
|---|---|---|
| `nah0` | Active | Taipei TZ, gateway, Beszel hub, `telegram-user-tracker` |
| `nah1` | Active | Shanghai TZ, gravity exit |
| `tyo2` | Active | Tokyo, **impermanence (`tmpfs /`) + keywa-pin + dedicated IPSec key** |
| `nium0` | Active | `keywa-sops` (`aliyun` CLI host) |
| `tyo3` | Active | Aliyun CDT Tokyo (`modules/aliyun-cdt.nix`, impermanence `tmpfs /`) |
| `tyo4` | Active | Aliyun CDT Tokyo (`modules/aliyun-cdt.nix`, impermanence `tmpfs /`) |
| `tyo5` | Active | Aliyun CDT Tokyo (`modules/aliyun-cdt.nix`, impermanence `tmpfs /`) |
| `tyo6` | Active | Aliyun CDT Tokyo (`modules/aliyun-cdt.nix`, impermanence `tmpfs /`) |
| `pi0` | Active | Local Raspberry Pi 3B (`aarch64-linux`, `pi0.lan`, impermanence `tmpfs /`, `beszel` only, no `gravity`) |

Hostname → targetHost: `${name}.${infraDomain}` where `infraDomain = "rua.st"` (single source of truth in `flake.nix`).

## Repository layout

```
flake.nix               # inputs, outputs, colmena, build-image packages
flake.lock              # input registry — keep it committed
.sops.yaml              # age key anchors + per-path creation_rules
hosts/${name}/          # per-host NixOS configs
  default.nix           # entry point: imports config (+ hardware if needed) + modules
  configuration.nix     # host-specific NixOS settings
  hardware-configuration.nix  # optional (generated if host-specific; omitted for aliyun-cdt hosts)
  secrets.yaml          # host-scoped sops-encrypted secrets
modules/
  default.nix           # nixosModules registry — every shared module is exported here
  common.nix            # base config imported by every active host (packages, vnstat, etc.)
  aliyun-cdt.nix        # shared baseline for Aliyun CDT ECS hosts (tyo3, tyo4, tyo5, tyo6)
  cachix-agent/         # Cachix Deploy agent + deploy-aliyun.sh helper (tyo3-tyo6, workspace `aliyun`)
  gravity/              # gravity overlay network + SRv6 + IPsec (most complex module)
  shadowsocks/, hysteria2/, telegraf/, beszel/, traffic-cap/, cachix.nix, nix-maintenance.nix, config-revision.nix
  keywa-pin/            # LUKS key fetch from keywa + initrd SSH recovery (tyo2 only)
```

## `flake.nix` shape

- **Inputs.** Pin every upstream: `nixpkgs`, `flake-utils`, `disko`, `sops-nix`, `colmena`, `impermanence`, `telegram-user-tracker` (on `primary` branch). Update with `nix flake update`.
- **`infraDomain = "rua.st"`.** Threaded through Colmena `meta`, `specialArgs`, and cross-service URLs. Don't re-stringify `"rua.st"` elsewhere.
- **`colmenaHive = inputs.colmena.lib.makeHive { ... }`.** Single source of truth for hosts — defined once. `meta.specialArgs = { inherit self inputs; inherit infraDomain; }` flows to every host's NixOS eval. Host entries use function form `{ ... }: { ... }` per Colmena 0.5 convention.
- **`nixosConfigurations = self.colmenaHive.nodes`.** Derived from the hive; no duplicate `nixosSystem` calls. Build-image script still references `.#nixosConfigurations.<host>.config.system.build.diskoImagesScript`.
- **`packages.build-${name}-image` / `packages.build-luks-${name}-image`.** Custom wrapper factory (`build-image` in `flake.nix`) emitting `build-${name}-image` for every `hostNames` entry and `build-luks-${name}-image` for `luksHosts`. Calls `diskoImagesScript` with `--post-format-files` to bake `$HOME/.config/sops/age/${name}-key.txt` (overridable via `SOPS_KEY`) to `config.sops.age.keyFile` for unattended first-boot decryption, and for `keywa-pin` hosts also fetches the LUKS key from keywa (15-min timeout, Telegram-approved) via `--pre-format-files`. Note: `disko` itself does **not** inject `sops.key` or LUKS keys when invoked directly.

Colmena `keys."sops.key".keyCommand` prefers per-host age keys (`$HOME/.config/sops/age/${name}-key.txt`), falls back to the shared `keys.txt`. `destDir` is derived from `config.sops.age.keyFile` (the host's `configuration.nix` is the single source of truth for the upload path).

## Secrets — sops with per-host keys

`.sops.yaml` declares `*primary` plus per-host age anchors (`*tyo2`, `*nah0`, `*nium0`, `*tyo3`, `*tyo4`, `*tyo5`, `*tyo6`, `*nah1`, `*pi0`) and `creation_rules`:

| Path | Decryptable by |
|---|---|
| `hosts/<host>/.*` | `primary` + `<host>` |
| `modules/cachix-agent/.*` | `primary` + `tyo3`–`tyo6` |
| `modules/.*` | `primary` + all host keys |

Operational keys live at `~/.config/sops/age/${host}-key.txt`. Colmena's keyCommand falls back to `~/.config/sops/age/keys.txt` if a per-host key is missing.

To rotate keys or add a host:
1. Add the new host's `*anchor` to `.sops.yaml`.
2. Add a `creation_rules` block scoped to the host's path with `[primary, newHost]`.
3. Run `sops updatekeys -y` on every `secrets.yaml` under the affected scope.
4. Generate the per-host key: `age-keygen -o ~/.config/sops/age/${host}-key.txt`.
5. Confirm decryption works before relying on the rotated secrets.

To edit any `secrets.yaml`: `sops hosts/${name}/secrets.yaml`.

## Module registry (`modules/default.nix`)

Add new modules here so they're importable as `self.nixosModules.<name>` from a host's `default.nix`. Hosts selectively import only what they need — adding to the registry alone does not enable a module for any host.

## tyo2-specific quirks

tyo2 is the only host running **keywa-pin** (and `tmpfs /` impermanence with btrfs `@nix`/`@persist` inside LUKS, matching `tyo3`–`tyo6`'s `tmpfs /` layout via `modules/aliyun-cdt.nix`).

- **Initrd networking (keywa-pin).** `initrdAddress`/`initrdGateway`/`initrdInterface` configure `eth0` in initrd to fetch the LUKS key. After `pivot_root`, the kernel keeps this state (`KeepConfiguration = "yes"` in both stage-1 and stage-2 `.network` units). This is load-bearing for LUKS unlock — do not strip it. Because an already-UP interface keeps its initial root qdisc (`pfifo_fast`) when stage-2 `systemd-sysctl` later sets `net.core.default_qdisc = fq`, `modules/keywa-pin/default.nix` also mirrors `net.core.default_qdisc` (and `sch_fq`) into stage-1 initrd and `hosts/tyo2/hardware-configuration.nix` sets `fairQueueingConfig.Parent = "root"` in stage 2.
- **Impermanence.** Root is `tmpfs` (`512M`, `nodev,nosuid`), backed by LUKS btrfs subvolumes `/@nix` and `/@persist`. Only `/persist` survives. Bind-mounted from `/persist`: `/var/lib/gravity`, `/var/lib/vnstat`, `/var/lib/nixos`, `/var/log/journal`. Plus files `/etc/machine-id`, `/var/lib/sops.key`, `/etc/ssh/ssh_host_{rsa,ed25519}_key`. `/persist` itself is `neededForBoot = true` (set manually in `hardware-configuration.nix`; disko doesn't expose it on btrfs subvolumes).

## Boot-time ordering: gating services on netdevs

For any systemd service that runs `ip` commands against a specific interface, use the synthetic device unit plus `BindsTo`:

```nix
systemd.services.<name> = {
  after = [
    "network-online.target"
    "sys-subsystem-net-devices-<iface>.device"
  ];
  wants = [ "network-online.target" ];
  bindsTo = [ "sys-subsystem-net-devices-<iface>.device" ];
  wantedBy = [ "multi-user.target" ];
};
```

The `.device` unit activates when udev tags the netdev in `/sys/class/net/`. For systemd-networkd-created netdevs (VRFs, bridges, VLANs) this happens after the netdev is real. `BindsTo` is stronger than `After` — it also tears the service down if the device disappears.

Don't use:
- `After=systemd-networkd.service` — networkd's READYNOTIFY fires before netdevs are created.
- `After=network-online.target` alone — does not reliably wait for VRF creation.
- `linkConfig.RequiredForOnline = false` on a VRF `.network` file — opts out of wait-online.

Existing places this matters: `gravity-srv6.service` and `gravity-ipsec.service` in `modules/gravity/default.nix` already use the `.device BindsTo` pattern. Don't regress them.

## Common workflows

### Deploy

```bash
# Non-Aliyun hosts (or one-time bootstrap for a new Aliyun host)
nix run nixpkgs#colmena -- apply --on <hostname>
nix run nixpkgs#colmena -- apply

# Aliyun CDT hosts (Cachix Deploy workspace `aliyun`, binary cache `berry.cachix.org`)
# Auto-loads ~/.config/cachix/activate-token (or $CACHIX_ACTIVATE_TOKEN) and ~/.config/cachix/cachix.dhall.
# For shared plat_anycast changes, deploy a single canary invocation first.
nix run --builders "" .#deploy-aliyun -- tyo6
nix run --builders "" .#deploy-aliyun -- --async tyo3 tyo4 tyo5
```

- `deploy-aliyun` builds all selected toplevels, pushes to `berry` in one batch, and calls `cachix deploy activate` (passing `CACHIX_ACTIVATE_TOKEN` only to that call). Offline `StopCharging` nodes pull and activate automatically on next boot/reconnect.
- Flags: `--async` (don't wait on offline agents), `--allow-dirty` (skip clean git tree check).
- Pass `--builders ""` to keep native `x86_64-linux` builds local instead of sending them to `eu.nixbuild.net`.
- Avoid racing `colmena apply` and `deploy-aliyun` on `tyo3`–`tyo6`; use `deploy-aliyun` for routine updates once a host is bootstrapped with `cachix-agent` (`tyo4`–`tyo6` done; `tyo3` pending first boot).
- After a switch, systemd re-evaluates unit dependencies — services that gained new `bindsTo`/`after` will only run cleanly after a reboot unless the underlying state is already present. Note that hosts using `keywa-pin` (`tyo2`) or `keywa-sops` (`nium0`) block at boot awaiting Telegram approval, so reboots on those hosts are not unattended.

### Recover `gravity-srv6` after a failed start

A stale partial route (e.g. only the first `ExecStart` succeeded on a prior boot) blocks re-activation:

```bash
ssh root@<host> 'ip -6 route delete blackhole default table localsid; systemctl start gravity-srv6.service'
```

### Add a host

1. Create `hosts/${name}/` with `default.nix`, `configuration.nix`, `secrets.yaml` (and `hardware-configuration.nix` if not inheriting a disk-bearing module like `aliyun-cdt`).
2. Add `${name}` to the `hostNames` list in `flake.nix` (and `luksHosts` if using keywa LUKS).
3. Add `&${name}` anchor + `creation_rules` block in `.sops.yaml` (and add `*${name}` to `modules/cachix-agent/.*` if importing `aliyun-cdt` / `cachix-agent`).
4. Generate the per-host age key: `age-keygen -o ~/.config/sops/age/${name}-key.txt`.
5. Run `sops updatekeys -y` on all secrets the host needs, commit, and deploy.

### Bootstrap a host with `disko` raw image + `dd`

Choose the image-build command intentionally based on how `main.raw` will be transferred and whether the host uses `keywa-pin` LUKS:

| Method | Command | Injects credentials? | Safe for untrusted channel? | First-boot behavior |
|---|---|---|---|---|
| **Custom flake wrapper** | `nix run .#build-<host>-image` (or `build-luks-<host>-image`) | **Yes** — bakes `~/.config/sops/age/<host>-key.txt` in plaintext to `config.sops.age.keyFile` via `--post-format-files` (and `--pre-format-files` LUKS key for `keywa-pin`) | **No** — image contains plaintext `sops.key` alongside `/nix/store/*-secrets.yaml` (decryptable offline, including shared `modules/*` secrets) | Unattended `sops-install-secrets` works immediately on boot |
| **Direct `disko`** | `nix build .#nixosConfigurations.<host>.config.system.build.diskoImagesScript && ./result` (or `SOPS_KEY=/nonexistent` with wrapper; `diskoImages` also works via `nix build`) | **No** — NixOS closure + encrypted `secrets.yaml` only (`disko` never reads `~/.config/sops/age`) | **Yes** (only `root` `$6$` crypt hash + public keys in closure) | Host boots + accepts SSH via `authorized_keys`; `sops`-backed services stay down until `sops.key` is uploaded via SSH or `colmena apply` |

> [!WARNING]
> Only use `build-<host>-image` when transferring `main.raw` over a trusted, encrypted channel (e.g., SSH stream-flash below, WireGuard, or client-side encrypted upload). If shipping `main.raw` over an untrusted/public link (e.g., temporary OSS/HTTP download), build with direct `diskoImagesScript` (or `SOPS_KEY=/nonexistent`) and deploy `sops.key` separately after boot.

Build `main.raw` in `$PWD` from a disk-backed directory (avoid `tmpfs` `/tmp` if tight on RAM), then stream-flash over SSH:

```bash
zstd -T0 -c main.raw | ssh <user>@<host> 'sudo sh -e -c "
  systemctl stop snapd.service snapd.socket unattended-upgrades.service oracle-cloud-agent.service 2>/dev/null || true
  echo 1 > /proc/sys/kernel/sysrq
  echo u > /proc/sysrq-trigger
  zstd -dc | dd of=/dev/<disk> bs=4M iflag=fullblock oflag=direct status=progress
  echo s > /proc/sysrq-trigger
  echo b > /proc/sysrq-trigger
"'
```

Why `oflag=direct` + `iflag=fullblock` matters on live low-RAM / zero-swap VPSes (~1 GiB RAM):
- Buffered `dd` floods the RAM page cache with dirty image blocks and evicts clean file-backed executable pages (`sshd`, `zstd`, `dd`, `libc`). Once `/dev/<disk>` is overwritten, the next page fault reads new image data instead of old ELF code and crashes the session mid-flash.
- `oflag=direct` (`O_DIRECT`) bypasses the RAM page cache entirely; `iflag=fullblock` keeps `4M` pipe reads aligned for `O_DIRECT`. `SysRq u` remounts filesystems read-only before writing, and `set -e` ensures `SysRq s` + `SysRq b` only reboots if `dd` exits 0.

### Provision a raw image via Aliyun CLI + OSS

For Aliyun ECS hosts (e.g. `tyo3`; `aliyun` CLI and credentials live on `nium0` under `/persist/aliyun/config`), you can import `main.raw` via OSS and replace the system disk without deleting the instance:

1. Upload `main.raw` to the region's OSS bucket (specify `--endpoint` for that region):
   ```bash
   aliyun oss cp main.raw oss://<bucket>/<object>.raw --endpoint oss-ap-northeast-1.aliyuncs.com
   ```
2. Import as a custom image (`--Platform "Others Linux"`, `--BootMode BIOS`, `--DiskDeviceMapping.1.Format RAW`):
   ```bash
   aliyun ecs ImportImage --RegionId ap-northeast-1 \
     --ImageName "<name>" --Architecture x86_64 --OSType linux \
     --Platform "Others Linux" --BootMode BIOS \
     --DiskDeviceMapping.1.Format RAW \
     --DiskDeviceMapping.1.OSSBucket <bucket> \
     --DiskDeviceMapping.1.OSSObject <object>.raw \
     --DiskDeviceMapping.1.DiskImageSize 2
   ```
3. Poll `aliyun ecs DescribeTaskAttribute --RegionId ap-northeast-1 --TaskId <TaskId>` (or `DescribeImages --ImageId <ImageId>`) until `Available`.
4. Stop the instance, replace its system disk, and start it:
   ```bash
   aliyun ecs StopInstance --RegionId ap-northeast-1 --InstanceId <InstanceId> --ForceStop true
   # Wait until Status == "Stopped"
   aliyun ecs ReplaceSystemDisk --RegionId ap-northeast-1 --InstanceId <InstanceId> --ImageId <ImageId>
   aliyun ecs StartInstance --RegionId ap-northeast-1 --InstanceId <InstanceId>
   ```
5. Clean up the OSS object (`aliyun oss rm ...`) once verified.

### Disable a host

Comment out the host name in the `hostNames` list in `flake.nix`. Do not delete `hosts/${name}/` — keeping the directory preserves context and makes restoration a one-line edit.

## Babel link quality (`etx`) on WAN tunnels

`modules/gravity/default.nix` configures Babel interfaces with `link quality etx;`, `rxcost` (default `32`, `16` on `tyo3`), and `rtt cost 1024;`. Known limitations of standard Babel loss handling on WAN / TCP-over-tunnel overlays:

- **ETX is too mild for TCP.** RFC 8966 Appendix 2 ETX scales cost as `rxcost / (alpha * beta)`. At 10% loss (`0.9 * 0.9 = 0.81`), `rxcost 32` only rises to `~40` (`+8`), which is negligible next to `rtt cost 1024` even though TCP throughput degrades severely at 5–10% loss.
- **`k-out-of-j` (`limit <1..16>`) is too brittle.** With `link quality none;`, BIRD's `j` window is fixed at `16` and `limit` (default `12`) is a hard binary cutoff to `BABEL_INFINITY` (`65535`). Raising `limit` to `14`–`15` to reject ~10% loss will completely blackhole a link on 2–3 stray drops within `16 * hello_interval` even when no backup relay exists.
- **No standard steep soft penalty.** Neither upstream BIRD, `babeld`, nor FRR provides a steep/nonlinear `loss_cost` term (analogous to RFC 9616 `rtt_cost`); achieving one requires patching BIRD's `babel_update_cost()`.
- **Config-only levers:** Lowering `rxcost` reduces fixed per-hop cost so multi-hop relays can beat high-RTT direct links (at the cost of smaller absolute ETX deltas); lowering `rtt cost` relative to `rxcost` increases ETX's weight relative to RTT, but penalizes every extra hop even when lossless.

## Engineering standards

- **Commits.** Conventional Commits (`feat:`, `fix:`, `refactor:`, `chore:`, `docs:`). Subject ≤50 chars. Multi-paragraph body only when the why isn't obvious.
- **AI attribution.** When a commit's content was drafted, edited, or reviewed with AI assistance, attribute only the clear human-readable model name (e.g., `Assisted-by: Gemini Helium`, `Reviewed-by: DeepSeek V4.1 Flash`) in the commit trailers. Do not attribute harnesses/tools (like `opencode`, `Antigravity`) or internal provider/routing prefixes.
- **Formatting.** `nix run nixpkgs#nixpkgs-fmt -- .` before committing.
- **Validation.** Run `nix eval` on changed systemd/services attrs to confirm the rendered unit is what you expect:
  ```bash
  nix eval .#nixosConfigurations.<host>.config.systemd.services.<name>.bindsTo
  nix eval .#nixosConfigurations.<host>.config.systemd.services.<name>.after
  ```
- **Push.** After successful deployment and a clean working tree, push to `origin/primary`. Rebases that rewrite commit hashes require `--force-with-lease` — never plain `--force`. Coordinate force-pushes; this is a multi-operator repo.

## Debugging recipes

### "Cannot find device gravity" (or any VRF)

1. `ls /sys/class/net/gravity` — does the VRF exist?
2. `systemctl status sys-subsystem-net-devices-gravity.device` — is the `.device` unit active?
3. Compare timestamps to localize the race:
   ```bash
   systemctl show systemd-networkd.service         | grep ExecMainStart
   systemctl show sys-subsystem-net-devices-gravity.device | grep ActiveEnter
   systemctl show gravity-srv6.service             | grep ExecMainStart
   ```
   If srv6 started before the `.device` was active, the `.device BindsTo` fix is missing.

### Asymmetric / broken `divi` / 464XLAT return path (leak out `eth0`)

If `mtr` shows normal RTT to the exit host's Gravity hop (`<100 ms`) then jumps (`>200 ms`) starting at `10.200.0.1` (`divi`), **or** `divi` / 464XLAT drops replies completely (`tcpdump` on the exit host shows `divi In` followed by `eth0 Out` instead of `gn* Out`):

1. Check how `main` routes `divi` return traffic on the exit host:
   ```bash
   ip -6 route get fibmatch <client-gravity-ip> from <host-divi-prefix>::1
   ```
   Even when `2a0c:b641:69c::/48 from 2a0c:b641:69c::/48 dev gravity` appears in `ip -6 route show table main`, if `fibmatch` returns `default via ... dev eth0`, `divi` replies are leaking out `eth0` (either returning asymmetrically via public BGP or getting dropped) instead of entering `gravity`.
2. Check for pending kernel/networkd drift from an in-place `colmena apply`:
   ```bash
   readlink -f /run/booted-system/kernel /run/current-system/kernel
   ```
   **Observation (`nah1`, 2026-11-27):** This still happens even when `booted` and `current` kernels match (`6.18.63`), after in-place `colmena apply` reloads `gravity.network` via `systemd-networkd`.
   **Suspected cause (unconfirmed upstream):** Linux `CONFIG_IPV6_SUBTREES` docs warn against mixing `from <prefix>` (SADR) and non-SADR routes in the same table (`table main` mixes `2a0c:b641:69c::/48 from 2a0c:b641:69c::/48 dev gravity`, `<host-prefix>::/60 dev gravity`, and `default nhid ... dev eth0`). In-place `systemd-networkd` updates appear to leave the live `fib6` subtree unreachable to lookups even while `ip -6 route show` still prints the entry.
3. Recovery & prevention:
   - Prefer `colmena apply --reboot` whenever `gravity.network` changes. Rebooting clears the stale live FIB/SADR state reliably.
   - In-place workaround (confirmed on `tyo2`, `tyo4`, `tyo5`, `tyo6`, 2026-12-23, avoiding reboot on `keywa-pin` hosts): explicitly delete the SADR subtree node with `from` (`ip -6 route del 2a0c:b641:69c::/48 from 2a0c:b641:69c::/48 dev gravity metric 1024`), run `networkctl reconfigure gravity`, and re-verify `fibmatch`.

### Anycast PLAT shutdown & stale Babel routes (`2a0c:b641:69c:fb44:a:4::/96`)

All Tokyo nodes (`tyo3=0`, `tyo4=256`, `tyo5=512`, `tyo6=768`, `tyo2=1024`) announce `2a0c:b641:69c:fb44:a:4::/96` via `tayga@plat` (`10.202.0.0/16`) and `protocol static plat_anycast` (excluded from `protocol kernel` under `RA_OPTIMAL`, so local delivery stays on networkd's `dev plat` route). Base `anycastMetric` values are spaced by `256` to avoid routes oscillating between co-located nodes (BIRD's `babel_select_route()` has zero hysteresis, and each node masquerades out its own public IPv4, so any forward-path switch resets active TCP flows).

**Known issue (accepted as-is for now):** When the active higher-priority node shuts down (e.g. Aliyun `StopCharging` ACPI stop), dead lower-metric routes can linger across the ~150-peer Gravity mesh for **~25–90 s** (worst case **~280 s** = `3.5 × 80 s` `update_interval`), temporarily masking live backup nodes (`tyo6`/`tyo2`) and occasionally causing transient routing loops (`Time exceeded: Hop limit`) or `No route`.

- **Why (standard RFC 8966 / BIRD behavior, not a config bug):**
  - Retractions (`metric = 65535`, including `birdc down`'s wildcard retraction + `10 ms` Hello) are strictly **per-neighbor**; `router-id` and `seqno` are ignored on `65535` (RFC 8966 §4.6.9).
  - BIRD sends only **1** shutdown UDP packet per interface with no retry/`ACK_REQ`, and RFC 8966 §3.8.2.2 `seqno` requests for unfeasible updates are intentionally **one-off, non-retransmitted** unicast packets.
  - Per RFC 8966 §3.5.3 (`babel.c:1421-1425`), BIRD ignores unfeasible higher-metric updates to its selected best route without refreshing `r->expires`, falling back to `280 s` expiry.
  - Per RFC 8966 §3.8.1.2 (`babel.c:1530-1535`), once a switched relay holds a different `router-id` (e.g. `tyo6`), it answers `seqno` requests for `tyo4` with `tyo6` instead of forwarding them to `tyo4`.
- **Verified live (2026-12-23):**
  - `tyo4`/`tyo5` stop → `nah0` saw stale `tyo4` (`412`, `Time exceeded: Hop limit`) then stale `tyo5` (`824`) before converging to live `tyo6` (`915`, `8.216.110.61`) at ~7 min.
  - `nah1` (`fb80::/60`, `systemctl stop bird` with `gn*` left up): direct neighbor `nah0` hit `65535` in `1–2 s`, while `tyo2` stayed stuck on stale routes for `25–90 s` (`123–145` stale routes still seen at `+90–110 s`).
  - Temporary metric-`50000` drain on `nah1` (`65534` saturates to `65535` on the first hop): moved `nah0` in `2 s` and `tyo2` in `6 s`, with `seqno` settling at `+30 s` (`3 → 50`).
- **Options if revisited later:**
  1. Minimal hygiene: add `tayga@plat.service` to `systemd.services.bird.after` (and optionally `ExecStopPost = sleep 2`; longer `ExecStopPost` does **not** help because `bird` has already exited and drops return routes).
  2. Avoid cycling impact: put always-on `tyo6` or `tyo2` at `anycastMetric = 0` so intermittent Aliyun nodes stay standby.
  3. Best-effort drain: two static protocols (`plat_anycast` + `disabled;` `plat_anycast_drain` at `50000`), toggling `disable plat_anycast` **first** then `enable plat_anycast_drain` (since `enable` first does not trigger `babel_rt_notify` when `valid` and `router-id` are unchanged), guarded by `systemctl is-system-running = stopping` with `wants = [ "bird.service" ]` (not `requires`). Wait `~300 s` only if willing to trade slow shutdowns near Aliyun's ACPI timeout to outlast `280 s` expiry; a small sender-side BIRD patch bumping `seqno` proactively avoids relying on one-off `seqno` requests.

### Gravity status & diagnostics CLI (`gravity`)

Both a per-host `gravity` command (`modules/gravity/gravity.sh`) and a workstation fleet wrapper (`nix run .#gravity` via `modules/gravity/gravity-fleet.sh`, sharing Nix metadata via `modules/gravity/env.nix`) are available:

- Fleet-wide status + mesh matrix: `nix run .#gravity` (accepts `--hosts a,b`, `--jump <bastion>`, `--fallback`, `--no-mesh`, `--json`). Rows are queried hosts (`FROM`); columns (`TO`) cover queried hosts plus all seen peers in `services.gravity.ownOrgs` (including non-flake nodes).
- Fleet-wide diagnostics: `nix run .#gravity -- diag` (exits non-zero if any host has `FAIL` or is unreachable).
- Single-host passthrough: `nix run .#gravity -- <host> [status|diag [--active]|peers [--missing|--org <name>]|routes [--all]|blackhole|watch]`.
- Org scoping: `tunnel-health` warnings and `gravity status` peer summaries are scoped to local interface/SA faults and `services.gravity.ownOrgs` (default `gowee`, `gowee-isolated`, merged with `ipsec.organization`) so third-party peers don't cause alert fatigue; external degraded counts appear as an info suffix on `PASS` and remain inspectable via `gravity peers --missing`.
- On-host CLI requires `root` for `swanctl`, `birdc`, `nft`, and VRF `ping` probes (`diag` returns non-zero only on `FAIL`). `--fallback` streams local flake-eval `env.nix` metadata + `gravity.sh`, so it reflects the local flake rather than deployed host state if a host has drifted.

### `telegram-user-tracker` on `nah0`

`hosts/nah0/tut-pod/default.nix` runs `inputs.telegram-user-tracker.nixosModules.default` natively as `telegram-user-tracker.service` (no Podman) under `tut:tut`, storing `anon.session` in `/var/lib/tut/anon.session` (`StateDirectory = "tut"`) with `sops.secrets.tut-env` (`owner = "tut"`). If the Telegram session ever needs interactive re-authentication:

```bash
ssh -t root@nah0.rua.st '
  systemctl stop telegram-user-tracker.service &&
  systemd-run --pty --wait -p User=tut -p Group=tut \
    -p EnvironmentFile=/run/secrets/tut-env \
    -p Environment=SESSION_NAME=/var/lib/tut/anon.session \
    $(sed -n "s/^ExecStart=//p" /etc/systemd/system/telegram-user-tracker.service)
'
# Wait for "Tracker is checking", Ctrl+C, then:
ssh root@nah0.rua.st 'systemctl start telegram-user-tracker.service'
```

### Stale-IP `CONNECTING` IKE_SAs (`prune-stale-sas.sh`)

- `ranet` resolves peer hostnames itself via `to_socket_addrs()` and pushes literal IPs to `charon` via VICI `load-conn`, while hardcoding `keyingtries: 0` (infinite retries). Once an `IKE_SA` enters `CONNECTING`, `charon` keeps retrying its originally bound IP forever even after a dynamic-IP peer redials.
- `modules/gravity/prune-stale-sas.sh` compares each active initiator (`_i*`) `CONNECTING` SA's remote IP against the literal IPs currently loaded in `swanctl --list-conns` and force-terminates drifted ones (`timeout 3 swanctl --terminate --force --ike-id`).
- **Reload order is load-bearing:** `systemd.services.gravity-ipsec` `reload` must stay **`ranet up` → `prune-stale-sas.sh` → conditional second `ranet up` (only if ≥1 SA was pruned)**. Do not move pruning before the first `ranet up`, or it compares against the previous 15-minute cycle's IPs.
- Safe dry-run check: `bash modules/gravity/prune-stale-sas.sh --dry-run`.

### FakeTCP (`ftcp-tcx`) `partial_skip` on idle peers

With `useXtChecksum = false`, `ftcp-tcx status` commonly shows high `partial_skip` / `failopen` ratios (e.g. `~45%` of incremental `tx`) on idle peers while active peers stay near `0`:

- **Expected cause:** Userspace `charon` sends IKEv2 `INFORMATIONAL` (DPD) packets (`61 B` UDP with `0000 0000` Non-ESP marker) via a regular UDP socket. On NICs with TX checksum offload (e.g. `virtio_net` on `tyo2`), those packets reach TCX egress as `CHECKSUM_PARTIAL`, so the pure-BPF oracle intentionally fail-opens as plain UDP (`partial_skip` + `failopen`).
- **Why active peers look clean:** Continuous ESP-in-UDP data goes through `xfrm_output()` (software checksum, `CHECKSUM_NONE` + `uh->check = 0`) and suppresses `charon`'s idle DPD probes (RFC 7296). Interfaces without TX checksum offload (e.g. L3 PPP) also report `partial_skip = 0` because UDP checksums are already computed before TCX egress.
- **No action needed:** Only watch for `tx_csum_err > 0` or unexpected `tx_mtu_skip` / `tx_gso_skip` on active data paths. Enabling `useXtChecksum = true` just to wrap a handful of `61 B` DPD probes is not worth the extra kernel modules / reboot cost.

### NixOS `/persist` Pull Backup (`persist-backup-stream`)

- `modules/common.nix` defines a forced-command SSH key (`restrict,command="${persistBackupStream}"`) on hosts with impermanence (`environment.persistence`).
- `persist-backup-stream` acquires `/run/persist-backup.lock`, recreates a read-only Btrfs snapshot at `/persist/.backup-snap`, streams `tar --zstd --numeric-owner --acls --xattrs` (excluding `.nobackup`-tagged directories via `--exclude-tag-all=.nobackup`, `config.sops.age.keyFile`, `var/log/journal/*`, `var/cache/*`, and `var/lib/systemd/coredump/*`), and deletes the snapshot on `EXIT`.
- **Keep `restrict,` in `authorizedKeys`:** On `keywa-pin` hosts (`tyo2`), initrd key extraction intentionally strips `restrict,` entries while keeping them active at runtime. Do **not** embed private infrastructure hostnames, IPs, or local device topology in this repo when modifying backup keys or exclusions.

### Follow-ups

- Consider moving VictoriaLogs overlay ingestion to authenticated transport (e.g., mTLS or token over HTTPS) instead of relying solely on source-address filtering.

### Force-push safety

Before `--force-with-lease`, check `git log @{u}..HEAD` to confirm you're not about to clobber a peer's push.

### Privacy

- 涉及隐私与敏感信息（PII、非公开网络拓扑、节点明文等）的操作务必**单独向用户确认**后再执行，不要擅自写入仓库或上传到任何外部平台 / pastebin（包括但不限于：公网/underlay IP、域名、peer/org 名称、XFRM interface ID、家庭/本地设备名、精确城市与家宽/校园运营商等）。
- 确需对外分享诊断/统计信息时，必须先与用户单独确认脱敏粒度（如仅保留匿名序号、国家代码、泛化云厂商类别），并在上传外部 pastebin 前优先保留可撤回删除的 token / 凭据（或先给出预览确认后再贴）。
