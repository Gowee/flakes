{ config, lib, pkgs, ... }:
let
  cfg = config.services.ftcp-tcx;
  pinDir = "/sys/fs/bpf/ftcp-tcx";
  escapedIface = lib.replaceStrings [ "-" ] [ "\\x2d" ] cfg.interface;
  ifaceDevice = "sys-subsystem-net-devices-${escapedIface}.device";

  ftcpPkg = pkgs.stdenv.mkDerivation {
    pname = "ftcp-tcx";
    version = "0.1.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./ftcp_tcx_common.h
        ./ftcp_tcx_bpf.c
        ./ftcp_tcx_ctl.c
      ];
    };
    nativeBuildInputs = [
      pkgs.llvmPackages.clang-unwrapped
    ];
    buildInputs = [
      pkgs.libbpf
      pkgs.elfutils
      pkgs.zlib
      pkgs.linuxHeaders
    ];
    dontConfigure = true;
    dontStrip = true;
    buildPhase = ''
      runHook preBuild
      ${pkgs.llvmPackages.clang-unwrapped}/bin/clang -O2 -g -target bpf -Wall -Wextra -Werror \
        -I${pkgs.linuxHeaders}/include \
        -I${pkgs.libbpf}/include \
        -c ftcp_tcx_bpf.c -o ftcp_tcx_bpf.o
      ${pkgs.stdenv.cc.targetPrefix}cc -O2 -Wall -Wextra -Werror \
        ftcp_tcx_ctl.c -o ftcp_tcx_ctl \
        -I${pkgs.libbpf}/include \
        -L${pkgs.libbpf}/lib -lbpf -lelf -lz
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin $out/lib/ftcp-tcx
      install -m 0755 ftcp_tcx_ctl $out/bin/ftcp-tcx
      install -m 0644 ftcp_tcx_bpf.o $out/lib/ftcp-tcx/ftcp_tcx_bpf.o
      runHook postInstall
    '';
  };

  isIpv4Str = ip:
    let
      parts = lib.splitString "." ip;
    in
    builtins.match "([0-9]{1,3}\\.){3}[0-9]{1,3}" ip != null
    && builtins.length parts == 4
    && builtins.all (o: let n = lib.toIntBase10 o; in n >= 0 && n <= 255) parts;
  isIpv6Str = ip: builtins.match "[0-9A-Fa-f:]+" ip != null && lib.hasInfix ":" ip && !lib.hasInfix ":::" ip;
  v4Peers = builtins.filter (p: !lib.hasInfix ":" p.ip) cfg.peers;
  v6Peers = builtins.filter (p: lib.hasInfix ":" p.ip) cfg.peers;

  loadArgs = lib.concatStringsSep " " (
    [
      "${ftcpPkg}/lib/ftcp-tcx/ftcp_tcx_bpf.o"
      (lib.escapeShellArg cfg.interface)
      (toString cfg.localPort)
      (toString cfg.maxOuterMtu)
      pinDir
    ]
    ++ lib.optional cfg.isPpp "--ppp"
    ++ lib.optional (cfg.ingressMode == "tcx") "--tcx-ingress"
    ++ lib.optional cfg.strictIngress "--strict-ingress"
    ++ lib.optional cfg.trackAck "--track-ack"
  );

  xtChain = "FTCP_CHECKSUM";
  setupXtChecksum = lib.optionalString cfg.useXtChecksum (
    let
      v4Rules = lib.concatMapStringsSep "\n"
        (p: ''
          iptables-nft -t mangle -A ${xtChain} -o ${lib.escapeShellArg cfg.interface} -p udp --sport ${toString cfg.localPort} -d ${lib.escapeShellArg p.ip} --dport ${toString p.port} -j CHECKSUM --checksum-fill
        '')
        v4Peers;
      v6Rules = lib.concatMapStringsSep "\n"
        (p: ''
          ip6tables-nft -t mangle -A ${xtChain} -o ${lib.escapeShellArg cfg.interface} -p udp --sport ${toString cfg.localPort} -d ${lib.escapeShellArg p.ip} --dport ${toString p.port} -j CHECKSUM --checksum-fill
        '')
        v6Peers;
    in
    ''
      ${if v4Peers != [ ] then ''
        iptables-nft -t mangle -N ${xtChain} 2>/dev/null || iptables-nft -t mangle -F ${xtChain}
        ${v4Rules}
        iptables-nft -t mangle -C POSTROUTING -j ${xtChain} 2>/dev/null || iptables-nft -t mangle -A POSTROUTING -j ${xtChain}
      '' else ''
        iptables-nft -t mangle -D POSTROUTING -j ${xtChain} 2>/dev/null || true
        iptables-nft -t mangle -F ${xtChain} 2>/dev/null || true
        iptables-nft -t mangle -X ${xtChain} 2>/dev/null || true
      ''}
      ${if v6Peers != [ ] then ''
        ip6tables-nft -t mangle -N ${xtChain} 2>/dev/null || ip6tables-nft -t mangle -F ${xtChain}
        ${v6Rules}
        ip6tables-nft -t mangle -C POSTROUTING -j ${xtChain} 2>/dev/null || ip6tables-nft -t mangle -A POSTROUTING -j ${xtChain}
      '' else ''
        ip6tables-nft -t mangle -D POSTROUTING -j ${xtChain} 2>/dev/null || true
        ip6tables-nft -t mangle -F ${xtChain} 2>/dev/null || true
        ip6tables-nft -t mangle -X ${xtChain} 2>/dev/null || true
      ''}
    ''
  );

  teardownXtChecksum = lib.optionalString cfg.useXtChecksum ''
    iptables-nft -t mangle -D POSTROUTING -j ${xtChain} 2>/dev/null || true
    iptables-nft -t mangle -F ${xtChain} 2>/dev/null || true
    iptables-nft -t mangle -X ${xtChain} 2>/dev/null || true
    ip6tables-nft -t mangle -D POSTROUTING -j ${xtChain} 2>/dev/null || true
    ip6tables-nft -t mangle -F ${xtChain} 2>/dev/null || true
    ip6tables-nft -t mangle -X ${xtChain} 2>/dev/null || true
  '';

  ifArg = lib.escapeShellArg cfg.interface;
  src6Arg = if cfg.srcIpv6 != null then lib.escapeShellArg cfg.srcIpv6 else "-";
  staticV4Ips = map (p: p.ip) v4Peers;
  stateFile = "/run/ftcp-tcx/state";

  resolveSrc4 =
    if cfg.srcIpv4 != null then
      ''src4=${lib.escapeShellArg cfg.srcIpv4}''
    else
      ''
        src4="$(ip -4 -o addr show dev ${ifArg} scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
        [ -n "$src4" ] || src4="-"
      '';

  syncDynamicPeers = lib.optionalString (cfg.dynamicPeerOrgs != [ ]) ''
    sa_dump="$(timeout 3 swanctl --list-sas 2>/dev/null || true)"
    if [ -n "$sa_dump" ]; then
      static_ips=" ${lib.concatMapStringsSep " " lib.escapeShellArg staticV4Ips} "
      dyn_file="/run/ftcp-tcx/dyn-peers"
      target_orgs=${lib.escapeShellArg (lib.concatStringsSep " " cfg.dynamicPeerOrgs)}
      new_ips="$(printf '%s\n' "$sa_dump" | awk -v org_list="$target_orgs" '
        BEGIN {
          q = sprintf("%c", 39)
          n = split(org_list, arr, " ")
          for (i = 1; i <= n; i++) if (arr[i] != "") want[arr[i]] = 1
          sa_id = 0
        }
        /^[A-Za-z0-9_-]+: #[0-9]+.*ESTABLISHED/ {
          id = $2; sub(/^#/, "", id); sub(/,.*$/, "", id); sa_id = id + 0
        }
        /^  remote / {
          if (index($0, q) == 0) next
          if (!match($0, /@ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\[/)) next
          ip = substr($0, RSTART + 2, RLENGTH - 3)
          s1 = index($0, q)
          rest = substr($0, s1 + 1)
          s2 = index(rest, q)
          if (s2 == 0) next
          dn = substr(rest, 1, s2 - 1)
          org = ""; cn = ""
          m = split(dn, parts, ",")
          for (j = 1; j <= m; j++) {
            p = parts[j]
            sub(/^ +/, "", p); sub(/ +$/, "", p)
            if (p ~ /^O=/) org = substr(p, 3)
            else if (p ~ /^CN=/) cn = substr(p, 4)
          }
          if (org == "" || !(org in want) || cn == "") next
          k = org "/" cn
          if (!(k in best_id) || sa_id >= best_id[k]) {
            best_id[k] = sa_id
            best_ip[k] = ip
          }
        }
        END {
          for (k in best_ip) {
            ip = best_ip[k]
            if (!(ip in seen)) { seen[ip] = 1; print ip }
          }
        }
      ' | sort -u)"
      if [ -n "$new_ips" ]; then
        old_ips=""
        if [ -r "$dyn_file" ]; then
          old_ips="$(cat "$dyn_file" || true)"
        fi
        new_ips_pad=" $(printf '%s' "$new_ips" | tr '\n' ' ') "
        old_ips_pad=" $(printf '%s' "$old_ips" | tr '\n' ' ') "
        applied=""
        for ip in $new_ips; do
          case "$static_ips" in
            *" $ip "*) continue ;;
          esac
          case "$old_ips_pad" in
            *" $ip "*) applied="$applied$ip"$'\n' ;;
            *)
              if ftcp-tcx add ${pinDir} "$ip" ${toString cfg.localPort}; then
                applied="$applied$ip"$'\n'
              fi
              ;;
          esac
        done
        for ip in $old_ips; do
          case "$static_ips" in
            *" $ip "*) continue ;;
          esac
          case "$new_ips_pad" in
            *" $ip "*) ;;
            *) ftcp-tcx del ${pinDir} "$ip" ${toString cfg.localPort} || true ;;
          esac
        done
        printf '%s' "$applied" >"$dyn_file.tmp" && mv -f "$dyn_file.tmp" "$dyn_file"
      fi
    fi
  '';

  dynRuntimeInputs =
    lib.optionals (cfg.srcIpv4 == null) [ pkgs.iproute2 pkgs.gawk pkgs.coreutils ]
    ++ lib.optionals (cfg.dynamicPeerOrgs != [ ]) [ pkgs.gawk pkgs.coreutils config.services.strongswan-swanctl.package ];

  stopScript = pkgs.writeShellApplication {
    name = "ftcp-tcx-stop";
    runtimeInputs = [ ftcpPkg ] ++ lib.optionals cfg.useXtChecksum [ pkgs.iptables ];
    text = ''
      ${teardownXtChecksum}
      ftcp-tcx unload ${pinDir} || true
    '';
  };

  reloadXtScript = pkgs.writeShellApplication {
    name = "ftcp-tcx-reload-xt";
    runtimeInputs = lib.optionals cfg.useXtChecksum [ pkgs.iptables ];
    text = if cfg.useXtChecksum then setupXtChecksum else "true";
  };

  startScript = pkgs.writeShellApplication {
    name = "ftcp-tcx-start";
    runtimeInputs = [ ftcpPkg ] ++ dynRuntimeInputs ++ lib.optionals cfg.useXtChecksum [ pkgs.iptables ];
    text = ''
      cleanup() {
        rc=$?
        if [ "$rc" -ne 0 ]; then
          ${stopScript}/bin/ftcp-tcx-stop || true
        fi
      }
      trap cleanup EXIT
      if [ -d ${pinDir} ]; then
        ftcp-tcx unload ${pinDir} || true
      fi
      ftcp-tcx load ${loadArgs}
      ${lib.concatMapStringsSep "\n" (p:
        "ftcp-tcx add ${pinDir} ${lib.escapeShellArg p.ip} ${toString p.port}"
      ) cfg.peers}
      ${setupXtChecksum}
      rm -f /run/ftcp-tcx/dyn-peers /run/ftcp-tcx/dyn-* /run/ftcp-tcx/state
      ${resolveSrc4}
      ${syncDynamicPeers}
      ftcp-tcx ensure ${pinDir} ${ifArg} "$src4" ${src6Arg} ${toString cfg.localPort} 0 ${toString cfg.keepaliveEveryTicks} ${stateFile} || true
    '';
  };

  ensureScript = pkgs.writeShellApplication {
    name = "ftcp-tcx-ensure";
    runtimeInputs = [ ftcpPkg pkgs.coreutils ] ++ dynRuntimeInputs;
    text = ''
      tick_file="/run/ftcp-tcx/tick"
      tick=0
      if [ -r "$tick_file" ]; then
        read -r tick <"$tick_file" || tick=0
        case "$tick" in
          ""|*[!0-9]*) tick=0 ;;
        esac
      fi
      ${resolveSrc4}
      if [ "$tick" -eq 0 ]; then
        ${syncDynamicPeers}
      fi
      rc=0
      ftcp-tcx ensure ${pinDir} ${ifArg} "$src4" ${src6Arg} ${toString cfg.localPort} "$tick" ${toString cfg.keepaliveEveryTicks} ${stateFile} || rc=$?
      tick=$(( (tick + 1) % ${toString cfg.keepaliveEveryTicks} ))
      printf '%s\n' "$tick" >"$tick_file"
      exit "$rc"
    '';
  };
in
{
  options.services.ftcp-tcx = {
    enable = lib.mkEnableOption "minimal zero-daemon TCX/XDP FakeTCP data plane";

    interface = lib.mkOption {
      type = lib.types.str;
      default = "eth0";
      description = "Outer WAN interface to attach TCX egress and XDP/TCX ingress.";
    };

    localPort = lib.mkOption {
      type = lib.types.port;
      default = 13000;
      description = "Dedicated local UDP port to wrap as FakeTCP (matches IPsec/Gravity port). Must be reserved exclusively for this tunnel.";
    };

    maxOuterMtu = lib.mkOption {
      type = lib.types.ints.between 576 1500;
      default = if cfg.isPpp then 1492 else 1500;
      description = "Outer interface MTU ceiling; packets with old_tot + 12 > maxOuterMtu fail open as plain UDP. Clamped <= 1500 for BPF loop bound.";
    };

    ingressMode = lib.mkOption {
      type = lib.types.enum [ "xdp" "tcx" ];
      default = "xdp";
      description = "Ingress attach mode. Forced to tcx when isPpp = true.";
    };

    isPpp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Set true for L3 PPP interfaces without Ethernet headers (e.g. pppoe-wan).";
    };

    strictIngress = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        When true, require ingress TCP data ACK packets to match an entry in
        ftcp_peers before rewriting to UDP. Defaults to false so dynamic-IP
        peers (e.g. PPPoE reconnects) keep working without waiting for peer-map
        refresh; keep localPort reserved and firewall-filtered accordingly.
      '';
    };

    trackAck = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        When true, track each allowlisted peer's latest TCP sequence end on
        ingress and echo it as ack_seq on egress. Helps bidirectional traffic
        traverse strict stateful TCP NATs (e.g. OpenWrt with
        nf_conntrack_tcp_be_liberal=0); adds one peer-map lookup per ingress
        data packet when strictIngress = false.
      '';
    };

    srcIpv4 = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Local IPv4 source address used by ftcp-tcx ensure raw SYN/ACK probes. When null, auto-detected from interface at runtime.";
    };

    dynamicPeerOrgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "IKE peer organizations (e.g. config.services.gravity.ownOrgs) whose ESTABLISHED IPv4 SAs are discovered dynamically from swanctl --list-sas, keeping the newest SA per (O, CN).";
    };

    srcIpv6 = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Local IPv6 source address used by ftcp-tcx ensure raw SYN/ACK probes.";
    };

    ensureIntervalSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Interval in seconds for ftcp-tcx-ensure.timer.";
    };

    keepaliveEveryTicks = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Send an empty ACK keepalive once every N ensure ticks while ESTABLISHED (default 5 * 5s = 25s).";
    };

    useXtChecksum = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Normalize CHECKSUM_PARTIAL UDP packets for configured peers via
        iptables-nft xt_CHECKSUM --checksum-fill in mangle POSTROUTING so
        charon IKE/DPD and kernel UDP tunnels can also be wrapped as FakeTCP.
        Requires loading xt_CHECKSUM and nft_compat (reboot needed when
        security.lockKernelModules = true).
      '';
    };

    peers = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          ip = lib.mkOption {
            type = lib.types.str;
            description = "Remote peer IPv4 or IPv6 address.";
          };
          port = lib.mkOption {
            type = lib.types.ints.between 1 65535;
            default = 13000;
            description = "Remote peer UDP/FakeTCP port.";
          };
        };
      });
      default = [ ];
      description = "Allowlisted remote FakeTCP peers (IPv4 and/or IPv6).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.localPort > 0;
        message = "services.ftcp-tcx.localPort must be in 1..65535";
      }
      {
        assertion = cfg.peers != [ ] || cfg.dynamicPeerOrgs != [ ];
        message = "services.ftcp-tcx.peers or dynamicPeerOrgs must not both be empty when enabled";
      }
      {
        assertion = builtins.length cfg.peers <= 64;
        message = "services.ftcp-tcx supports at most 64 static peers (FTCP_MAX_PEERS)";
      }
      {
        assertion = builtins.all (o: builtins.match "[A-Za-z0-9._-]+" o != null) cfg.dynamicPeerOrgs;
        message = "services.ftcp-tcx.dynamicPeerOrgs entries must match [A-Za-z0-9._-]+";
      }
      {
        assertion = builtins.all (p: isIpv4Str p.ip || isIpv6Str p.ip) cfg.peers;
        message = "services.ftcp-tcx.peers entries must be valid IPv4 or IPv6 literals";
      }
      {
        assertion = cfg.srcIpv4 == null || isIpv4Str cfg.srcIpv4;
        message = "services.ftcp-tcx.srcIpv4 must be null (auto) or a valid IPv4 literal";
      }
      {
        assertion = v6Peers == [ ] || (cfg.srcIpv6 != null && isIpv6Str cfg.srcIpv6);
        message = "services.ftcp-tcx.srcIpv6 must be a valid IPv6 literal when IPv6 peers are configured";
      }
    ];

    boot.kernelModules = lib.optionals cfg.useXtChecksum [
      "xt_CHECKSUM"
      "nft_compat"
    ];

    environment.systemPackages = [ ftcpPkg ];

    systemd.services.ftcp-tcx = {
      description = "Minimal zero-daemon FakeTCP TCX/XDP data plane";
      after = [
        "network-online.target"
        ifaceDevice
      ] ++ lib.optional (cfg.useXtChecksum && config.networking.nftables.enable) "nftables.service";
      wants = [
        "network-online.target"
      ];
      unitConfig = lib.mkIf (cfg.useXtChecksum && config.networking.nftables.enable) {
        ReloadPropagatedFrom = "nftables.service";
      };
      bindsTo = [ ifaceDevice ];
      before = lib.optionals (config.services.gravity.ipsec.enable or false) [
        "strongswan-swanctl.service"
        "gravity-ipsec.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RequiresMountsFor = "/sys/fs/bpf";
        ExecStart = "${startScript}/bin/ftcp-tcx-start";
        ExecReload = "${reloadXtScript}/bin/ftcp-tcx-reload-xt";
        ExecStop = "${stopScript}/bin/ftcp-tcx-stop";
        RuntimeDirectory = "ftcp-tcx";
        RuntimeDirectoryPreserve = "yes";
      };
    };

    systemd.services.ftcp-tcx-ensure = {
      description = "FakeTCP handshake and keepalive probe";
      after = [ "ftcp-tcx.service" ];
      unitConfig.ConditionPathExists = "${pinDir}/ftcp_peers";
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "15s";
        ExecStart = "${ensureScript}/bin/ftcp-tcx-ensure";
        RuntimeDirectory = "ftcp-tcx";
        RuntimeDirectoryPreserve = "yes";
      };
    };

    systemd.services.nftables.serviceConfig.ExecStartPost = lib.mkIf (cfg.useXtChecksum && config.networking.nftables.enable) [
      "${reloadXtScript}/bin/ftcp-tcx-reload-xt"
    ];

    systemd.timers.ftcp-tcx-ensure = {
      description = "Periodic FakeTCP handshake and keepalive timer";
      after = [ "ftcp-tcx.service" ];
      bindsTo = [ "ftcp-tcx.service" ];
      wantedBy = [ "ftcp-tcx.service" ];
      timerConfig = {
        OnActiveSec = "${toString cfg.ensureIntervalSec}s";
        OnUnitInactiveSec = "${toString cfg.ensureIntervalSec}s";
        AccuracySec = "1s";
      };
    };
  };
}
