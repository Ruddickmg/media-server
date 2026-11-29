{
  lib,
  pkgs,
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

  secretDir = "/etc/nixos/secrets/bazarr";

  languageProfileId = 1;
  languageProfiles = [
    {
      profileId = languageProfileId;
      name = "English";
      tag = null;
      items = [
        {
          id = 1;
          language = "en";
          hi = "False";
          forced = "True";
          audioExclude = "False";
          audioOnlyInclude = "False";
        }
        {
          id = 2;
          language = "en";
          hi = "False";
          forced = "False";
          audioExclude = "False";
          audioOnlyInclude = "False";
        }
      ];
      cutoff = null;
      mustContain = [ ];
      mustNotContain = [ ];
      originalFormat = false;
    }
  ];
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
    systemd.tmpfiles.rules = [
      "d ${secretDir} 0700 root root -"
    ];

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
          serie_default_enabled = true;
          serie_default_profile = languageProfileId;
          movie_default_enabled = true;
          movie_default_profile = languageProfileId;
          use_embedded_subs = true;
          embedded_subs_show_desired = true;
          enabled_providers = [
            "embeddedsubtitles"
            "opensubtitlescom"
            "subdl"
            "tsukihime"
            "subf2m"
          ];
        };
        # Loaded by systemd at service start so they stay out of config.yaml
        # and the Nix store.
        opensubtitlescom = {
          username._secret = "${secretDir}/opensubtitlescom-username";
          password._secret = "${secretDir}/opensubtitlescom-password";
          use_hash = true;
          include_ai_translated = false;
          include_machine_translated = false;
        };
        subdl = {
          api_key._secret = "${secretDir}/subdl-api-key";
          ai_translate = false;
          include_ai_translated = false;
        };
        embeddedsubtitles = {
          included_codecs = [
            "ass"
            "subrip"
            "webvtt"
            "mov_text"
          ];
          hi_fallback = false;
          unknown_as_fallback = false;
          fallback_lang = "en";
        };
        subf2m = {
          verify_ssl = true;
          # subf2m rejects requests without a user agent.
          user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/111.0.0.0 Safari/537.36";
        };
        auth = {
          apikey = config.media-server.apiKeys.bazarr;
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

    # Profiles and enabled languages are stored in Bazarr's database, not its
    # config.yaml. The NixOS module can only emit config.yaml settings, so
    # reconcile database state through Bazarr's API on every boot.
    systemd.services.bazarr-profiles = {
      description = "Reconcile declarative Bazarr language profiles";
      bindsTo = [ "bazarr.service" ];
      after = [ "bazarr.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = "10s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      };
      path = [
        pkgs.coreutils
        pkgs.curl
        pkgs.jq
      ];
      script = ''
        set -uo pipefail

        API_URL="http://127.0.0.1:6767/bazarr/api"
        API_KEY="${config.media-server.apiKeys.bazarr}"
        PROFILE_ID=${toString languageProfileId}
        PROFILES_JSON='${builtins.toJSON languageProfiles}'

        fail() {
          echo "bazarr-profiles: $*" >&2
          exit 1
        }

        api() {
          local method="$1" path="$2"
          shift 2
          local out code body
          if ! out=$(curl -sS -w '\n%{http_code}' -X "$method" -H "X-API-KEY: $API_KEY" "$@" "$API_URL$path"); then
            return 1
          fi
          code="''${out##*$'\n'}"
          body="''${out%$'\n'*}"
          case "$code" in
            2??)
              printf '%s' "$body"
              return 0
              ;;
            *)
              printf 'bazarr-profiles: %s %s -> HTTP %s\n%s\n' \
                "$method" "$path" "$code" "$body" >&2
              return 1
              ;;
          esac
        }

        # bazarr.service is Type=exec, so After= only means it was launched.
        HTTP_CODE=000
        for ((i = 1; i <= 60; i++)); do
          HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 \
            -H "X-API-KEY: $API_KEY" "$API_URL/system/languages/profiles" 2>/dev/null || true)
          [ "$HTTP_CODE" = "200" ] && break
          sleep 2
        done
        [ "$HTTP_CODE" = "200" ] || fail "Bazarr did not become ready on $API_URL"

        # Enable English and replace profiles with the Nix-declared list.
        api POST /system/settings \
          --data-urlencode "languages-enabled=en" \
          --data-urlencode "languages-profiles=$PROFILES_JSON" >/dev/null \
          || fail "failed to reconcile Bazarr language profiles"

        assign_profile() {
          local endpoint="$1" field="$2" idfield="$3"
          local ids
          ids=$(api GET "/$endpoint" \
            | jq -r --arg idfield "$idfield" --argjson pid "$PROFILE_ID" \
              '.data[] | select(.profileId != $pid) | .[$idfield]') \
            || fail "failed to list Bazarr $endpoint"

          local -a args=()
          while IFS= read -r id; do
            [ -n "$id" ] || continue
            args+=(--data-urlencode "$field=$id" --data-urlencode "profileid=$PROFILE_ID")
          done <<< "$ids"
          [ ''${#args[@]} -eq 0 ] && return 0

          api POST "/$endpoint" "''${args[@]}" >/dev/null \
            || fail "failed to assign profile to Bazarr $endpoint"
        }

        assign_profile series seriesid sonarrSeriesId
        assign_profile movies radarrid radarrId
      '';
    };
  };
}
