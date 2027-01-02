{ pkgs, lib, config, ... }:
let cfg = config.services.gateway; in
with lib;
{
  options = {
    services.gateway = {
      enable = mkEnableOption "traefik api gateway";
    };
  };
  config = mkIf cfg.enable
    {
      sops.secrets.victorialogs_ingest_users = {
        sopsFile = ./secrets.yaml;
        owner = "traefik";
        group = "traefik";
        mode = "0440";
        restartUnits = [ "traefik.service" ];
      };

      sops.secrets.victorialogs_ui_users = {
        sopsFile = ./secrets.yaml;
        owner = "traefik";
        group = "traefik";
        mode = "0440";
        restartUnits = [ "traefik.service" ];
      };

      systemd.services.traefik = {
        after = [ "sops-install-secrets.service" ];
        wants = [ "sops-install-secrets.service" ];
      };

      services.traefik = {
        enable = true;
        staticConfigOptions = {
          entryPoints = {
            http = {
              address = ":80";
              http.redirections.entryPoint = {
                to = "https";
                scheme = "https";
                permanent = false;
              };
            };
            https = {
              address = ":443";
              http.tls.certResolver = "le";
              http3 = { };
            };
            ircs = {
              address = ":6697";
            };
          };
          certificatesResolvers.le.acme = {
            email = "whygowe@gmail.com";
            storage = config.services.traefik.dataDir + "/acme.json";
            keyType = "EC256";
            httpChallenge.entryPoint = "http";
          };
          # ping = {
          #   manualRouting = true;
          # };
          # metrics = {
          #   prometheus = {
          #     addRoutersLabels = true;
          #     manualRouting = true;
          #   };
          # };
        };
        dynamicConfigOptions = {
          tls.options.default = {
            minVersion = "VersionTLS13";
            sniStrict = false;
          };
          http = {
            middlewares = {
              vl-ingest-auth = {
                basicAuth = {
                  usersFile = config.sops.secrets.victorialogs_ingest_users.path;
                };
              };
              vl-ui-auth = {
                basicAuth = {
                  usersFile = config.sops.secrets.victorialogs_ui_users.path;
                };
              };
              vl-ratelimit = {
                rateLimit = {
                  average = 20;
                  burst = 60;
                };
              };
              vl-ingest-limit = {
                buffering = {
                  maxRequestBodyBytes = 2097152;
                };
              };
              vl-root-redirect = {
                redirectRegex = {
                  regex = "^(https?://[^/]+)/?$";
                  replacement = "\${1}/select/vmui/";
                  permanent = false;
                };
              };
            };
            routers = {
              beszel = {
                rule = "Host(`beszel.${config.networking.domain}`)";
                entryPoints = [ "https" ];
                service = "beszel";
              };
              vl-ingest = {
                rule = "Host(`tally.${config.networking.domain}`) && Path(`/insert/jsonline`) && Method(`POST`)";
                entryPoints = [ "https" ];
                middlewares = [ "vl-ingest-auth" "vl-ratelimit" "vl-ingest-limit" ];
                service = "victorialogs";
              };
              vl-ui-root = {
                rule = "Host(`tally.${config.networking.domain}`) && Path(`/`)";
                entryPoints = [ "https" ];
                middlewares = [ "vl-ui-auth" "vl-ratelimit" "vl-root-redirect" ];
                service = "victorialogs";
              };
              vl-ui = {
                rule = "Host(`tally.${config.networking.domain}`) && PathPrefix(`/select/`)";
                entryPoints = [ "https" ];
                middlewares = [ "vl-ui-auth" "vl-ratelimit" ];
                service = "victorialogs";
              };
              soju-ws = {
                rule = "Host(`velvet.${config.networking.domain}`) && Path(`/socket`)";
                entryPoints = [ "https" ];
                service = "soju-ws";
              };
              gamja = {
                rule = "Host(`velvet.${config.networking.domain}`)";
                entryPoints = [ "https" ];
                service = "gamja";
              };
            };
            services = {
              beszel = {
                loadBalancer = {
                  servers = [
                    { url = "http://${config.services.beszel.hub.host}:${toString config.services.beszel.hub.port}"; }
                  ];
                };
              };
              victorialogs = {
                loadBalancer = {
                  servers = [
                    { url = "http://127.0.0.1:9428"; }
                  ];
                };
              };
              soju-ws = {
                loadBalancer = {
                  servers = [
                    { url = "http://127.0.0.1:6680"; }
                  ];
                };
              };
              gamja = {
                loadBalancer = {
                  servers = [
                    { url = "http://127.0.0.1:6681"; }
                  ];
                };
              };
            };
          };
          tcp = {
            routers = {
              soju-tls-nah0 = {
                rule = "HostSNI(`nah0.${config.networking.domain}`)";
                entryPoints = [ "ircs" ];
                tls.certResolver = "le";
                service = "soju-tls";
              };
              soju-tls-velvet = {
                rule = "HostSNI(`velvet.${config.networking.domain}`)";
                entryPoints = [ "ircs" ];
                tls.certResolver = "le";
                service = "soju-tls";
              };
            };
            services = {
              soju-tls = {
                loadBalancer = {
                  servers = [
                    { address = "127.0.0.1:6667"; }
                  ];
                };
              };
            };
          };
        };
      };
    };
}
