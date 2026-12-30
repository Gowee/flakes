{ config, lib, ... }:
{
  sops.secrets.cachix_agent_env = {
    sopsFile = ./secrets.yaml;
    restartUnits = [ "cachix-agent.service" ];
  };

  services.cachix-agent = {
    enable = true;
    credentialsFile = config.sops.secrets.cachix_agent_env.path;
  };

  systemd.services.cachix-agent =
    lib.optionalAttrs config.sops.useSystemdActivation {
      after = [ "sops-install-secrets.service" ];
      wants = [ "sops-install-secrets.service" ];
    };
}
