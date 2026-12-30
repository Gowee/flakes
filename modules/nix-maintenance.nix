{ config, lib, pkgs, ... }:
{
  # Automatic Garbage Collection
  nix.gc = {
    automatic = lib.mkDefault true;
    dates = lib.mkDefault "weekly";
    options = lib.mkDefault "--delete-older-than 14d";
  };

  # All hosts are remotely built (max-jobs = 0) and run btrfs with zstd compression;
  # hardlink dedup adds metadata writes for little gain while nix.gc reclaims unused paths.
  nix.settings = {
    max-jobs = lib.mkDefault 0;
    auto-optimise-store = lib.mkDefault false;
  };

  # Limit boot loader generations to save disk space
  boot.loader.systemd-boot.configurationLimit = lib.mkDefault 3;
  boot.loader.grub.configurationLimit = lib.mkDefault 3;

  services.journald.settings.Journal = {
    Storage = lib.mkDefault "persistent";
    SystemMaxUse = lib.mkDefault "100M";
    SystemKeepFree = lib.mkDefault "100M";
    RuntimeMaxUse = lib.mkDefault "50M";
    MaxRetentionSec = lib.mkDefault "2weeks";
  };
}
