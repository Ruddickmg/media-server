{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.media-server.autoReboot;

  # Reuse the mover lock (see modules/auto-update.nix). Only guard when the
  # tiered storage module is loaded, so the ReadWritePaths entry below cannot
  # reference a mount point that does not exist.
  moverGuardEnable = config.media-server.storage.enable or false;
  ssdPath = config.media-server.storage.ssdPath or "/mnt/ssd";
  moverLockFile = "${ssdPath}/.media-tier.lock";

  moverGuard = lib.optionalString moverGuardEnable ''
    if ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg ssdPath}; then
      if ! exec 9>${lib.escapeShellArg moverLockFile}; then
        echo "cannot open media-tier lock; deferring reboot" >&2
        exit 1
      fi
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        echo "media-tier pass active; deferring reboot to the next daily check"
        exit 0
      fi
    fi
  '';

  moverLockHold = lib.optionalString moverGuardEnable ''
    # Keep the mover lock held through the reboot notice window so a timer
    # cannot start a pass that the reboot would then interrupt. systemd stops
    # this sleep when the shutdown begins.
    ${pkgs.coreutils}/bin/sleep 120
  '';
in
{
  options.media-server.autoReboot = {
    rebootHour = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "Hour of the day (local time) to check for and apply a reboot";
    };
  };

  config.systemd.services.nixos-auto-reboot = {
    description = "Reboot if kernel/initrd changed since last boot";
    serviceConfig = {
      Type = "oneshot";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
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
      ReadWritePaths = [
        "/run/booted-system"
        "/nix/var/nix/profiles/system"
      ]
      ++ lib.optional moverGuardEnable ssdPath;
    };
    script = ''
      set -euo pipefail

      ${moverGuard}

      booted="$(${pkgs.coreutils}/bin/readlink /run/booted-system/{initrd,kernel,kernel-modules})"
      built="$(${pkgs.coreutils}/bin/readlink /nix/var/nix/profiles/system/{initrd,kernel,kernel-modules})"

      if [ "$booted" != "$built" ]; then
        ${pkgs.systemd}/bin/shutdown -r +1 "Rebooting to apply kernel/initrd update"
        ${moverLockHold}
      fi
    '';
  };

  config.systemd.timers.nixos-auto-reboot = {
    description = "Daily reboot check at ${toString cfg.rebootHour}:00";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* ${lib.fixedWidthString 2 "0" (toString cfg.rebootHour)}:00:00";
      Persistent = true;
    };
  };
}
