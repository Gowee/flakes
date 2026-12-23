{ lib, ... }:

{
  networking.hostName = "tyo4";
  system.stateVersion = "26.11";

  sops.defaultSopsFile = ./secrets.yaml;
  sops.secrets.ipsec = lib.mkForce {
    sopsFile = ./secrets.yaml;
  };

  services.gravity = {
    divi = {
      prefix = "2a0c:b641:69c:fb94:0:4::/96";
      anycastMetric = 256;
    };
    srv6.prefix = "2a0c:b641:69c:fb9";
    address = [ "2a0c:b641:69c:fb90::1/128" ];
    bird.prefix = "2a0c:b641:69c:fb90::/60";
  };
}
