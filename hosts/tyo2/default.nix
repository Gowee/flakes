{ config, pkgs, lib, specialArgs, ... }:
{
  imports = with specialArgs;[
    ./configuration.nix
    ./hardware-configuration.nix
    self.nixosModules.cachix
    self.nixosModules.hysteria2
    self.nixosModules.shadowsocks
    self.nixosModules.gravity
    self.nixosModules.ftcp-tcx
    self.nixosModules.common
    self.nixosModules.nix-maintenance
    self.nixosModules.beszel
    self.nixosModules.keywa-pin
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
    self.nixosModules.config-revision
  ];
}
