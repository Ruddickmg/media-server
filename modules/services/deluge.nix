{
  lib,
  pkgs,
  config,
  ...
}:
let
  inherit (lib)
    mkForce
    mkIf
    mkMerge
    mkOption
    optionals
    types
    ;
  cfg = config.media-server.deluge;
  vpnNs = config.media-server.vpn.namespace;
  useVpn = cfg.vpnConfinement && config.media-server.vpn.enable;
  downloadSpeedLabel =
    if cfg.downloadSpeed < 0 then "unlimited" else "${toString cfg.downloadSpeed} KiB/s";

  blocklistUrl = "https://github.com/colindean/transmission-blocklist/releases/latest/download/blocklist.gz";

  blocklistConf = {
    url = blocklistUrl;
    load_on_start = true;
    check_after_days = 3;
    timeout = 600;
    try_times = 3;
    whitelisted = [ ];
  };

  # One list feeds both the tmpfiles seed and the preStart merge below.
  delugeLabels = [
    "radarr"
    "tv-sonarr"
    "lidarr"
    "cross-seed"
    "library-deleted"
  ];

  # ltConfig applies after core.conf; do not duplicate core.conf keys here.
  ltconfigPkg = pkgs.callPackage ../../pkgs/deluge-ltconfig { };

  ltconfigConf = pkgs.writeText "ltconfig.conf" (
    builtins.toJSON {
      apply_on_start = true;
      settings = {
        aio_threads = 16;
        hashing_threads = 4;
        piece_extent_affinity = true;
        max_queued_disk_bytes = 268435456;
        # Per-peer send queue. libtorrent's 500 KiB default is only a few
        # milliseconds of buffering at gigabit rates, too shallow to keep the
        # disk read pipeline ahead of a fast peer. Scales with the number of
        # uploading peers, so keep it to a few MiB rather than unbounded.
        send_buffer_watermark = 2097152;
        send_buffer_low_watermark = 262144;
        # Outbound connections over TCP only, so kernel BBR and window
        # autotuning apply. Inbound uTP stays enabled for peers that use it.
        enable_outgoing_utp = false;
      };
    }
  );
in
{
  options.media-server.deluge = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Deluge headless daemon";
    };
    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open ports in firewall for Deluge";
    };
    vpnConfinement = mkOption {
      type = types.bool;
      default = false;
      description = "Run Deluge inside the VPN network namespace";
    };
    seedRatioLimit = mkOption {
      type = types.float;
      default = -1.0;
      description = ''
        Stop seeding when global share ratio reaches this value.
        Set to -1.0 to disable ratio-based seeding limit.
        *arr-managed torrents are removed earlier by per-indexer goals.
      '';
    };
    seedTimeLimit = mkOption {
      type = types.int;
      default = -1;
      description = ''
        Stop seeding after this many minutes.
        Set to -1 to disable time-based seeding limit.
        *arr-managed torrents are removed earlier by per-indexer goals.
      '';
    };
    authUsername = mkOption {
      type = types.str;
      default = "media-server";
      description = "Username for Deluge Web UI / console authentication";
    };
    downloadSpeed = mkOption {
      type = types.float;
      default = -1.0;
      description = ''
        Global maximum download speed in KiB/s. -1.0 means unlimited: with a
        4 Gbps symmetric line there is no reason to engage libtorrent's rate
        limiter, which adds overhead even at high limits.
      '';
    };
    uploadSpeed = mkOption {
      type = types.float;
      default = -1.0;
      description = ''
        Global maximum upload speed in KiB/s. -1.0 means unlimited.
      '';
    };
    maxActiveDownloads = mkOption {
      type = types.int;
      default = 25;
      description = ''
        Maximum simultaneous active downloads (Deluge max_active_downloading).
        -1 means unlimited, but keep this bounded to leave CPU, RAM, and disk
        I/O headroom for Plex.
      '';
    };
    natpmpGateway = mkOption {
      type = types.str;
      default = "10.2.0.1";
      description = "VPN NAT-PMP gateway IP address";
    };
    diskGuard = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Halt Deluge downloads when free disk space drops below the threshold";
      };
      checkPath = mkOption {
        type = types.str;
        # Downloads land on the SSD first (the union's first branch), so guard
        # the SSD, not the union: mergerfs statfs reports one branch's free
        # space and would hide a full cache disk behind a nearly empty HDD.
        default = (config.media-server.storage or { ssdPath = "/media"; }).ssdPath;
        description = "Filesystem path whose free space is monitored";
      };
      thresholdGiB = mkOption {
        type = types.int;
        # Keep above the SSD reserve and below the tiering critical threshold.
        default = 100;
        description = "Halt downloads when free space on checkPath drops below this many GiB";
      };
      resumeGiB = mkOption {
        type = types.int;
        default = 200;
        description = "Resume downloads once free space on checkPath recovers above this many GiB (hysteresis)";
      };
      intervalSeconds = mkOption {
        type = types.int;
        default = 10;
        description = "How often (in seconds) the disk-space guard checks free space";
      };
      notify = mkOption {
        type = types.bool;
        default = true;
        description = "Send a Gotify notification when downloads are halted or resumed";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        # Never run Deluge without the VPN namespace kill switch.
        assertion = cfg.vpnConfinement && config.media-server.vpn.enable;
        message = "media-server.deluge requires media-server.deluge.vpnConfinement = true and media-server.vpn.enable = true; refusing to run Deluge outside the VPN namespace.";
      }
    ];

    services.deluge = {
      enable = true;
      declarative = true;
      web.enable = true;
      config = {
        daemon_port = 58846;
        allow_remote = true;
        enabled_plugins = [
          "Label"
          "Blocklist"
          "ltConfig"
          "Execute"
        ];
        download_location = "/media/data/torrents/incomplete";
        move_completed = true;
        move_completed_path = "/media/data/torrents/complete";
        copy_torrent_file = false;
        del_copy_torrent_file = false;
        prioritize_first_last_pieces = false;
        random_port = false;
        listen_ports = [
          6881
          6881
        ];
        # Private trackers require DHT/PEX/LSD disabled; magnets cannot fetch metadata.
        upnp = false;
        natpmp = false;
        lsd = false;
        dht = false;
        utpex = false;

        max_download_speed = cfg.downloadSpeed;
        max_upload_speed = cfg.uploadSpeed;

        max_connections_global = 2000;
        max_connections_per_torrent = 100;
        max_connections_per_second = 100;
        max_upload_slots_global = -1;
        max_upload_slots_per_torrent = -1;
        max_half_open_connections = 100;
        dont_count_slow_torrents = true;

        max_active_limit = -1;
        max_active_downloading = cfg.maxActiveDownloads;
        max_active_seeding = -1;

        # Deluge must not delete torrent data. Cleanuparr removes torrents only
        # after the library hardlink disappears.
        stop_seed_at_ratio = cfg.seedRatioLimit != -1.0;
        stop_seed_ratio = cfg.seedRatioLimit;
        seed_time_limit = cfg.seedTimeLimit;
        share_ratio_limit = cfg.seedRatioLimit;
        remove_seed_at_ratio = false;
        auto_managed = true;
      };
      authFile = pkgs.writeText "deluge-auth" ''
        localclient:deluge:10
        ${cfg.authUsername}:deluge:10
      '';
      user = "deluge";
      group = "media";
      dataDir = "/var/lib/deluge";
    };

    users.users.deluge = {
      extraGroups = [ "media" ];
    };

    users.groups.deluge = {
      gid = 83;
    };

    systemd.services.deluged = mkMerge [
      {
        preStart = lib.mkAfter ''
          # Empty pickle dict is <100 bytes; restore only from a valid gzip backup.
          STATE_DIR="${config.services.deluge.dataDir}/.config/deluge/state"
          STATE_FILE="$STATE_DIR/torrents.state"
          BACKUP_FILE="${config.services.deluge.dataDir}/backup/deluge-state.tar.gz"
          if [ -f "$BACKUP_FILE" ] && gzip -t "$BACKUP_FILE" 2>/dev/null; then
            if [ -f "$STATE_FILE" ]; then
              size=$(stat -c%s "$STATE_FILE" 2>/dev/null || echo 0)
              if [ "$size" -lt 100 ] 2>/dev/null; then
                tar -xzf "$BACKUP_FILE" -C "${config.services.deluge.dataDir}/.config/deluge" 2>/dev/null || true
              fi
            else
              tar -xzf "$BACKUP_FILE" -C "${config.services.deluge.dataDir}/.config/deluge" 2>/dev/null || true
            fi
          fi

          configDir="${config.services.deluge.dataDir}/.config/deluge"
          mkdir -p "$configDir/plugins"
          cp -f ${ltconfigPkg}/share/deluge/plugins/*.egg "$configDir/plugins/"
          cp ${ltconfigConf} "$configDir/ltconfig.conf"

          # tmpfiles only seeds label.conf when it is absent, so labels added to
          # the Nix list after the first boot never land. Merge them here; the
          # plugin keeps its torrent->label mappings in this file, so it must
          # never be replaced wholesale.
          labelFile="$configDir/label.conf"
          if [ -f "$labelFile" ] && ${lib.getExe pkgs.jq} -e . "$labelFile" >/dev/null 2>&1; then
            labelTmp="$labelFile.tmp"
            if ${lib.getExe pkgs.jq} \
                 --argjson add '${builtins.toJSON (lib.genAttrs delugeLabels (_: { }))}' \
                 '.labels = ((.labels // {}) + $add)' \
                 "$labelFile" > "$labelTmp"; then
              # jq reformats, so only replace when the label set actually changed.
              if cmp -s "$labelTmp" "$labelFile"; then
                rm -f "$labelTmp"
              else
                mv -f "$labelTmp" "$labelFile"
              fi
            else
              rm -f "$labelTmp"
              echo "warning: could not merge Deluge labels" >&2
            fi
          fi
        '';
        # nofail mounts can boot incomplete; wait for all media branches.
        unitConfig.RequiresMountsFor = [
          "/media"
          "/mnt/ssd"
          "/mnt/hdd1"
          "/media/data/torrents/incomplete"
          "/media/data/torrents/complete"
        ];
        serviceConfig = {
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          LockPersonality = true;
          KeyringMode = "private";
          RestrictSUIDSGID = true;
          RestrictRealtime = true;
          SystemCallArchitectures = "native";
          LimitNOFILE = mkForce 65536;
          TimeoutStopSec = 180;
          ReadWritePaths = [
            "/var/lib/deluge"
            "/media/data/torrents"
            # /run is read-only under ProtectSystem=strict; connect() to a socket there fails.
            "/run/cross-seed"
          ];
        };
      }
      (mkIf useVpn {
        after = [
          "create-netns-${vpnNs}.service"
          # Only `wants`: Requires/BindsTo/PartOf would stop deluged on tunnel restart.
          "wireguard-wg-${vpnNs}.service"
        ];
        requires = [ "create-netns-${vpnNs}.service" ];
        wants = [ "wireguard-wg-${vpnNs}.service" ];
        serviceConfig = {
          NetworkNamespacePath = "/var/run/netns/${vpnNs}";
          BindReadOnlyPaths = [ "/etc/netns/${vpnNs}/resolv.conf:/etc/resolv.conf" ];
        };
      })
    ];

    # f preserves Deluge-managed last_update/list_* state.
    systemd.tmpfiles.settings."90-deluge-blocklist" = {
      "${config.services.deluge.dataDir}/.config/deluge/blocklist.conf".f = {
        mode = "0644";
        user = "deluge";
        group = "deluge";
        argument = builtins.toJSON blocklistConf;
      };
    };

    # *arrs only call label.set_torrent at grab time; missing labels fail grabs.
    # f preserves torrent->label mappings and manual labels; deluged.preStart
    # merges in labels added after this file was first created.
    systemd.tmpfiles.settings."90-deluge-labels" = {
      "${config.services.deluge.dataDir}/.config/deluge/label.conf".f = {
        mode = "0644";
        user = "deluge";
        group = "deluge";
        argument = builtins.toJSON {
          file = 1;
          format = 1;
          torrent_labels = { };
          labels = lib.genAttrs delugeLabels (_: { });
        };
      };
    };

    # Commands are [id, event, command]; script args are $1=infoHash $2=name $3=dir.
    # f preserves commands added via the UI.
    systemd.tmpfiles.settings."90-deluge-execute" = {
      "${config.services.deluge.dataDir}/.config/deluge/execute.conf".f = {
        mode = "0644";
        user = "deluge";
        group = "deluge";
        argument = builtins.toJSON {
          file = 1;
          format = 1;
          commands = [
            [
              "cross-seed-on-complete"
              "complete"
              "/run/current-system/sw/bin/cross-seed-on-complete"
            ]
          ];
        };
      };
    };

    systemd.sockets.proxy-deluge = mkIf useVpn {
      description = "Socket for proxy to Deluge daemon in VPN namespace";
      listenStreams = [ "58846" ];
      wantedBy = [ "sockets.target" ];
    };

    systemd.services.proxy-deluge = mkIf useVpn {
      description = "Proxy Deluge daemon from VPN namespace to root namespace";
      requires = [
        "deluged.service"
        "proxy-deluge.socket"
      ];
      after = [
        "deluged.service"
        "proxy-deluge.socket"
      ];
      serviceConfig = {
        NetworkNamespacePath = "/var/run/netns/${vpnNs}";
        BindReadOnlyPaths = [ "/etc/netns/${vpnNs}/resolv.conf:/etc/resolv.conf" ];
        User = "deluge";
        Group = "deluge";
        LimitNOFILE = mkForce 65536;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        CapabilityBoundingSet = [ "" ];
        ProtectHome = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectClock = true;
        PrivateMounts = true;
        PrivateDevices = true;
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=4096 --exit-idle-time=5min 127.0.0.1:58846";
      };
    };

    # deluge-web only connects when web.conf has default_daemon and never retries;
    # without it, *arrs see an empty Deluge and drop imports.
    systemd.services.delugeweb = mkIf useVpn {
      partOf = [ "deluged.service" ];
      after = [ "create-netns-${vpnNs}.service" ];
      requires = [ "create-netns-${vpnNs}.service" ];
      preStart = ''
        configDir="${config.services.deluge.dataDir}/.config/deluge"
        hostlist="$configDir/hostlist.conf"
        webconf="$configDir/web.conf"

        if [ ! -f "$hostlist" ]; then
          printf '%s\n' '{"hosts": [["localdaemon", "127.0.0.1", 58846, "localclient", "deluge"]]}' > "$hostlist"
        fi

        # web.conf holds two JSON objects and runtime UI state; merge in place.
        hostId=$(${pkgs.jq}/bin/jq -r '.hosts[0][0] // empty' "$hostlist" 2>/dev/null || true)
        if [ -n "$hostId" ]; then
          if [ -f "$webconf" ]; then
            if ${pkgs.jq}/bin/jq --arg id "$hostId" '.default_daemon = $id' "$webconf" > "$webconf.new" 2>/dev/null; then
              mv -f "$webconf.new" "$webconf"
            else
              rm -f "$webconf.new"
            fi
          else
            ${pkgs.jq}/bin/jq -n --arg id "$hostId" '{default_daemon: $id}' > "$webconf"
          fi
        fi

        # Type=simple + no retry: wait for the RPC port before starting the frontend.
        for _ in $(${pkgs.coreutils}/bin/seq 60); do
          if (exec 3<>/dev/tcp/127.0.0.1/58846) 2>/dev/null; then break; fi
          sleep 1
        done
      '';
      serviceConfig = {
        Restart = "always";
        RestartSec = 5;

        NetworkNamespacePath = "/var/run/netns/${vpnNs}";
        BindReadOnlyPaths = [ "/etc/netns/${vpnNs}/resolv.conf:/etc/resolv.conf" ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ "" ];
        ProtectSystem = "strict";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        PrivateDevices = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectClock = true;
        PrivateMounts = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        MemoryDenyWriteExecute = true;
        ReadWritePaths = [
          "/var/lib/deluge"
        ];
      };
    };

    systemd.sockets.proxy-deluge-web = mkIf useVpn {
      description = "Socket for proxy to Deluge Web UI in VPN namespace";
      listenStreams = [ "8112" ];
      wantedBy = [ "sockets.target" ];
    };

    systemd.services.proxy-deluge-web = mkIf useVpn {
      description = "Proxy Deluge Web UI from VPN namespace to root namespace";
      requires = [
        "delugeweb.service"
        "proxy-deluge-web.socket"
      ];
      after = [
        "delugeweb.service"
        "proxy-deluge-web.socket"
      ];
      serviceConfig = {
        NetworkNamespacePath = "/var/run/netns/${vpnNs}";
        BindReadOnlyPaths = [ "/etc/netns/${vpnNs}/resolv.conf:/etc/resolv.conf" ];
        User = "deluge";
        Group = "deluge";
        LimitNOFILE = mkForce 65536;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        CapabilityBoundingSet = [ "" ];
        ProtectHome = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectClock = true;
        PrivateMounts = true;
        PrivateDevices = true;
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=4096 --exit-idle-time=5min 127.0.0.1:8112";
      };
    };

    # Proton's NAT-PMP port expires after 60s and must be copied into Deluge.
    systemd.services.deluge-natpmp = mkIf useVpn {
      description = "Refresh ProtonVPN NAT-PMP port mapping and sync Deluge listen port";
      wantedBy = [ "multi-user.target" ];
      after = [
        "deluged.service"
        "wireguard-wg-${vpnNs}.service"
        "create-netns-${vpnNs}.service"
      ];
      requires = [
        "deluged.service"
        "wireguard-wg-${vpnNs}.service"
        "create-netns-${vpnNs}.service"
      ];
      partOf = [ "deluged.service" ];
      path = with pkgs; [
        libnatpmp
        gawk
        deluge
      ];
      environment.HOME = config.services.deluge.dataDir;
      script = ''
        #!/usr/bin/env bash
        set -euo pipefail

        LAST_PORT=""

        while true; do
          udp_out=$(natpmpc -a 1 0 udp 60 -g ${cfg.natpmpGateway}) \
            || { echo "natpmpc UDP request failed" >&2; exit 1; }
          tcp_out=$(natpmpc -a 1 0 tcp 60 -g ${cfg.natpmpGateway}) \
            || { echo "natpmpc TCP request failed" >&2; exit 1; }

          tcp_port=$(awk '/Mapped public port/ {print $4; exit}' <<<"$tcp_out")
          udp_port=$(awk '/Mapped public port/ {print $4; exit}' <<<"$udp_out")

          if [[ -z "$tcp_port" || -z "$udp_port" ]]; then
            echo "natpmpc did not return a mapped port (tcp=$tcp_port udp=$udp_port)" >&2
            exit 1
          fi

          if [[ "$tcp_port" != "$udp_port" ]]; then
            echo "natpmpc returned mismatched ports (tcp=$tcp_port udp=$udp_port)" >&2
            exit 1
          fi

          port="$tcp_port"

          if [[ "$port" != "$LAST_PORT" ]]; then
            echo "ProtonVPN forwarded port changed: $port"
            deluge-console \
              "connect 127.0.0.1:58846 localclient deluge; \
               config --set random_port False; \
               config --set listen_ports ($port,$port)"
            LAST_PORT="$port"
          fi

          sleep 45
        done
      '';
      serviceConfig = {
        NetworkNamespacePath = "/var/run/netns/${vpnNs}";
        BindReadOnlyPaths = [ "/etc/netns/${vpnNs}/resolv.conf:/etc/resolv.conf" ];
        User = "deluge";
        Group = "deluge";
        Restart = "on-failure";
        RestartSec = "10s";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ "" ];
        ProtectSystem = "strict";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        PrivateDevices = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectClock = true;
        PrivateMounts = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        MemoryDenyWriteExecute = true;
        ReadWritePaths = [
          "/var/lib/deluge"
        ];
      };
    };

    # 0 means unlimited in libtorrent, so throttle to 1 KiB/s; seeding stays active.
    # State marker keeps config --set transition-only. Console uses the proxied path.
    systemd.services.deluge-disk-guard = mkIf cfg.diskGuard.enable {
      description = "Halt Deluge downloads when disk space runs low";
      after = [ "deluged.service" ] ++ optionals useVpn [ "proxy-deluge.service" ];
      requires = [ "deluged.service" ] ++ optionals useVpn [ "proxy-deluge.service" ];
      environment.HOME = config.services.deluge.dataDir;
      path = with pkgs; [
        deluge
        gawk
        coreutils
      ];
      script = ''
        set -uo pipefail

        STATE_FILE="${config.services.deluge.dataDir}/.disk-guard-throttled"
        CHECK_PATH="${cfg.diskGuard.checkPath}"
        THRESHOLD_KIB=$(( ${toString cfg.diskGuard.thresholdGiB} * 1024 * 1024 ))
        RESUME_KIB=$(( ${toString cfg.diskGuard.resumeGiB} * 1024 * 1024 ))
        NOTIFY_ENABLED=${if cfg.diskGuard.notify then "1" else "0"}
        CONSOLE_CMD="connect 127.0.0.1:58846 localclient deluge;"

        notify() {
          [ "$NOTIFY_ENABLED" = "1" ] || return 0
          local title="$1" message="$2" token
          token=$(cat ${config.media-server.gotifyTokenFile} 2>/dev/null || echo "")
          [ -n "$token" ] || return 0
          ${pkgs.curl}/bin/curl -sf -X POST "http://127.0.0.1:6789/message?token=$token" \
            -F "title=Deluge Disk Guard: $title" \
            -F "message=$message" \
            -F "priority=5" >/dev/null 2>&1 || true
        }

        free_kib=$(df -Pk "$CHECK_PATH" 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -z "$free_kib" ]; then
          echo "deluge-disk-guard: failed to read free space on $CHECK_PATH" >&2
          exit 1
        fi
        echo "deluge-disk-guard: free space on $CHECK_PATH is $(( free_kib / 1024 )) MiB"

        if [ "$free_kib" -lt "$THRESHOLD_KIB" ]; then
          if [ ! -e "$STATE_FILE" ]; then
            echo "deluge-disk-guard: free space below ${toString cfg.diskGuard.thresholdGiB} GiB, halting downloads"
            if deluge-console "$CONSOLE_CMD config --set max_download_speed 1"; then
              touch "$STATE_FILE"
              notify "Downloads halted" "Free space on $CHECK_PATH dropped below ${toString cfg.diskGuard.thresholdGiB} GiB (now $(( free_kib / 1048576 )) GiB). Downloads stopped."
            else
              echo "deluge-disk-guard: deluge-console failed, will retry" >&2
            fi
          fi
        elif [ "$free_kib" -gt "$RESUME_KIB" ] && [ -e "$STATE_FILE" ]; then
          echo "deluge-disk-guard: free space above ${toString cfg.diskGuard.resumeGiB} GiB, resuming downloads"
          if deluge-console "$CONSOLE_CMD config --set max_download_speed ${toString cfg.downloadSpeed}"; then
            rm -f "$STATE_FILE"
            notify "Downloads resumed" "Free space on $CHECK_PATH recovered above ${toString cfg.diskGuard.resumeGiB} GiB (now $(( free_kib / 1048576 )) GiB). Download speed restored to ${downloadSpeedLabel}."
          else
            echo "deluge-disk-guard: deluge-console failed, will retry" >&2
          fi
        fi
      '';
      serviceConfig = {
        User = "deluge";
        Group = "deluge";
        Type = "oneshot";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ "" ];
        ProtectSystem = "strict";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        PrivateDevices = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectClock = true;
        PrivateMounts = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        MemoryDenyWriteExecute = true;
        ReadWritePaths = [
          config.services.deluge.dataDir
        ];
        # Gotify token is 0600 root:gotify-readers.
        SupplementaryGroups = mkIf cfg.diskGuard.notify [ "gotify-readers" ];
      };
    };

    systemd.timers.deluge-disk-guard = mkIf cfg.diskGuard.enable {
      description = "Check Deluge disk-space guard";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # OnUnitActiveSec alone leaves Trigger: n/a; OnActiveSec supplies the first run.
        OnActiveSec = "${toString cfg.diskGuard.intervalSeconds}s";
        OnUnitActiveSec = "${toString cfg.diskGuard.intervalSeconds}s";
        AccuracySec = "1s";
      };
    };

    networking.firewall = mkIf cfg.openFirewall {
      allowedTCPPorts = [ 58846 ];
      allowedUDPPorts = [ 58846 ];
    };
  };
}
