{ config, lib, pkgs, ... }: {

  # ── Kernel modules for VPS ──────────────────────────────────────────────
  boot.initrd.availableKernelModules = [
    "virtio_pci"
    "virtio_net"
    "virtio_blk"
  ];

  # ── Disko: GPT + BIOS + btrfs (no LUKS), sub-1GiB image ─────────────────
  # Single btrfs partition with subvolumes. Keep compress-force=zstd on all
  # subvolumes (including @boot, which disko mounts first alphabetically; btrfs
  # applies compression superblock-wide on first mount, and GRUB 2.14 supports
  # zstd). EF02 partition for GRUB stage 1.5.
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/vda";
        imageSize = "950M";
        content = {
          type = "gpt";
          partitions = {
            boot = {
              size = "1M";
              type = "EF02";
            };
            root = {
              size = "100%";
              content = {
                type = "btrfs";
                extraArgs = [ "-f" "-m" "single" ];
                subvolumes = {
                  "/@boot" = {
                    mountOptions = [ "compress-force=zstd" "noatime" ];
                    mountpoint = "/boot";
                  };
                  "/@nix" = {
                    mountOptions = [ "compress-force=zstd" "noatime" ];
                    mountpoint = "/nix";
                  };
                  "/@persist" = {
                    mountOptions = [ "compress=zstd" ];
                    mountpoint = "/persist";
                  };
                };
              };
            };
          };
        };
      };
    };
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = [ "size=384M" "mode=755" "nodev" "nosuid" ];
    };
  };

  # ── No disk swap — zramSwap configured in configuration.nix ────────────
  swapDevices = [ ];

  # ── /persist neededForBoot — impermanence requirement ──────────────────
  fileSystems."/persist".neededForBoot = true;

  # ── Expand btrfs partition on first boot ────────────────────────────────
  # Image built with disko may be smaller than target disk. Relocate GPT backup
  # header to end of disk, resize partition 2 online, inform kernel, then resize btrfs.
  systemd.services.expand-disk = {
    description = "Expand btrfs partition and filesystem on first boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    unitConfig.ConditionFirstBoot = "yes";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "expand-disk" ''
        set -eu
        ${pkgs.util-linux}/bin/sfdisk --relocate gpt-bak-std /dev/vda || true
        echo ", +" | ${pkgs.util-linux}/bin/sfdisk --no-reread -N 2 /dev/vda || true
        ${pkgs.util-linux}/bin/partx -u /dev/vda || true
        ${pkgs.btrfs-progs}/bin/btrfs filesystem resize max /persist
      '';
    };
  };

  # ── Networking ──────────────────────────────────────────────────────────
  # IPv4 DHCP only. IPv6 explicitly disabled (kernel stack stays for gravity overlay).
  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network.networks = {
    ethernet = {
      matchConfig.Name = [ "en*" "eth*" ];
      # IPv4 DHCP only — no DHCPv6, no Router Advertisement.
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = false;
      };
      linkConfig.RequiredForOnline = true;
    };
  };

  networking.usePredictableInterfaceNames = false;
}
