{ lib, ... }:

{
  networking.hostName = "tyo5";
  system.stateVersion = "26.11";

  sops.defaultSopsFile = ./secrets.yaml;
  sops.secrets.ipsec = lib.mkForce {
    sopsFile = ./secrets.yaml;
  };

  services.gravity = {
    divi = {
      prefix = "2a0c:b641:69c:fba4:0:4::/96";
      anycastMetric = 512;
    };
    srv6.prefix = "2a0c:b641:69c:fba";
    address = [ "2a0c:b641:69c:fba0::1/128" ];
    bird.prefix = "2a0c:b641:69c:fba0::/60";
  };
}
