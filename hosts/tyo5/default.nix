{ specialArgs, ... }:
{
  imports = [
    specialArgs.self.nixosModules.aliyun-cdt
    ./configuration.nix
  ];
}
