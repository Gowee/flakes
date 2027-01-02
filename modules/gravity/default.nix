# Ref: https://github.com/NickCao/flakes/blob/cf61843573814d5cc48964dea0b75c7402489da3/modules/gravity/default.nix
{ config
, pkgs
, lib
, inputs
, ...
}:
with lib;
let
  cfg = config.services.gravity;
  stateful = config.systemd.network.netdevs.stateful.vrfConfig.Table;
  stateles = config.systemd.network.netdevs.stateles.vrfConfig.Table;
  hasAnycastPlat = cfg.divi.enable && cfg.divi.anycastPrefix != null;
  domain = config.networking.domain;
  gravityIp =
    if cfg.address != [ ] then
      lib.head (lib.splitString "/" (lib.head cfg.address))
    else
      "";
  gravitySshdConfig = pkgs.writeText "gravity-sync-sshd.conf" ''
    Port 22
    ListenAddress ${gravityIp}
    PidFile /run/gravity-sshd.pid
    ${lib.concatMapStringsSep "\n" (k: "HostKey ${k.path}") config.services.openssh.hostKeys}
    AllowUsers gravity
    PermitRootLogin no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    UsePAM yes
    AuthorizedKeysFile /run/gravity/authorized_keys
    ForceCommand ${gravitySyncCli}/bin/gravity-sync serve
    AllowTcpForwarding no
    AllowAgentForwarding no
    AllowStreamLocalForwarding no
    X11Forwarding no
    PermitTTY no
    PermitUserEnvironment no
    MaxSessions 1
    MaxAuthTries 2
    LoginGraceTime 10
    MaxStartups 5:20:40
    PerSourceMaxStartups 2
    PerSourceNetBlockSize 32:128
    ClientAliveInterval 10
    ClientAliveCountMax 1
    LogLevel INFO
  '';
  syncObservers =
    if cfg.sync.observers != [ ] then
      cfg.sync.observers
    else
      map (h: "ssh://${h}.${domain}") [
        "nah0"
        "nah1"
        "tyo2"
        "nium0"
        "tyo3"
        "tyo4"
        "tyo5"
        "tyo6"
      ];
  syncKnownHostsFile = pkgs.writeText "gravity-known-hosts" (
    lib.concatStringsSep "\n" cfg.sync.knownHosts + "\n"
  );
  gravitySyncCli = pkgs.writeShellApplication {
    name = "gravity-sync";
    runtimeInputs =
      [
        pkgs.coreutils
        pkgs.curl
        pkgs.gawk
        pkgs.gnused
        pkgs.jq
        pkgs.openssh
        pkgs.openssl
        config.systemd.package
      ]
      ++ lib.optional cfg.ipsec.enable config.services.strongswan-swanctl.package;
    text = ''
      export GRAVITY_OBSERVER_NAME=${lib.escapeShellArg config.networking.hostName}
      export GRAVITY_OBSERVER_FQDN=${lib.escapeShellArg config.networking.fqdn}
      export GRAVITY_SYNC_MAX_AGE=${lib.escapeShellArg (toString cfg.sync.maxAge)}
      export GRAVITY_SYNC_MIN_OBSERVERS=${lib.escapeShellArg (toString cfg.sync.minObservers)}
      export GRAVITY_SYNC_OBSERVERS=${lib.escapeShellArg (lib.concatStringsSep " " syncObservers)}
      export GRAVITY_SYNC_APPLY=${if cfg.sync.applyToIpsec then "1" else "0"}
      export GRAVITY_KNOWN_HOSTS=${lib.escapeShellArg (toString syncKnownHostsFile)}
      export GRAVITY_SYNC_SERVE_BIN="$0"
      ${lib.optionalString cfg.ipsec.enable "export GRAVITY_IPSEC_KEY=${lib.escapeShellArg config.sops.secrets.ipsec.path}"}

      ${builtins.readFile ./sync.sh}
    '';
  };

  gravityCli = pkgs.writeShellApplication {
    name = "gravity";
    runtimeInputs =
      [
        pkgs.coreutils
        pkgs.gawk
        pkgs.jq
        pkgs.iproute2
        pkgs.iputils
        pkgs.nftables
        config.systemd.package
      ]
      ++ lib.optional cfg.bird.enable config.services.bird.package
      ++ lib.optional cfg.ipsec.enable config.services.strongswan-swanctl.package;
    text = ''
      ${import ./env.nix {
        inherit lib config;
        blackholeScript = toString ./check-blackhole.sh;
      }}

      ${builtins.readFile ./gravity.sh}
    '';
  };
in
{
  imports = [ inputs.strongswan-kernel-rust.nixosModules.default ];

  options.services.gravity = {
    enable = mkEnableOption "gravity overlay network, next generation";
    ipsec = {
      enable = mkEnableOption "ipsec";
      organization = mkOption { type = types.str; };
      commonName = mkOption { type = types.str; };
      endpoints = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              serialNumber = mkOption { type = types.str; };
              addressFamily = mkOption { type = types.str; };
              address = mkOption {
                type = types.nullOr types.str;
                default = null;
              };
            };
          }
        );
      };
      port = mkOption {
        type = types.port;
        default = 13000;
      };
      interfaces = mkOption {
        type = types.listOf types.str;
        default = [ ];
      };
      proposals = {
        ike = mkOption {
          type = types.listOf types.str;
          default = [
            "aes256gcm16-prfsha384-ecp384-ke1_mlkem1024"
            "chacha20poly1305-prfsha384-ecp384-ke1_mlkem1024"
            "chacha20poly1305-prfsha256-curve25519"
            "default"
          ];
          description = "ordered IKEv2 proposals passed to ranet";
        };
        esp = mkOption {
          type = types.listOf types.str;
          default = [
            "aes256gcm16-ecp384-ke1_mlkem1024"
            "chacha20poly1305-ecp384-ke1_mlkem1024"
            "chacha20poly1305-curve25519"
            "chacha20poly1305"
            "default"
          ];
          description = "ordered ESP proposals passed to ranet";
        };
      };
    };
    reload.enable = mkEnableOption "auto reload registry";
    sync = {
      enable = mkEnableOption "serve registry/registry-dynamic/endpoints-dynamic over SSH (gravity user) and cross-check NAT endpoints";
      observers = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "peer observer URLs (ssh://<host> or http[s]://...); defaults to ssh://<host>.<networking.domain> own-fleet hosts";
      };
      knownHosts = mkOption {
        type = types.listOf types.str;
        default = [
          "nah0.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO9RhBq7JYBEzPRIWZj280kso4iR7BwARbXZ162FHvpH"
          "nah1.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFvszPPlmtsJZOCuHwRsOO08u4wi01k4rGWcCH7QdEGc"
          "tyo2.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP8HnDUDA6kcfDA+2kwKI8UVKHJto2x8f7y1Sg4ZLfDe"
          "nium0.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHurcSwfLCj82LRGBTaAXiRIrubk/rem+aFVeLTChLRg"
          "tyo4.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEIx3OU9JFRomHHQGY7zNbhuA66fvxDz1eYSuwOMG80n"
          "tyo5.${domain} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAuofHd1iFc/YjC4JNDBPDKEqGSbmos3q4WE/T7iRdQB"
        ];
        description = "pinned SSH host keys used with StrictHostKeyChecking=yes when fetching peer endpoints";
      };
      maxAge = mkOption {
        type = types.int;
        default = 300;
        description = "maximum age (seconds) for peer observations during merge";
      };
      minObservers = mkOption {
        type = types.int;
        default = 2;
        description = "minimum agreeing observers required to fill a missing endpoint address";
      };
      interval = mkOption {
        type = types.str;
        default = "*:0/2";
        description = "systemd OnCalendar schedule for endpoints-dynamic + merge";
      };
      applyToIpsec = mkOption {
        type = types.bool;
        default = false;
        description = "feed /run/gravity/registry-dynamic.json to ranet when newer than /var/lib/gravity/registry.json";
      };
      serveInGravity = mkOption {
        type = types.bool;
        default = true;
        description = "run a dedicated gravity-user-only sshd bound to the gravity VRF address";
      };
    };
    blackholeCheck = {
      enable = mkEnableOption "periodic Babel transit blackhole checker";
      interval = mkOption {
        type = types.str;
        default = "hourly";
        description = "systemd OnCalendar schedule for blackhole checks";
      };
      allLinks = mkOption {
        type = types.bool;
        default = false;
        description = "test every link per peer instead of deduplicating by peer CN";
      };
      ntfyUrlFile = mkOption {
        type = types.nullOr (types.either types.path types.str);
        default = null;
        description = "path to file containing the ntfy reporting URL";
      };
    };
    config = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "path to ranet config";
    };
    table = mkOption {
      type = types.int;
      default = 200;
      description = "routing table number for the vrf interface";
    };
    address = mkOption {
      default = [ ];
      type = types.listOf types.str;
      description = "list of addresses to be added to the vrf interface";
    };
    bird = {
      enable = mkEnableOption "bird integration";
      exit.enable = mkEnableOption "exit node";
      prefix = mkOption {
        type = types.str;
        description = "prefix to be announced for local node";
      };
      pattern = mkOption {
        type = types.str;
        default = "grv*";
        description = "pattern for wireguard interfaces";
      };
      rxcost = mkOption {
        type = types.int;
        default = 32;
        description = "babel interface rxcost";
      };
    };
    divi = {
      enable = mkEnableOption "sample divi configuration";
      prefix = mkOption {
        type = types.str;
        description = "prefix to be announced for nat64";
      };
      dynamic-pool = mkOption {
        type = types.str;
        default = "10.200.0.0/16";
        description = "prefix for dynamic assignment";
      };
      oif = mkOption {
        type = types.str;
        default = "ens3";
        description = "name of ipv4 outbound interface";
      };
      allow = mkOption {
        default = [ "2a0c:b641:69c::/48" ];
        type = types.listOf types.str;
        description = "list of addresses allowed to use divi";
      };
      anycastPrefix = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "optional anycast prefix served by an additional tayga@plat instance";
      };
      anycastMetric = mkOption {
        type = types.nullOr (types.ints.between 0 60000);
        default = null;
        description = "base babel_metric advertised for anycastPrefix (higher = lower priority; capped at 60000 to avoid BABEL_INFINITY saturation)";
      };
      anycastDynamicPool = mkOption {
        type = types.str;
        default = "10.202.0.0/16";
        description = "prefix for dynamic assignment on the anycast plat tayga instance";
      };
      anycastIpv4Addr = mkOption {
        type = types.str;
        default = "10.202.0.1";
        description = "ipv4 address for the anycast plat tayga instance";
      };
    };
    srv6 = {
      enable = mkEnableOption "sample srv6 configuration";
      prefix = mkOption {
        type = types.str;
        description = "prefix for srv6 actions";
      };
    };
    ownOrgs = mkOption {
      type = types.listOf types.str;
      default = [ "gowee" "gowee-isolated" ];
      description = "organizations treated as own-fleet for status summaries, mesh matrix, and tunnel-health alerts";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    ({
      assertions = [
        {
          assertion = cfg.divi.anycastPrefix == null || (cfg.divi.enable && cfg.bird.enable);
          message = "services.gravity.divi.anycastPrefix requires services.gravity.divi.enable and services.gravity.bird.enable.";
        }
        {
          assertion = cfg.divi.anycastPrefix == null || cfg.divi.anycastMetric != null;
          message = "services.gravity.divi.anycastMetric must be set explicitly when services.gravity.divi.anycastPrefix is configured.";
        }
        {
          assertion = !cfg.sync.enable || cfg.ipsec.enable;
          message = "services.gravity.sync.enable requires services.gravity.ipsec.enable.";
        }
        {
          assertion = !(cfg.sync.enable && cfg.sync.serveInGravity) || cfg.address != [ ];
          message = "services.gravity.sync.serveInGravity requires services.gravity.address to be set.";
        }
      ];

      environment.systemPackages = [ gravityCli ];

      boot.kernelModules = [
        "vrf"
        "tun" # tun for tayga
        "xfrm_user"
        "xfrm_interface"
        "esp4"
        "esp6"
      ];
      boot.kernel.sysctl =
        {
          "net.vrf.strict_mode" = 1;
          "net.ipv6.conf.default.forwarding" = 1;
          "net.ipv4.conf.default.forwarding" = 1;
          "net.ipv6.conf.all.forwarding" = 1;
          "net.ipv4.conf.all.forwarding" = 1;
          # https://www.kernel.org/doc/html/latest/networking/vrf.html#applications
          # established sockets will be created in the VRF based on the ingress interface
          # in case ingress traffic comes from inside the VRF targeting VRF external addresses
          # the connection would silently fail
          "net.ipv4.tcp_l3mdev_accept" = 0;
          "net.ipv4.udp_l3mdev_accept" = 0;
          "net.ipv4.raw_l3mdev_accept" = 0;
        }
        // lib.optionalAttrs (lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.19") {
          # RFC 5837: include incoming interface info in ICMP errors (for traceroute -e across gn* links)
          "net.ipv4.icmp_errors_extension_mask" = 1;
          "net.ipv6.icmp.errors_extension_mask" = 1;
        };

      systemd.services.gravity-rules = {
        path = with pkgs; [
          iproute2
          coreutils
        ];
        script = ''
          ip -4 ru del pref 0 || true
          ip -6 ru del pref 0 || true
        '';
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        after = [ "network-pre.target" ];
        before = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
      };

      systemd.network.enable = true;

      systemd.network.config.networkConfig = {
        ManageForeignRoutes = false;
        # https://github.com/systemd/systemd/pull/33853
        ManageForeignRoutingPolicyRules = false;
      };

      systemd.network.netdevs = {
        gravity = {
          netdevConfig = {
            Kind = "vrf";
            Name = "gravity";
          };
          vrfConfig = {
            Table = cfg.table + 0;
          };
        };
        stateful = {
          netdevConfig = {
            Kind = "vrf";
            Name = "stateful";
          };
          vrfConfig = {
            Table = cfg.table + 1;
          };
        };
        stateles = {
          netdevConfig = {
            Kind = "vrf";
            Name = "stateles";
          };
          vrfConfig = {
            Table = cfg.table + 2;
          };
        };
      };

      systemd.network.networks = {
        gravity = {
          name = config.systemd.network.netdevs.gravity.netdevConfig.Name;
          address = cfg.address;
          linkConfig = {
            RequiredForOnline = false;
            # Linux link group (IFLA_GROUP) tagging the `gravity` VRF master device
            # so nftables (`meta oifgroup 1`) can catch outer ESP packets looping
            # back into the overlay VRF. Distinct from `interfaceGroup = 17227`
            # on `charon-kernel`, which tags `gn*` XFRM tunnel interfaces.
            Group = 1;
          };
          # When systemd-networkd reconfigures or reloads gravity.network, it
          # drops the kernel-created `local` route (metric 0) in the VRF table
          # while keeping the mesh address, leaving only the kernel's metric 256
          # unicast route — breaking local delivery for inbound VRF packets.
          # Declare Type=local explicitly with Metric=50 (< 256; 0/unset becomes
          # 1024 in IPv6 netlink) so networkd owns and re-creates it on apply.
          routes =
            (map
              (a: {
                Destination = a;
                Type = "local";
                Metric = 50;
                Table = cfg.table;
              })
              cfg.address)
            ++ [
              {
                Destination = "2a0c:b641:69c::/48";
                Source = "2a0c:b641:69c::/48";
              }
              {
                Destination = "${cfg.srv6.prefix}0::1/60";
              }
            ];
          routingPolicyRules =
            lib.optionals (cfg.srv6.enable) [
              {
                Priority = 500;
                Family = "ipv6";
                Table = 100; # localsid
                From = "2a0c:b641:69c::/48";
                To = "${cfg.srv6.prefix}6::/64";
              }
            ]
            ++ [
              {
                Priority = 2000;
                Family = "both";
                L3MasterDevice = true;
                Type = "unreachable";
              }
              {
                Priority = 3000;
                Family = "both";
                Table = "local";
              }
            ];
        };
        stateful = {
          name = config.systemd.network.netdevs.stateful.netdevConfig.Name;
          linkConfig.RequiredForOnline = false;
        };
        stateles = {
          name = config.systemd.network.netdevs.stateles.netdevConfig.Name;
          linkConfig.RequiredForOnline = false;
        };
      };

      # Drop already-encrypted outer ESP packets (marked 0x1 by ranet endpoint
      # `fwmark` via XFRM `set_mark_out`) if an overlay/main route tries to send
      # them back into the `gravity` VRF (`oifgroup 1`). Prevents tunnel-in-tunnel
      # encapsulation loops across any interface in the VRF without hardcoding names.
      networking.nftables = {
        enable = true;
        tables.gravity-loop-prevention = {
          family = "inet";
          content = ''
            chain postrouting-filter {
              type filter hook postrouting priority filter; policy accept;
              meta mark & 0x00000001 != 0 meta oifgroup 1 counter drop
            }
          '';
        };
      };
    })
    (mkIf (cfg.config != null) {
      systemd.services.gravity = {
        path = with pkgs; [ ranet ];
        script = "ranet -c ${cfg.config} up";
        reload = "ranet -c ${cfg.config} up";
        preStop = "ranet -c ${cfg.config} down";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        unitConfig = {
          AssertFileNotEmpty = "/var/lib/gravity/registry.json";
        };
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
      };
    })
    (mkIf cfg.bird.enable {
      services.bird = {
        enable = true;
        package = lib.mkDefault (pkgs.callPackage "${inputs.nickcao-flakes}/pkgs/bird-babel-rtt/package.nix" { });
        config = ''
          ipv6 sadr table sadr6;
          protocol device {
            scan time 5;
          }
          ${optionalString cfg.bird.exit.enable ''
            ipv6 table stateles;
            ipv6 table stateful;

            protocol pipe stateles_pipe {
              table stateles;
              peer table master6;
              import all;
              export none;
            }

            protocol pipe stateful_pipe {
              table stateful;
              peer table master6;
              import all;
              export none;
            }

            protocol kernel stateles_kern {
              kernel table ${toString stateles};
              ipv6 {
                table stateles;
                import none;
                export all;
              };
            }

            protocol kernel stateful_kern {
              kernel table ${toString stateful};
              ipv6 {
                table stateful;
                import none;
                export all;
              };
            }

            protocol kernel {
              ipv6 {
                export where proto = "announce";
                import all;
              };
              learn;
            }
          ''}
          protocol kernel {
            kernel table ${toString cfg.table};
            ipv6 sadr {
              # Under RA_OPTIMAL, plat_anycast (static pref 200) beats learned Babel
              # routes (pref 130) in sadr6; excluding it here keeps local delivery on
              # systemd-networkd's `dev plat` route and stops Tokyo nodes from
              # re-advertising each other's lower anycast metric.
              export ${if hasAnycastPlat then ''where proto != "plat_anycast"'' else "all"};
              import none;
            };
          }
          protocol static {
            ipv6 sadr;
            route ${cfg.bird.prefix} from ::/0 unreachable;
            ${optionalString cfg.bird.exit.enable ''
              route 2a0c:b641:69c::/48 from ::/0 unreachable;
              route ::/0 from 2a0c:b641:69c::/48 via "stateles";
            ''}
          }
          ${optionalString hasAnycastPlat ''
            protocol static plat_anycast {
              ipv6 sadr;
              route ${cfg.divi.anycastPrefix} from ::/0 unreachable;
            }
          ''}
          protocol babel {
            vrf "gravity";
            ipv6 sadr {
              ${if hasAnycastPlat then ''
                export filter {
                  if proto = "plat_anycast" then {
                    babel_metric = ${toString cfg.divi.anycastMetric};
                    accept;
                  }
                  accept;
                };
              '' else ''
                export all;
              ''}
              import all;
            };
            randomize router id;
            interface "${cfg.bird.pattern}" {
              type tunnel;
              link quality etx;
              rxcost ${toString cfg.bird.rxcost};
              hello interval 20 s;
              rtt cost 1024;
              rtt max 1024 ms;
              rx buffer 2000;
            };
            interface "gn*" {
              type tunnel;
              link quality etx;
              rxcost ${toString cfg.bird.rxcost};
              hello interval 20 s;
              rtt cost 1024;
              rtt max 1024 ms;
              rx buffer 2000;
            };
          }

          ${optionalString cfg.bird.exit.enable ''
            protocol static announce {
              ipv6;
              route 2a0c:b641:69c::/48 via "gravity";
              route 2a0c:b641:690::/44 unreachable;
              route 2602:feda:bc0::/44 unreachable;
            }
            include "${config.sops.secrets.bgp_passwd.path}";
            protocol bgp vultr {
              ipv6 {
                import none;
                export where proto = "announce";
              };
              local as 209297;
              graceful restart on;
              multihop 2;
              neighbor 2001:19f0:ffff::1 as 64515;
              password BGP_PASSWD;
            }
          ''}
        '';
      };
      # BIRD's Babel emits a wildcard retraction plus a 10 ms Hello on
      # graceful shutdown (`birdc down`). Those updates travel over `gn*`,
      # so bird must stop before the units that own the links do. Start
      # order is reversed on stop, hence `after` here. Without it systemd
      # runs the shutdown stop jobs in parallel and charon-kernel can
      # delete `gn*` first, leaving peers to fall back to Babel timers.
      # `systemd-networkd` is ordered too so the VRF (and the .device
      # unit the tunnel services BindsTo) outlives bird.
      systemd.services.bird.after =
        [ "systemd-networkd.service" ]
        ++ lib.optionals cfg.ipsec.enable [
          "charon-kernel.service"
          "gravity-ipsec.service"
        ];
    })
    (mkIf cfg.bird.exit.enable {
      sops.secrets.bgp_passwd = {
        sopsFile = ./secrets.yaml;
        owner = config.systemd.services.bird.serviceConfig.User;
        reloadUnits = [ "bird.service" ];
      };
      services.bird.checkConfig = false;
    })
    (mkIf cfg.divi.enable (
      let
        # 1380 = charon-kernel.mtu (1400) - 20B IPv4->IPv6 SIIT delta (TCP MSS stays clamped at 1200).
        tunMtu = "1380";
        tunNames = [
          "nat64"
          "divi"
        ] ++ lib.optional hasAnycastPlat "plat";
        boundaryIfaces = tunNames ++ [ cfg.divi.oif ];
        boundaryIfaceSet = lib.concatMapStringsSep ", " (n: "\"${n}\"") boundaryIfaces;
        srv6Guard = lib.optionalString cfg.srv6.enable "ip6 daddr != ${cfg.srv6.prefix}6::/64 ";
        ip6NotrackRule = lib.optionalString cfg.ipsec.enable ''
          # Skip IPv6 conntrack for overlay ingress (attached only by the NAT66
          # chain below). Excludes SRv6 localsids for End.DT6/stateful NAT66.
          # Local mesh services on gravity are also untracked — exclude them
          # before adding any ct-state firewall rules.
          chain prerouting {
            type filter hook prerouting priority raw; policy accept;
            meta iifgroup ${toString config.services.charon-kernel.interfaceGroup} ${srv6Guard}notrack
          }
        '';
        mkTaygaService = name: {
          overrideStrategy = "asDropin";
          after = [ "sys-subsystem-net-devices-${name}.device" ];
          bindsTo = [ "sys-subsystem-net-devices-${name}.device" ];
          wantedBy = [ "multi-user.target" ];
          restartTriggers = [ config.environment.etc."tayga/${name}.conf".source ];
          serviceConfig = {
            User = config.users.users.${name}.name;
            Restart = "on-failure";
            RestartSec = 5;
            # Clear upstream StateDirectory=tayga so distinct users don't fight over /var/lib/tayga.
            StateDirectory = [
              ""
              "tayga/%i"
            ];
          };
        };
      in
      {
        users.users = lib.genAttrs tunNames (name: {
          isSystemUser = true;
          group = config.users.groups.${name}.name;
        });
        users.groups = lib.genAttrs tunNames (_: { });

        systemd.network.netdevs = lib.genAttrs tunNames (name: {
          netdevConfig = {
            Name = name;
            Kind = "tun";
          };
          tunConfig = {
            User = config.users.users.${name}.name;
            # tayga 0.9.6 opens TUN without IFF_NO_PI and expects struct tun_pi.
            PacketInfo = true;
          };
        });

        systemd.network.links = lib.listToAttrs (
          map
            (name: {
              name = "10-${name}";
              value = {
                matchConfig.OriginalName = name;
                linkConfig.TransmitQueueLength = 2048;
              };
            })
            tunNames
        );

        systemd.network.networks = {
          nat64 = {
            name = "nat64";
            routes = [
              {
                Destination = "64:ff9b::/96";
                Table = stateful;
              }
              { Destination = "10.201.0.0/16"; }
            ];
            networkConfig.LinkLocalAddressing = false;
            linkConfig = {
              RequiredForOnline = false;
              MTUBytes = tunMtu;
            };
          };

          divi = {
            name = "divi";
            linkConfig = {
              MTUBytes = tunMtu;
              RequiredForOnline = false;
            };
            routes = [
              {
                Destination = cfg.divi.prefix;
                Table = cfg.table;
              }
              { Destination = cfg.divi.dynamic-pool; }
            ];
            networkConfig.LinkLocalAddressing = false;
          };
        } // lib.optionalAttrs hasAnycastPlat {
          plat = {
            name = "plat";
            linkConfig = {
              MTUBytes = tunMtu;
              RequiredForOnline = false;
            };
            routes = [
              {
                Destination = cfg.divi.anycastPrefix;
                Table = cfg.table;
              }
              { Destination = cfg.divi.anycastDynamicPool; }
            ];
            networkConfig.LinkLocalAddressing = false;
          };
        };

        systemd.packages = [ pkgs.tayga ];

        systemd.services = {
          "tayga@nat64" = mkTaygaService "nat64";
          "tayga@divi" = mkTaygaService "divi";
        } // lib.optionalAttrs hasAnycastPlat {
          "tayga@plat" = mkTaygaService "plat";
        };

        environment.etc = {
          "tayga/nat64.conf".text = ''
            tun-device nat64
            ipv4-addr 10.201.0.1
            ipv6-addr fc00::
            prefix 64:ff9b::/96
            dynamic-pool 10.201.0.0/16
          '';

          "tayga/divi.conf".text = ''
            tun-device divi
            ipv4-addr 10.200.0.1
            prefix ${cfg.divi.prefix}
            dynamic-pool ${cfg.divi.dynamic-pool}
          '';
        } // lib.optionalAttrs hasAnycastPlat {
          "tayga/plat.conf".text = ''
            tun-device plat
            ipv4-addr ${cfg.divi.anycastIpv4Addr}
            prefix ${cfg.divi.anycastPrefix}
            dynamic-pool ${cfg.divi.anycastDynamicPool}
          '';
        };

        # Preload nft_ct for `notrack` on hosts with security.lockKernelModules = true (tyo2, nium0).
        boot.kernelModules = lib.optional cfg.ipsec.enable "nft_ct";

        networking.nftables = {
          enable = true;
          tables = {
            filter4 = {
              name = "filter";
              family = "inet";
              content = ''
                chain forward {
                  type filter hook forward priority 0;
                  iifname { ${boundaryIfaceSet} } tcp flags & (syn | rst) == syn tcp option maxseg size 1201-65535 tcp option maxseg size set 1200
                  oifname { ${boundaryIfaceSet} } tcp flags & (syn | rst) == syn tcp option maxseg size 1201-65535 tcp option maxseg size set 1200
                }
              '';
            };
            filter6 = {
              name = "filter";
              family = "ip6";
              content = ''
                ${ip6NotrackRule}chain postrouting {
                  type nat hook postrouting priority 100;
                  iifname "stateful" oifname "${cfg.divi.oif}" masquerade
                }
                chain forward {
                  type filter hook forward priority 0;
                  oifname ${if hasAnycastPlat then ''{ "divi", "plat" }'' else ''"divi"''} ip6 saddr != { ${lib.concatStringsSep ", " cfg.divi.allow} } reject
                }
              '';
            };
            nat = {
              family = "ip";
              content = ''
                chain postrouting {
                  type nat hook postrouting priority 100;
                  oifname "${cfg.divi.oif}" masquerade
                }
              '';
            };
          };
        };
      }
    ))
    (mkIf cfg.reload.enable {
      sops.secrets.gravity_registry.sopsFile = ./secrets.yaml;
      systemd.tmpfiles.rules = [ "d /var/lib/gravity 0755 root root - -" ];
      systemd.services.gravity-registry = {
        path = with pkgs; [
          curl
          jq
          coreutils
        ];
        script = ''
          set -euo pipefail
          curl --fail --retry 3 --retry-connrefused \
            -H @${config.sops.secrets.gravity_registry.path} \
            https://raw.githubusercontent.com/tuna/gravity/artifacts/artifacts/registry.json \
            --output /var/lib/gravity/registry.json.new
          mv /var/lib/gravity/registry.json.new /var/lib/gravity/registry.json
          ${lib.optionalString (cfg.config != null) ''
            /run/current-system/systemd/bin/systemctl reload-or-restart --no-block gravity || true
          ''}
          ${lib.optionalString cfg.ipsec.enable ''
            /run/current-system/systemd/bin/systemctl reload-or-restart --no-block gravity-ipsec || true
          ''}
          ${lib.optionalString cfg.sync.enable ''
            /run/current-system/systemd/bin/systemctl start --no-block gravity-sync-auth.service || true
            /run/current-system/systemd/bin/systemctl start --no-block gravity-sync.service || true
          ''}
        '';
        after = [ "network-online.target" "sops-install-secrets.service" ];
        wants = [ "network-online.target" "sops-install-secrets.service" ];
        serviceConfig.Type = "oneshot";
      };
      systemd.timers.gravity-registry = {
        timerConfig = {
          OnBootSec = "0";
          OnCalendar = "*:0/15";
        };
        wantedBy = [ "timers.target" ];
      };
    })
    (mkIf cfg.blackholeCheck.enable {
      systemd.services.gravity-blackhole-check = {
        path =
          with pkgs;
          [
            config.services.bird.package
            iproute2
            iputils
            gawk
            coreutils
            curl
          ]
          ++ lib.optional cfg.ipsec.enable config.services.strongswan-swanctl.package;
        script = ''
          exec ${pkgs.runtimeShell} ${./check-blackhole.sh} \
            ${lib.optionalString cfg.blackholeCheck.allLinks "--all-links"} \
            ${lib.optionalString (cfg.blackholeCheck.ntfyUrlFile != null) "--ntfy-url-file ${lib.escapeShellArg (toString cfg.blackholeCheck.ntfyUrlFile)}"}
        '';
        unitConfig.ConditionPathExists = "/sys/class/net/gravity";
        after =
          [
            "network-online.target"
            "bird.service"
            "sys-subsystem-net-devices-gravity.device"
          ]
          ++ lib.optional cfg.ipsec.enable "gravity-ipsec.service"
          ++ lib.optional (cfg.blackholeCheck.ntfyUrlFile != null) "sops-install-secrets.service";
        wants =
          [
            "network-online.target"
            "bird.service"
          ]
          ++ lib.optional (cfg.blackholeCheck.ntfyUrlFile != null) "sops-install-secrets.service";
        serviceConfig.Type = "oneshot";
      };
      systemd.timers.gravity-blackhole-check = {
        timerConfig = {
          OnCalendar = cfg.blackholeCheck.interval;
          OnBootSec = "5m";
          RandomizedDelaySec = "1m";
        };
        wantedBy = [ "timers.target" ];
      };
    })
    (mkIf cfg.srv6.enable {
      environment.etc."iproute2/rt_tables.d/gravity.conf" = {
        mode = "0644";
        text = ''
          100 localsid
          ${toString stateles} stateles
          ${toString stateful} stateful
        '';
      };
      # Bind to the gravity VRF device unit so this service only starts once
      # `dev gravity` actually exists in /sys/class/net/. network-online.target
      # alone is unreliable — on hosts with initrd networking (e.g. tyo2's
      # keywa-pin) it can fire before systemd-networkd creates the VRFs.
      # BindsTo (vs plain After) also tears the routes down if gravity disappears.
      systemd.services.gravity-srv6 = {
        path = with pkgs; [ iproute2 ];
        serviceConfig =
          let
            routes = [
              "blackhole default table localsid"
              "${cfg.srv6.prefix}6::1 encap seg6local action End.DT6 vrftable stateles dev gravity table localsid"
              "${cfg.srv6.prefix}6::2 encap seg6local action End                       dev gravity table localsid"
              "${cfg.srv6.prefix}6::3 encap seg6local action End.DT6 vrftable stateful dev gravity table localsid"
            ];
          in
          {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = builtins.map (route: "${pkgs.iproute2}/bin/ip -6 r a ${route}") routes;
            ExecStop = builtins.map (route: "${pkgs.iproute2}/bin/ip -6 r d ${route}") routes;
          };
        after = [
          "network-online.target"
          "sys-subsystem-net-devices-gravity.device"
        ];
        wants = [ "network-online.target" ];
        bindsTo = [ "sys-subsystem-net-devices-gravity.device" ];
        wantedBy = [ "multi-user.target" ];
      };
    })
    (mkIf cfg.sync.enable {
      environment.systemPackages = [ gravitySyncCli ];

      users.users.gravity = {
        isSystemUser = true;
        group = config.users.groups.gravity.name;
        shell = pkgs.runtimeShell;
        home = "/run/gravity";
      };
      users.groups.gravity = { };

      systemd.tmpfiles.rules = [
        "d /run/gravity 0755 root root - -"
        "L+ /run/gravity/registry.json - - - - /var/lib/gravity/registry.json"
      ];

      # Serve registry/registry-dynamic/endpoints-dynamic over SSH using registry.json Ed25519 keys.
      # Keep pre-auth limits conservative for 419 MiB Aliyun hosts (tyo3-tyo6).
      services.openssh.settings = {
        MaxStartups = lib.mkDefault "5:20:40";
        PerSourceMaxStartups = lib.mkDefault 2;
        PerSourceNetBlockSize = lib.mkDefault "32:128";
        LoginGraceTime = lib.mkDefault 10;
        MaxAuthTries = lib.mkDefault 2;
      };
      services.openssh.extraConfig = lib.mkAfter ''
        Match User gravity
          AuthorizedKeysFile /run/gravity/authorized_keys
          ForceCommand ${gravitySyncCli}/bin/gravity-sync serve
          AllowTcpForwarding no
          AllowAgentForwarding no
          AllowStreamLocalForwarding no
          X11Forwarding no
          PermitTTY no
          MaxSessions 1
          ClientAliveInterval 10
          ClientAliveCountMax 1
      '';

      systemd.services.gravity-sync-auth = {
        description = "Generate gravity SSH authorized_keys from registry.json";
        unitConfig.AssertFileNotEmpty = "/var/lib/gravity/registry.json";
        after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${gravitySyncCli}/bin/gravity-sync auth";
        };
      };

      systemd.services.gravity-sync = {
        description = "Observe dynamic (unaddressed) ESTABLISHED endpoints and cross-check registry-dynamic.json";
        unitConfig.AssertFileNotEmpty = "/var/lib/gravity/registry.json";
        after = [
          "network-online.target"
          "systemd-tmpfiles-setup.service"
          "sops-install-secrets.service"
          "strongswan-swanctl.service"
        ];
        wants = [
          "network-online.target"
          "sops-install-secrets.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "gravity-sync-run" ''
            set -euo pipefail
            ${gravitySyncCli}/bin/gravity-sync endpoints-dynamic || true
            ${gravitySyncCli}/bin/gravity-sync merge
          '';
        };
      };

      systemd.timers.gravity-sync = {
        timerConfig = {
          OnCalendar = cfg.sync.interval;
          OnBootSec = "45s";
          RandomizedDelaySec = "30s";
          AccuracySec = "5s";
        };
        wantedBy = [ "timers.target" ];
      };
    })
    (mkIf (cfg.sync.enable && cfg.sync.serveInGravity) {
      # Dedicated minimal sshd bound to the gravity VRF so overlay peers can
      # fetch registry/registry-dynamic/endpoints-dynamic with real source IPs
      # (unlike socket-proxyd) and without exposing root SSH on the mesh.
      systemd.services.gravity-sync-sshd = {
        description = "Gravity-only SSH server inside the gravity VRF";
        after = [
          "network-online.target"
          "sys-subsystem-net-devices-gravity.device"
          "systemd-tmpfiles-setup.service"
        ];
        wants = [ "network-online.target" ];
        bindsTo = [ "sys-subsystem-net-devices-gravity.device" ];
        wantedBy = [ "multi-user.target" ];
        restartTriggers = [ gravitySshdConfig ];
        serviceConfig = {
          BindNetworkInterface = "gravity";
          ExecStartPre = "${config.services.openssh.package}/bin/sshd -t -f ${gravitySshdConfig}";
          ExecStart = "${config.services.openssh.package}/bin/sshd -D -e -f ${gravitySshdConfig}";
          ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    })
    (mkIf cfg.ipsec.enable {
      sops.secrets.ipsec.sopsFile = ./secrets.yaml;
      environment.etc."ranet/config.json".source = (pkgs.formats.json { }).generate "config.json" {
        organization = cfg.ipsec.organization;
        common_name = cfg.ipsec.commonName;
        proposals = {
          ike = cfg.ipsec.proposals.ike;
          esp = cfg.ipsec.proposals.esp;
        };
        endpoints = builtins.map
          (ep: {
            serial_number = ep.serialNumber;
            address_family = ep.addressFamily;
            address = ep.address;
            port = cfg.ipsec.port;
            # Sets XFRM `set_mark_out` (`XFRMA_SET_MARK`) on outbound SAs so
            # encapsulated outer packets carry mark bit 0x1 and are dropped by
            # `gravity-loop-prevention` if routed back into `gravity` (Group = 1).
            fwmark = "0x00000001/0x00000001";
          })
          cfg.ipsec.endpoints;
      };
      services.charon-kernel = {
        enable = true;
        mtu = 1400;
        masterDevice = "gravity";
        interfaceNamePrefix = "gn";
        # Linux link group (IFLA_GROUP) reserved as charon-kernel-daemon's
        # ownership tag so it only reconciles/deletes its own gn* XFRM links
        # and leaves foreign interfaces (eth0, gravity, divi, nat64) untouched.
        interfaceGroup = 17227;
      };
      systemd.services.charon-kernel = {
        after = [ "sys-subsystem-net-devices-gravity.device" ];
        bindsTo = [ "sys-subsystem-net-devices-gravity.device" ];
      };
      systemd.services.gravity-ipsec =
        let
          ranetCmd = regFile: "ranet --vici /run/strongswan/charon.vici -c /etc/ranet/config.json -r ${regFile} -k ${config.sops.secrets.ipsec.path}";
          selectReg = ''
            REG="/var/lib/gravity/registry.json"
            ${lib.optionalString (cfg.sync.enable && cfg.sync.applyToIpsec) ''
              if [ -s /run/gravity/registry-dynamic.json ] && [ /run/gravity/registry-dynamic.json -nt /var/lib/gravity/registry.json ]; then
                REG="/run/gravity/registry-dynamic.json"
              fi
            ''}
          '';
        in
        {
          path = [
            inputs.ranet-ipsec.packages.${pkgs.stdenv.hostPlatform.system}.default
            pkgs.iproute2
            config.services.strongswan-swanctl.package
            pkgs.gawk
            pkgs.coreutils
          ];
          script = ''
            ${selectReg}
            ${ranetCmd "\"$REG\""} up
          '';
          reload = ''
            ${selectReg}
            ${ranetCmd "\"$REG\""} up
            pruned="$(${pkgs.runtimeShell} ${./prune-stale-sas.sh} || true)"
            if [ -n "$pruned" ]; then
              printf '%s\n' "$pruned"
              ${ranetCmd "\"$REG\""} up
            fi
          '';
          preStop = ''
            ${selectReg}
            ${ranetCmd "\"$REG\""} down
          '';
          serviceConfig = {
            Type = "oneshot";
            Restart = "on-failure";
            RestartSec = 10;
            RemainAfterExit = true;
          };
          unitConfig = {
            AssertFileNotEmpty = "/var/lib/gravity/registry.json";
          };
          bindsTo = [
            "strongswan-swanctl.service"
            "sys-subsystem-net-devices-gravity.device"
          ];
          wants = [
            "network-online.target"
            "strongswan-swanctl.service"
            "sops-install-secrets.service"
          ];
          after = [
            "network-online.target"
            "strongswan-swanctl.service"
            "sops-install-secrets.service"
            "sys-subsystem-net-devices-gravity.device"
          ];
          wantedBy = [ "multi-user.target" ];
          reloadTriggers = [ config.environment.etc."ranet/config.json".source ];
        };
      services.strongswan-swanctl = {
        enable = true;
        strongswan.extraConfig = ''
          charon {
            ikesa_table_size = 32
            ikesa_table_segments = 4
            reuse_ikesa = no
            interfaces_use = ${lib.strings.concatStringsSep "," cfg.ipsec.interfaces}
            port = 0
            port_nat_t = ${toString cfg.ipsec.port}
            retransmit_timeout = 30
            retransmit_base = 1
            load_modular = yes
            plugins {
              include ${config.services.strongswan-swanctl.package}/share/strongswan/templates/config/plugins/*.conf
              socket-default {
                set_source = yes
                set_sourceif = yes
              }
              dhcp {
                load = no
              }
              kernel-netlink {
                load = no
              }
              kernel-rust {
                load = yes
              }
            }
          }
          charon-systemd {
            journal {
              default = -1
              ike = 0
            }
          }
        '';
      };
    })
  ]);
}
