{
  lib,
  config,
  ...
}:
let
  cfg = config.media-server.fallbackWifi;
in
{
  options.media-server.fallbackWifi = {
    enable = lib.mkEnableOption "a Wi-Fi fallback uplink for out-of-band access";

    ssid = lib.mkOption {
      type = lib.types.str;
      default = "NSA_surveillance_van";
      description = "SSID the fallback uplink joins. Required when enable is true.";
    };

    secretsFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/nixos/secrets/wireless.conf";
      description = ''
        wpa_supplicant secrets file containing `pskName=...`. Kept outside the
        Nix store because the PSK must not be world-readable.
      '';
    };

    pskName = lib.mkOption {
      type = lib.types.str;
      default = "psk_fallback";
      description = "Variable name in secretsFile holding the PSK.";
    };

    interfaceMetric = lib.mkOption {
      type = lib.types.int;
      default = 600;
      description = "dhcpcd route metric for wireless interfaces; higher than wired.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.ssid != "";
        message = "media-server.fallbackWifi.ssid must be set when the Wi-Fi fallback is enabled";
      }
    ];

    # Most Intel/MediaTek cards need firmware from linux-firmware; this also
    # pulls in the wireless regulatory database.
    hardware.enableRedistributableFirmware = true;

    networking.wireless = {
      enable = true;
      secretsFile = cfg.secretsFile;
      networks."${cfg.ssid}".pskRaw = "ext:${cfg.pskName}";
    };

    # The wired 10GbE keeps metric 100, so the wireless default route is only
    # used once the wired link loses its route. Nothing has to coordinate this
    # with the recovery watchdog.
    networking.dhcpcd.extraConfig = ''
      interface enp4s0
      metric 100

      interface wl*
      metric ${toString cfg.interfaceMetric}
    '';
  };
}
