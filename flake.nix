{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-utils.url = "github:numtide/flake-utils";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ranet-ipsec = {
      url = "github:NickCao/ranet";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    colmena = {
      url = "github:nix-community/colmena/v0.5.0";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
    };
    strongswan-kernel-rust = {
      url = "github:NickCao/strongswan-kernel-rust";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nickcao-flakes = {
      url = "github:NickCao/flakes";
      flake = false;
    };
    telegram-user-tracker = {
      url = "github:Gowee/telegram-user-tracker/primary";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
  };

  outputs = inputs@{ self, nixpkgs, flake-utils, disko, sops-nix, colmena, impermanence, ... }:
    let
      # Single source of truth for the deployment domain. Used by:
      #   - Colmena targetHost
      #   - Each host's networking.domain (via specialArgs)
      #   - Cross-service URLs (keywa, hysteria, etc.)
      infraDomain = "rua.st";

      hostNames = [ "nah0" "nah1" "tyo2" "nium0" "tyo3" "tyo4" "tyo5" "tyo6" "pi0" /* "fra0" "bud0" "svr1" */ ];
      luksHosts = [ "tyo2" /* "fra0" */ ];

      # ── Colmena 0.5 hive (colmenaHive = colmena.lib.makeHive { ... }) ─────
      # `deployment.keys.<name>.destDir` derives from each host's
      # `sops.age.keyFile` parent directory so the contract between Colmena
      # upload path and sops-nix read path is a single source of truth
      # (the keyFile option in the host's configuration.nix).
      #
      # The self-reference `self.colmenaHive.nodes.${name}.config.sops.age.keyFile`
      # resolves via Nix lazy evaluation + memoization: destDir forces only the
      # keyFile option (set in static config.nix), not the full deployment block.
      # This is safe, tested, and avoids duplicating the keyFile path.
      colmenaHive = inputs.colmena.lib.makeHive (
        {
          meta = {
            nixpkgs = import nixpkgs {
              system = "x86_64-linux";
            };
            nodeNixpkgs = {
              pi0 = import nixpkgs {
                system = "aarch64-linux";
              };
            };
            specialArgs = {
              inherit inputs;
              inherit self;
              inherit infraDomain;
            };
          };
        } // nixpkgs.lib.genAttrs hostNames (name: { ... }: {
          deployment =
            {
              targetHost = nixpkgs.lib.mkDefault "${name}.${infraDomain}";
              keys."sops.key" = {
                keyCommand = [ "sh" "-c" "cat $HOME/.config/sops/age/${name}-key.txt || cat $HOME/.config/sops/age/keys.txt" ];
                destDir = builtins.dirOf self.colmenaHive.nodes.${name}.config.sops.age.keyFile;
                uploadAt = "pre-activation";
              };
            };
          imports = [ ./hosts/${name} ];
        })
      );
    in
    flake-utils.lib.eachDefaultSystem
      (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          build-image = pkgName: name:
            let
              hostConfig = self.colmenaHive.nodes.${name}.config;
              hasKeywa = hostConfig.keywa-pin.enable or false;
              secretId = hostConfig.keywa-pin.secretId or "";
              sopsKeyDest = hostConfig.sops.age.keyFile or "/persist/var/lib/sops.key";
            in
            pkgs.writeShellScriptBin pkgName ''
              set -euo pipefail
              HOST="${name}"

              DISK_ARGS=()

              ${nixpkgs.lib.optionalString hasKeywa ''
              KEY_FILE="''${TMPDIR:-/tmp}/$HOST-luks-key"
              cleanup() { ${pkgs.coreutils}/bin/rm -f "$KEY_FILE"; }
              trap cleanup EXIT
              echo "==> Fetching LUKS key from keywa (Telegram approval)..."
              ${pkgs.curl}/bin/curl -4 -fsS --max-time 900 \
                "https://keywa.rua.st/secret/${secretId}?timeout=901" \
                | ${pkgs.coreutils}/bin/base64 -d > "$KEY_FILE"
              ${pkgs.coreutils}/bin/chmod 600 "$KEY_FILE"
              DISK_ARGS+=(--pre-format-files "$KEY_FILE" /tmp/luks-key)
              ''}

              SOPS_KEY="''${SOPS_KEY:-$HOME/.config/sops/age/$HOST-key.txt}"
              if [ -f "$SOPS_KEY" ]; then
                DISK_ARGS+=(--post-format-files "$SOPS_KEY" "${sopsKeyDest}")
                echo "==> Baking sops.key from $SOPS_KEY -> ${sopsKeyDest}"
              fi

              echo "==> Building disko image script..."
              DISKO_SCRIPT="$(nix build --no-link --print-out-paths \
                .#nixosConfigurations.$HOST.config.system.build.diskoImagesScript)"

              echo "==> Building disk image for $HOST..."
              "$DISKO_SCRIPT" "''${DISK_ARGS[@]}"
              echo "==> Done: $PWD/main.raw"
            '';

          gravityHosts = builtins.filter
            (name: self.colmenaHive.nodes.${name}.config.services.gravity.enable or false)
            hostNames;

          gravityOwnOrgs = nixpkgs.lib.unique (builtins.concatLists (map
            (name:
              let g = self.colmenaHive.nodes.${name}.config.services.gravity;
              in nixpkgs.lib.optional g.ipsec.enable g.ipsec.organization ++ (g.ownOrgs or [ ]))
            gravityHosts));

          gravityAssets = pkgs.linkFarm "gravity-fleet-assets" (
            [
              {
                name = "gravity.sh";
                path = ./modules/gravity/gravity.sh;
              }
            ]
            ++ (map
              (name: {
                name = "hosts/${name}.env";
                path = pkgs.writeText "${name}.env" (import ./modules/gravity/env.nix {
                  inherit (nixpkgs) lib;
                  config = self.colmenaHive.nodes.${name}.config;
                });
              })
              gravityHosts)
          );

          cachixDeployHosts = builtins.filter
            (name: self.colmenaHive.nodes.${name}.config.services.cachix-agent.enable or false)
            hostNames;

          deployAliyun = pkgs.writeShellApplication {
            name = "deploy-aliyun";
            runtimeInputs = [
              pkgs.cachix
              pkgs.jq
              pkgs.git
              pkgs.coreutils
            ];
            text = ''
              export CACHIX_DEPLOY_HOSTS=${nixpkgs.lib.escapeShellArg (builtins.concatStringsSep " " cachixDeployHosts)}

              ${builtins.readFile ./modules/cachix-agent/deploy-aliyun.sh}
            '';
          };

          gravityFleet = pkgs.writeShellApplication {
            name = "gravity";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.jq
              pkgs.openssh
            ];
            text = ''
              export GRAVITY_FLEET_HOSTS=${nixpkgs.lib.escapeShellArg (builtins.concatStringsSep " " gravityHosts)}
              export GRAVITY_OWN_ORGS=${nixpkgs.lib.escapeShellArg (builtins.concatStringsSep " " gravityOwnOrgs)}
              export GRAVITY_INFRA_DOMAIN=${nixpkgs.lib.escapeShellArg infraDomain}
              export GRAVITY_FLEET_ASSETS=${gravityAssets}

              ${builtins.readFile ./modules/gravity/gravity-fleet.sh}
            '';
          };
        in
        {
          packages =
            (nixpkgs.lib.listToAttrs (
              (map
                (name: {
                  name = "build-${name}-image";
                  value = build-image "build-${name}-image" name;
                })
                hostNames)
              ++ (map
                (name: {
                  name = "build-luks-${name}-image";
                  value = build-image "build-luks-${name}-image" name;
                })
                luksHosts)
            ))
            // {
              gravity = gravityFleet;
              deploy-aliyun = deployAliyun;
            };
        }
      ) // {
      colmenaHive = colmenaHive;
      nixosModules = import ./modules;
      nixosConfigurations = self.colmenaHive.nodes;
    };
}
