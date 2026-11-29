{
  lib,
  pkgs-unstable,
  config,
  ...
}:
let
  inherit (lib)
    mkForce
    mkIf
    mkOption
    types
    ;
  cfg = config.media-server.bazarr;
in
{
  options.media-server.bazarr = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Bazarr";
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open ports in firewall for Bazarr";
    };
  };

  config = mkIf cfg.enable {
    services.bazarr = {
      enable = true;
      package = pkgs-unstable.bazarr;
      group = "media";
      openFirewall = cfg.openFirewall;
      settings = {
        general = {
          ip = "127.0.0.1";
          port = 6767;
          base_url = "/bazarr";
          use_sonarr = true;
          use_radarr = true;
          use_plex = true;
        };
        sonarr = {
          ip = "127.0.0.1";
          port = 8989;
          base_url = "/";
          apikey = config.media-server.apiKeys.sonarr;
          full_update = "Daily";
        };
        radarr = {
          ip = "127.0.0.1";
          port = 7878;
          base_url = "/";
          apikey = config.media-server.apiKeys.radarr;
          full_update = "Daily";
        };
        plex = {
          ip = "127.0.0.1";
          port = 32400;
          ssl = false;
          auth_method = "apikey";
          apikey = config.media-server.apiKeys.plex;
          # The token is declarative plaintext, so do not let Bazarr treat it as
          # an encrypted value left behind by the web UI.
          apikey_encrypted = false;
          movie_library = [ "Movies" ];
          series_library = [ "Tv Shows" ];
          update_movie_library = true;
          update_series_library = true;
        };
      };
    };

    systemd.services.bazarr = {
      # The union must be mounted before Bazarr scans/writes subtitles.
      unitConfig.RequiresMountsFor = [
        "/media/data/torrents/complete"
        "/media/data/library/movies"
        "/media/data/library/tv"
      ];
      serviceConfig = {
        # The unstable Bazarr module already declares most of the hardening.
        # Keep only the host-specific overrides here.
        ProtectSystem = mkForce "strict";
        PrivateMounts = true;
        KeyringMode = "private";
        MemoryDenyWriteExecute = true;
        ReadWritePaths = [
          "/var/lib/bazarr"
          "/media/data"
        ];
      };
    };
  };
}
