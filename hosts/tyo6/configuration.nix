{ lib, ... }:

{
  networking.hostName = "tyo6";
  system.stateVersion = "26.11";

  sops.defaultSopsFile = ./secrets.yaml;
  sops.secrets.ipsec = lib.mkForce {
    sopsFile = ./secrets.yaml;
  };

  services.gravity = {
    divi = {
      prefix = "2a0c:b641:69c:fbb4:0:4::/96";
      anycastMetric = 768;
    };
    srv6.prefix = "2a0c:b641:69c:fbb";
    address = [ "2a0c:b641:69c:fbb0::1/128" ];
    bird.prefix = "2a0c:b641:69c:fbb0::/60";
  };
}
