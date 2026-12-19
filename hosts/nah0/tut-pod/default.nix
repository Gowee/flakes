{ config, inputs, ... }:
{
  imports = [
    inputs.telegram-user-tracker.nixosModules.default
  ];

  sops.secrets.tut-env = {
    sopsFile = ./secrets.yaml;
    owner = "tut";
    mode = "0440";
    restartUnits = [ "telegram-user-tracker.service" ];
  };

  services.telegram-user-tracker = {
    enable = true;
    environmentFile = config.sops.secrets.tut-env.path;
  };
}
