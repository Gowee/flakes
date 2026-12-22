{ specialArgs, ... }:
{
  deployment.targetHost = "pi0.lan";

  imports = with specialArgs; [
    ./configuration.nix
    self.nixosModules.beszel
    self.nixosModules.cachix
    self.nixosModules.common
    self.nixosModules.nix-maintenance
    self.nixosModules.config-revision
    inputs.sops-nix.nixosModules.sops
    inputs.impermanence.nixosModules.impermanence
  ];
}
