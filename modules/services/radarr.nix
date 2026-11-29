{
  lib,
  pkgs,
  pkgs-unstable,
  config,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.media-server.radarr;
in
{
  options.media-server.radarr = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Radarr";
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open ports in firewall for Radarr";
    };
  };

  config = mkIf cfg.enable {
    services.radarr = {
      enable = true;
      package = pkgs-unstable.radarr;
      group = "media";
      openFirewall = cfg.openFirewall;
      settings = {
        server.bindaddress = "127.0.0.1";
        server.urlbase = "/radarr";
      };
      apiKeyFile = "${pkgs.writeText "radarr-api-key" config.media-server.apiKeys.radarr}";
      environmentFiles = [
        (pkgs.writeText "radarr-env" ''
          RADARR__CONFIG__HOST__APIKEY=${config.media-server.apiKeys.radarr}
        '')
      ];
    };

    systemd.services.radarr = {
      # The union must be mounted before imports touch the library/torrents.
      unitConfig.RequiresMountsFor = [
        "/media/data/torrents/complete"
        "/media/data/library/movies"
      ];
      serviceConfig = {
        # Keep *arr-created dirs/files group-writable for media (nixpkgs sets
        # 0022, which would break Plex/Cleanuparr unlinks).
        UMask = lib.mkForce "0002";
        PrivateTmp = true;
        NoNewPrivileges = true;
        LockPersonality = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        RemoveIPC = true;
        # /media/data as one bind: separate entries become different vfsmounts,
        # and link(2) from torrents/complete to library/movies fails EXDEV.
        ReadWritePaths = [
          "/var/lib/radarr"
          "/media/data"
        ];
        KeyringMode = "private";
        RestrictSUIDSGID = true;
      };
    };
  };
}
