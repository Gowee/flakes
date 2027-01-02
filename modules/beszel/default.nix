{ config, lib, pkgs, ... }:
let
  # pkgs.beszel bundles beszel-hub + embedded webui (~36 MiB) and fetchsmartctl (~6.2 MiB);
  # extract only the ~11 MiB agent binary so agent-only nodes avoid carrying the hub.
  beszelAgent = pkgs.runCommand "beszel-agent-${pkgs.beszel.version}" { } ''
    install -Dm755 ${pkgs.beszel}/bin/beszel-agent "$out/bin/beszel-agent"
  '';
in
{
  sops.secrets.beszel_agent_env = {
    sopsFile = ./secrets.yaml;
    restartUnits = [ "beszel-agent.service" ];
  };

  services.beszel.agent = {
    enable = true;
    package = beszelAgent;
    environmentFile = config.sops.secrets.beszel_agent_env.path;
    environment = {
      HUB_URL = "https://beszel.${config.networking.domain}";
      SYSTEM_NAME = config.networking.hostName;
      DISABLE_SSH = lib.mkDefault "true";
    };
  };

  systemd.services.beszel-agent = {
    after = [ "sops-install-secrets.service" ];
    wants = [ "sops-install-secrets.service" ];
  };
}
