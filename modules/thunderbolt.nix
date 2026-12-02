{
  lib,
  config,
  pkgs,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.media-server.thunderbolt;
in
{
  options.media-server.thunderbolt = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Thunderbolt tooling, automatic device authorization, and CalDigit recovery.";
    };
  };

  config = mkIf cfg.enable {
    # boltctl is the CLI for inspecting Thunderbolt docks and their authorization
    # state. boltd is D-Bus activated by udev, so no extra service enable is needed.
    services.hardware.bolt.enable = true;

    # Authorize any Thunderbolt device as soon as the kernel sees it. Without
    # this, a dock can enumerate its USB hub while its DisplayPort tunnel stays
    # down, which looks like "the monitor is not picked up".
    #
    # This is deliberately permissive: any attached TB device gets DMA access.
    # IOMMU below confines that DMA; do not drop it while this rule is active.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"

      # The CalDigit Connect-10G is an AQC113 behind a Thunderbolt PCIe switch.
      # Keep both out of runtime suspend/D3cold; usbcore.autosuspend only
      # covers USB and does not protect this NIC.
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x1d6a", ATTR{device}=="0x04c0", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x15da", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
    '';

    # Persist enrollment of the CalDigit Connect-10G in boltd so reconnects
    # are tracked cleanly across bus resets.
    systemd.services.bolt-enroll-caldigit = {
      description = "Enroll CalDigit Connect-10G in boltd";
      after = [ "bolt.service" "multi-user.target" ];
      wants = [ "bolt.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.bolt ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        UUID="cd010000-0090-8708-2371-468e5853c802"
        if boltctl info "$UUID" >/dev/null 2>&1; then
          boltctl enroll --policy=auto "$UUID" || true
        fi
      '';
    };

    # Watch enp4s0 and force a PCIe device remove + bus rescan if the AQC113 NIC
    # drops off the Thunderbolt PCIe tunnel after an uncorrectable AER error.
    systemd.services.atlantic-pcie-recover = {
      description = "Auto-recover CalDigit AQC113 NIC after fatal PCIe AER drop";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.pciutils pkgs.coreutils pkgs.gawk ];
      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = "10s";
      };
      script = ''
        # Give the Thunderbolt NIC time to enumerate on initial cold boot
        sleep 30

        while true; do
          sleep 15
          if [ ! -e /sys/class/net/enp4s0 ] || [ "$(cat /sys/class/net/enp4s0/carrier 2>/dev/null)" = "0" ]; then
            # Wait 5s and re-check to avoid triggering on a brief router/switch port flap
            sleep 5
            if [ ! -e /sys/class/net/enp4s0 ] || [ "$(cat /sys/class/net/enp4s0/carrier 2>/dev/null)" = "0" ]; then
              echo "enp4s0 link lost; resetting AQC113 PCIe device..."
              DEV=$(lspci -D -d 1d6a:04c0 | awk '{print $1}' | head -n1)
              if [ -n "$DEV" ] && [ -e "/sys/bus/pci/devices/$DEV/remove" ]; then
                echo 1 > "/sys/bus/pci/devices/$DEV/remove"
                sleep 2
              fi
              echo 1 > /sys/bus/pci/rescan
              sleep 15
            fi
          fi
        done
      '';
    };

    # Thunderbolt DMA is only safe when the IOMMU is actually translating; on
    # 11th/12th-gen Intel hosts it is often left off by firmware.
    #
    # The AQC113/Thunderbolt path can emit BadDLLP AERs or drop the NIC after
    # low-power transitions. performance disables ASPM on links Linux manages
    # without giving up native PCIe/AER control; pcie_port_pm blocks port D3
    # and clx=0 disables low-power states on the Thunderbolt lanes themselves.
    boot.kernelParams = [
      "intel_iommu=on"
      "pcie_aspm.policy=performance"
      "pcie_port_pm=off"
      "thunderbolt.clx=0"
    ];

    # Dock firmware can fix display-link negotiation bugs. LVFS distributes
    # Sonnet/Thunderbolt dock updates through fwupd on Linux.
    services.fwupd.enable = true;
  };
}
  lib,
  config,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.media-server.thunderbolt;
in
{
  options.media-server.thunderbolt = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Thunderbolt tooling and automatic device authorization.";
    };
  };

  config = mkIf cfg.enable {
    # boltctl is the CLI for inspecting Thunderbolt docks and their authorization
    # state. boltd is D-Bus activated by udev, so no extra service enable is needed.
    services.hardware.bolt.enable = true;

    # Authorize any Thunderbolt device as soon as the kernel sees it. Without
    # this, a dock can enumerate its USB hub while its DisplayPort tunnel stays
    # down, which looks like "the monitor is not picked up".
    #
    # This is deliberately permissive: any attached TB device gets DMA access.
    # IOMMU below confines that DMA; do not drop it while this rule is active.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"

      # The CalDigit Connect-10G is an AQC113 behind a Thunderbolt PCIe switch.
      # Keep both out of runtime suspend/D3cold; usbcore.autosuspend only
      # covers USB and does not protect this NIC.
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x1d6a", ATTR{device}=="0x04c0", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x15da", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
    '';

    # Thunderbolt DMA is only safe when the IOMMU is actually translating; on
    # 11th/12th-gen Intel hosts it is often left off by firmware.
    #
    # The AQC113/Thunderbolt path can emit BadDLLP AERs or drop the NIC after
    # low-power transitions. performance disables ASPM on links Linux manages
    # without giving up native PCIe/AER control; pcie_port_pm blocks port D3
    # and clx=0 disables low-power states on the Thunderbolt lanes themselves.
    boot.kernelParams = [
      "intel_iommu=on"
      "pcie_aspm.policy=performance"
      "pcie_port_pm=off"
      "thunderbolt.clx=0"
    ];

    # Dock firmware can fix display-link negotiation bugs. LVFS distributes
    # Sonnet/Thunderbolt dock updates through fwupd on Linux.
    services.fwupd.enable = true;
  };
}
