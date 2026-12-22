{ lib, pkgs, ... }:

{
  # ── Hardware & firmware (Raspberry Pi 3B, BCM2837) ──────────────────────
  # Pull only Pi Wi-Fi/BT firmware (~2 MiB) instead of full linux-firmware (~600+ MiB).
  hardware.enableRedistributableFirmware = false;
  hardware.firmware = [ pkgs.raspberrypiWirelessFirmware ];
  hardware.deviceTree.filter = lib.mkDefault "bcm2837-rpi-3-b.dtb";

  # Ensure SD/USB/Ethernet/btrfs/zstd work during stage-1 regardless of SD vs USB boot.
  boot.initrd.availableKernelModules = [
    "mmc_block"
    "sdhci_iproc"
    "bcm2835_dma"
    "vc4"
    "usbhid"
    "usb_storage"
    "btrfs"
  ];
  boot.initrd.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  # ── Filesystems: tmpfs / + btrfs (compress=zstd) + FAT32 /boot ──────────
  # Mounted by LABEL so the same config boots from TF card or USB drive.
  fileSystems."/" = {
    device = "none";
    fsType = "tmpfs";
    options = [ "size=384M" "mode=755" "nodev" "nosuid" ];
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/FIRMWARE";
    fsType = "vfat";
    options = [ "umask=0077" "noatime" ];
  };

  fileSystems."/nix" = {
    device = "/dev/disk/by-label/NIXOS";
    fsType = "btrfs";
    options = [ "subvol=@nix" "compress-force=zstd" "noatime" "ssd" "commit=120" ];
  };

  fileSystems."/persist" = {
    device = "/dev/disk/by-label/NIXOS";
    fsType = "btrfs";
    neededForBoot = true;
    options = [ "subvol=@persist" "compress=zstd" "noatime" "ssd" "commit=120" ];
  };

  # ── No disk swap — zramSwap configured in configuration.nix ─────────────
  swapDevices = [ ];

  # ── Networking (systemd-networkd, DHCP on eth0) ─────────────────────────
  networking.useNetworkd = true;
  networking.useDHCP = false;
  networking.usePredictableInterfaceNames = false;

  systemd.network.networks.ethernet = {
    matchConfig.Name = [ "en*" "eth*" ];
    networkConfig = {
      DHCP = "yes";
      IPv6AcceptRA = "yes";
      IPv6PrivacyExtensions = "no";
    };
    linkConfig.RequiredForOnline = true;
  };
}
