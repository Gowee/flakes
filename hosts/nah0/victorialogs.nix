{ pkgs, ... }:
let
  gravityAddr = "2a0c:b641:69c:faf0::1";
in
{
  services.victorialogs = {
    enable = true;
    listenAddress = "[${gravityAddr}]:9428";
    # Default DynamicUser=true stores data in /var/lib/private/victorialogs,
    # which is already persisted via /persist/var/lib/private in configuration.nix.
    extraOptions = [
      "-enableTCP6"
      "-retentionPeriod=90d"
      "-retention.maxDiskSpaceUsageBytes=5GB"
      "-memory.allowedBytes=128MiB"
      "-syslog.listenAddr.udp=[${gravityAddr}]:1514"
      "-syslog.listenAddr.tcp=[${gravityAddr}]:1514"
    ];
  };

  systemd.services.victorialogs = {
    after = [
      "network-online.target"
      "sys-subsystem-net-devices-gravity.device"
    ];
    wants = [ "network-online.target" ];
    bindsTo = [ "sys-subsystem-net-devices-gravity.device" ];
    serviceConfig = {
      BindNetworkInterface = "gravity";
      MemoryHigh = "200M";
      MemoryMax = "256M";
    };
  };

  # Restrict VictoriaLogs ports on the shared Gravity mesh to own-fleet prefixes.
  # Note: this stops accidental/opportunistic access, not a malicious Babel peer
  # spoofing source prefixes. The LAN gateway SNATs LAN IPv6 (including pi0) to fac0::1.
  networking.nftables.tables.victorialogs-acl = {
    family = "inet";
    content = ''
      set vl_allow {
        type ipv6_addr
        flags interval
        elements = {
          2a0c:b641:69c:fac0::/60,
          2a0c:b641:69c:faf0::/60,
          2a0c:b641:69c:fb40::/60,
          2a0c:b641:69c:fb50::/60,
          2a0c:b641:69c:fb60::/60,
          2a0c:b641:69c:fb80::/60,
          2a0c:b641:69c:fb90::/60,
          2a0c:b641:69c:fba0::/60,
          2a0c:b641:69c:fbb0::/60,
        }
      }

      chain input {
        type filter hook input priority filter; policy accept;
        iifname "gravity" tcp dport { 1514, 9428 } ip6 saddr != @vl_allow counter drop
        iifname "gravity" udp dport 1514 ip6 saddr != @vl_allow counter drop
      }
    '';
  };

  # systemd-socket-proxyd rejects bracketed IPv6 literals ([addr]:port).
  networking.hosts."${gravityAddr}" = [ "victorialogs.gravity" ];

  # Bridge default-VRF loopback (for Traefik) into the gravity VRF without
  # relaxing net.ipv4/6 l3mdev_accept or weakening VictoriaLogs isolation.
  systemd.sockets.victorialogs-proxy = {
    description = "Default-VRF loopback socket for VictoriaLogs";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "127.0.0.1:9428" ];
  };

  systemd.services.victorialogs-proxy = {
    description = "Proxy 127.0.0.1:9428 into gravity VRF for VictoriaLogs";
    requires = [
      "victorialogs-proxy.socket"
      "victorialogs.service"
    ];
    after = [
      "victorialogs-proxy.socket"
      "victorialogs.service"
      "sys-subsystem-net-devices-gravity.device"
    ];
    bindsTo = [ "sys-subsystem-net-devices-gravity.device" ];
    serviceConfig = {
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5min victorialogs.gravity:9428";
      BindNetworkInterface = "gravity";
      DynamicUser = true;
      PrivateTmp = true;
    };
  };
}
