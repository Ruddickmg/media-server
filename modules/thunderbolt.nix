{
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
