{
  lib,
  pkgs,
  config,
  ...
}:
let
  # The mover holds this lock for the whole pass and the kernel releases it if
  # the mover dies, so it is safe to treat it as authoritative (unlike the
  # .media-tier.active marker, which can be left behind by SIGKILL). Taking the
  # lock here keeps a rebuild from restarting media-tier mid-move, and keeps a
  # new pass from starting while the rebuild runs.
  ssdPath = config.media-server.storage.ssdPath or "/mnt/ssd";
  moverLockFile = "${ssdPath}/.media-tier.lock";
in
{
  systemd.tmpfiles.settings."10-auto-update" = lib.mkIf config.media-server.deluge.enable {
    "/var/lib/deluge/backup".d = {
      mode = "0700";
      user = "root";
      group = "root";
    };
  };

  systemd.services.nixos-auto-update = {
    description = "Pull latest NixOS config from Git and rebuild";
    after = [
      "network-online.target"
      "gotify-provision.service"
    ];
    wants = [ "network-online.target" ];
    path = [
      pkgs.gitMinimal
      pkgs.nixos-rebuild
      pkgs.curl
      pkgs.gnutar
      pkgs.gzip
      pkgs.util-linux
    ];
    serviceConfig = {
      Type = "oneshot";
      WorkingDirectory = "/etc/nixos";
      User = "root";
      SupplementaryGroups = [ "gotify-readers" ];
    };
    script = ''
      set -euo pipefail
      TOKEN=$(cat ${config.media-server.gotifyTokenFile} 2>/dev/null || echo "")

      # Skip the whole update while a mover pass holds the lock. ActiveState
      # alone is not enough: the mover may be between systemd start and flock,
      # and the lock is the only race-free test.
      if mountpoint -q ${lib.escapeShellArg ssdPath}; then
        if ! exec 9>${lib.escapeShellArg moverLockFile}; then
          echo "cannot open media-tier lock; deferring auto-update" >&2
          exit 1
        fi
        if ! flock -n 9; then
          echo "media-tier pass active; deferring auto-update to the next timer tick"
          exit 0
        fi
      fi

      git fetch origin
      if ! git diff --quiet HEAD origin/main; then
        # Backup Deluge state before applying any configuration changes.
        # Keep a single backup file; refresh it if it's older than 24 hours.
        # If the existing backup is corrupt, overwrite it regardless of age.
        # Use a temp file and atomic rename to avoid leaving a truncated archive.
        if [ -d /var/lib/deluge/.config/deluge/state ]; then
          BACKUP_DIR="/var/lib/deluge/backup"
          BACKUP_FILE="$BACKUP_DIR/deluge-state.tar.gz"
          TMP_FILE="$BACKUP_DIR/deluge-state.tar.gz.tmp"
          mkdir -p "$BACKUP_DIR"
          refresh=
          if [ ! -f "$BACKUP_FILE" ]; then
            refresh=1
          elif [ -n "$(find "$BACKUP_FILE" -mtime +0 -print -quit 2>/dev/null)" ]; then
            refresh=1
          elif ! gzip -t "$BACKUP_FILE" 2>/dev/null; then
            refresh=1
          fi
          if [ -n "$refresh" ]; then
            tar -czf "$TMP_FILE" -C /var/lib/deluge/.config/deluge state/
            mv -f "$TMP_FILE" "$BACKUP_FILE"
          fi
        fi

        git merge --ff-only origin/main
        if nixos-rebuild switch --no-update-lock-file --flake /etc/nixos; then
          curl -sf -X POST "http://127.0.0.1:6789/message?token=$TOKEN" \
            -F "title=NixOS Build Succeeded" \
            -F "message=System configuration updated successfully" \
            -F "priority=3" >/dev/null 2>&1 || true
        else
          curl -sf -X POST "http://127.0.0.1:6789/message?token=$TOKEN" \
            -F "title=NixOS Build FAILED" \
            -F "message=nixos-rebuild switch failed" \
            -F "priority=5" >/dev/null 2>&1 || true
        fi
      fi
    '';
  };

  systemd.timers.nixos-auto-update = {
    description = "NixOS auto-update check every 5 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };
}
