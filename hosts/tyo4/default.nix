{ modulesPath, specialArgs, ... }:
{
  imports = with specialArgs; [
    (modulesPath + "/profiles/minimal.nix")
    ./configuration.nix
    ./hardware-configuration.nix
    self.nixosModules.cachix
    self.nixosModules.hysteria2
    self.nixosModules.shadowsocks
    self.nixosModules.gravity
    self.nixosModules.common
    self.nixosModules.beszel
    self.nixosModules.traffic-cap
    self.nixosModules.nix-maintenance
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
    self.nixosModules.config-revision
  ];
}
