{
  config,
  lib,
  pkgs,
  ...
}:
let
  storage = config.media-server.storage;
  hddMounts = map (disk: disk.mountPoint) (lib.attrValues storage.hddDisks);
  python = pkgs.python3.withPackages (ps: [ ps.inotify-simple ]);
  watcher = pkgs.writeShellScriptBin "library-deletions" ''
    exec ${python}/bin/python3 ${./library-deletions.py} \
      --library-root ${lib.escapeShellArg "${storage.unifiedPath}/data/library"} \
      --torrent-root ${lib.escapeShellArg "${storage.unifiedPath}/data/torrents/complete"} \
      --torrent-root ${lib.escapeShellArg "${storage.unifiedPath}/data/torrents/xseeds"} \
      --mover-lock ${lib.escapeShellArg "${storage.ssdPath}/.media-tier.lock"} \
      --mover-active ${lib.escapeShellArg "${storage.ssdPath}/.media-tier.active"} \
      --deluge-url http://127.0.0.1:8112/json \
      ${
        lib.concatMapStringsSep " " (mount: "--mount ${lib.escapeShellArg mount}") (
          [
            storage.unifiedPath
            storage.ssdPath
            storage.hddPoolPath
          ]
          ++ hddMounts
        )
      } \
      "$@"
  '';
in
{
  config = lib.mkIf (config.media-server.cleanuparr.enable && config.services.deluge.enable) {
    # One watch per library directory. The default can be exhausted by a large
    # library plus inotify users such as Plex.
    boot.kernel.sysctl."fs.inotify.max_user_watches" = 524288;

    systemd.services.library-deletions = {
      description = "Label torrents after their library hardlinks are deleted";
      after = [
        "deluged.service"
        "proxy-deluge-web.socket"
        "local-fs.target"
      ];
      wants = [
        "deluged.service"
        "proxy-deluge-web.socket"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [
        "${storage.unifiedPath}/data"
        "${storage.ssdPath}/data"
        "${storage.hddPoolPath}/data"
      ]
      ++ map (mount: "${mount}/data") hddMounts;
      serviceConfig = {
        ExecStart = "${watcher}/bin/library-deletions";
        User = "cleanuparr";
        Group = "media";
        Environment = [ "PYTHONUNBUFFERED=1" ];
        Restart = "always";
        RestartSec = "10s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        LockPersonality = true;
        RemoveIPC = true;
        KeyringMode = "private";
      };
    };
  };
}
