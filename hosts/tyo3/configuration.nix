{ lib, ... }:

{
  networking.hostName = "tyo3";
  system.stateVersion = "25.11";

  sops.defaultSopsFile = ./secrets.yaml;
  sops.secrets.ipsec = lib.mkForce {
    sopsFile = ./secrets.yaml;
  };

  services.gravity = {
    divi = {
      prefix = "2a0c:b641:69c:fb64:0:4::/96";
      anycastMetric = 0;
    };
    srv6.prefix = "2a0c:b641:69c:fb6";
    address = [ "2a0c:b641:69c:fb60::1/128" ];
    bird.prefix = "2a0c:b641:69c:fb60::/60";
  };
}
