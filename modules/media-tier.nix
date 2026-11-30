{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.media-server.storage;
  tier = cfg.tiering;

  hddMounts = map (d: d.mountPoint) (lib.attrValues cfg.hddDisks);
  minFreeKiB = tier.minFreeGiB * 1024 * 1024;

  # The console connects to 127.0.0.1:58846 in the host namespace. When Deluge
  # is VPN-confined, proxy-deluge forwards that port (the same path the *arr
  # apps and the disk guard use).
  delugeConsole = "${config.services.deluge.package}/bin/deluge-console";
  delugeUser = config.services.deluge.user;
  delugeDataDir = config.services.deluge.dataDir;
  gotifyTokenFile = config.media-server.gotifyTokenFile;

  # SMB shares are bind-mounted, so smbstatus reports either the /media union
  # path or these top-level mounts. Both are mapped back to raw SSD paths before
  # comparing them with the mover's hardlink set.
  publicMount = config.media-server.nas.publicMount or "/nas";
  privateMount = config.media-server.nas.privateMount or "/nas-private";

  commonMoverService = {
    description = "Move coldest SSD NAS and media data to the HDD backing pool";
    after = [
      "deluged.service"
      "proxy-deluge.service"
      "local-fs.target"
    ];
    wants = [ "deluged.service" ];
    unitConfig.ConditionPathIsMountPoint = [
      cfg.ssdPath
      cfg.hddPoolPath
    ];
    path = with pkgs; [
      coreutils
      curl
      findutils
      gawk
      jq
      psmisc
      rsync
      samba
      systemd
      util-linux
      deluge
    ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      UMask = "0002";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictRealtime = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      # Do not add RestrictSUIDSGID (runuser needs setuid) or
      # ProtectProc/ProcSubset (fuser needs the process table).
      # The mover writes through the raw SSD/HDD paths, never the union, so
      # its unlinks do not generate union inotify events. smbstatus needs
      # both the public and the private listener's state/lock dirs.
      ReadWritePaths = [
        cfg.ssdPath
        delugeDataDir
        "/var/lock/samba"
        "/var/lib/samba"
        "/var/cache/samba"
        "/run/samba"
        "/var/lock/samba-private"
        "/var/lib/samba-private"
        "/var/cache/samba-private"
        "/run/samba-private"
      ]
      ++ hddMounts;
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
      ];
    };
  };

  mover = pkgs.writeShellScriptBin "media-tier" ''
    #!/usr/bin/env bash
    set -uo pipefail

    SSD=${lib.escapeShellArg cfg.ssdPath}
    HDD_POOL=${lib.escapeShellArg cfg.hddPoolPath}
    UNIFIED=${lib.escapeShellArg cfg.unifiedPath}
    PUBLIC_MOUNT=${lib.escapeShellArg publicMount}
    PRIVATE_MOUNT=${lib.escapeShellArg privateMount}
    NEVER_GRACE_DAYS=${toString tier.neverAccessedGraceDays}
    HIGH=${toString tier.highPercent}
    CRITICAL=${toString tier.criticalPercent}
    LOW=${toString tier.lowPercent}
    WINDOWS=${lib.escapeShellArg (lib.concatStringsSep "," tier.windowTimes)}
    MIN_FREE_KIB=${toString minFreeKiB}
    # Two short checks separated by this delay close most SMB/Deluge open-file
    # races before a hardlink group is copied to staging.
    SETTLE_SECONDS=5
    HDD_MOUNTS=(${lib.escapeShellArgs hddMounts})
    CONSOLE_CMD="connect 127.0.0.1:58846 localclient deluge;"
    # deluge-console can hang forever on connection/twisted errors. Every call
    # is bounded so a stuck console cannot wedge the pass and leave torrents
    # paused until the next manual intervention. --kill-after guarantees the
    # process dies even if it ignores SIGTERM while holding the daemon socket.
    DELUGE_INFO_TIMEOUT=20
    DELUGE_CMD_TIMEOUT=15
    GOTIFY_TOKEN_FILE=${lib.escapeShellArg gotifyTokenFile}
    DELUGE_TOUCHED=0
    DELUGE_SNAPSHOT_OK=0
    SNAPRAID_STOPPED_SYNC=0
    SNAPRAID_STOPPED_SCRUB=0
    STAGE_DIR=""
    declare -a DELUGE_IDS=() DELUGE_PAUSED_BEFORE=()

    DRY_RUN=0
    CRITICAL_ONLY=0
    for arg in "$@"; do
      case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --critical-only) CRITICAL_ONLY=1 ;;
        *) echo "media-tier: unknown argument: $arg" >&2; exit 2 ;;
      esac
    done

    log() { echo "media-tier: $*" >&2; }

    notify_gotify() {
      local title=$1 message=$2 token
      [ -r "$GOTIFY_TOKEN_FILE" ] || return 0
      token=$(cat "$GOTIFY_TOKEN_FILE" 2>/dev/null || true)
      [ -n "$token" ] || return 0
      curl -sf --connect-timeout 2 -X POST "http://127.0.0.1:6789/message?token=$token" \
        -F "title=$title" -F "message=$message" -F "priority=5" >/dev/null 2>&1 || true
    }

    usage_pct() {
      # GNU df rejects -P together with --output ("mutually exclusive").
      df --output=pcent "$1" 2>/dev/null | awk 'NR==2 {gsub(/%/,""); print $1}'
    }

    # The queue loops stop as soon as the SSD is below the low threshold, which
    # closes the pipe while sort is still writing its remaining output. sort
    # reports that as EPIPE. Drop only that expected message so a genuine sort
    # failure still reaches the journal.
    sort_stderr_filter() {
      gawk '!/Broken pipe/ && $0 != "sort: write error"'
    }

    deluge_cmd() {
      local limit=$1
      shift
      timeout --kill-after=5s -s TERM "''${limit}s" \
        runuser -u ${lib.escapeShellArg delugeUser} -- \
          env HOME=${lib.escapeShellArg delugeDataDir} TERM=dumb NO_COLOR=1 \
        ${lib.escapeShellArg delugeConsole} "$CONSOLE_CMD $*" </dev/null
    }

    # Snapshot torrent IDs and their state before pausing. Only the torrents
    # that were active here may be resumed afterwards; manually paused ones
    # stay paused.
    snapshot_deluge() {
      local output line id="" saw_id=0
      DELUGE_IDS=()
      DELUGE_PAUSED_BEFORE=()
      DELUGE_SNAPSHOT_OK=0
      if [ ! -x ${lib.escapeShellArg delugeConsole} ]; then
        log "deluge-console not found; skipping pause"
        return 0
      fi
      if ! output=$(deluge_cmd "$DELUGE_INFO_TIMEOUT" "info -v" 2>/dev/null); then
        log "warning: could not read Deluge torrent state; leaving torrents untouched"
        return 0
      fi
      # Newer Deluge builds use a compact default info format without ID/State
      # lines. -v restores them; strip any ANSI color codes before parsing.
      output=$(printf '%s\n' "$output" \
        | gawk '{gsub(/\033\[[0-9;]*[A-Za-z]/, ""); print}')
      while IFS= read -r line; do
        line=''${line%$'\r'}
        if [[ "$line" =~ ID:[[:space:]]+([0-9a-fA-F]+)[[:space:]]*$ ]]; then
          id=''${BASH_REMATCH[1]}
          DELUGE_IDS+=("$id")
          saw_id=1
          continue
        fi
        if [[ "$line" =~ (State|Status):[[:space:]]*Paused([[:space:]]|$) ]] && [ -n "$id" ]; then
          DELUGE_PAUSED_BEFORE+=("$id")
        fi
      done <<< "$output"
      if [ "$saw_id" = "0" ]; then
        log "warning: Deluge info did not list torrent IDs; leaving torrents untouched"
        return 0
      fi
      DELUGE_SNAPSHOT_OK=1
    }

    was_paused_before() {
      local id=$1 paused
      for paused in "''${DELUGE_PAUSED_BEFORE[@]}"; do
        [ "$paused" = "$id" ] && return 0
      done
      return 1
    }

    pause_deluge() {
      snapshot_deluge
      [ "$DELUGE_SNAPSHOT_OK" = "1" ] || return 0
      # Set this before pause so a partially successful pause is still restored.
      DELUGE_TOUCHED=1
      if deluge_cmd "$DELUGE_CMD_TIMEOUT" "pause *" >/dev/null 2>&1; then
        log "paused ''${#DELUGE_IDS[@]} Deluge torrent(s) for the move"
      else
        log "warning: could not pause Deluge; will still restore tracked torrents"
      fi
    }

    resume_deluge() {
      [ "$DELUGE_TOUCHED" = "1" ] || return 0
      local id args=()
      for id in "''${DELUGE_IDS[@]}"; do
        was_paused_before "$id" && continue
        args+=("$id")
      done
      if [ "''${#args[@]}" -eq 0 ]; then
        log "no Deluge torrents to resume; manually paused torrents left paused"
      elif deluge_cmd "$DELUGE_CMD_TIMEOUT" "resume ''${args[*]}" >/dev/null 2>&1; then
        log "resumed ''${#args[@]} Deluge torrent(s); manually paused torrents left paused"
      else
        log "warning: could not resume all Deluge torrents"
      fi
      DELUGE_TOUCHED=0
    }

    stop_snapraid() {
      local stopping=0
      if systemctl is-active --quiet snapraid-sync.service; then
        SNAPRAID_STOPPED_SYNC=1
        stopping=1
      fi
      if systemctl is-active --quiet snapraid-scrub.service; then
        SNAPRAID_STOPPED_SCRUB=1
        stopping=1
      fi
      [ "$stopping" = "1" ] || return 0
      log "stopping SnapRAID before moving data"
      systemctl stop snapraid-sync.service snapraid-scrub.service >/dev/null 2>&1 \
        || log "warning: could not stop SnapRAID"
    }

    restart_snapraid() {
      local restarted=0 details=""
      if [ "$SNAPRAID_STOPPED_SYNC" = "1" ]; then
        if systemctl restart snapraid-sync.timer >/dev/null 2>&1; then
          restarted=1
          details="snapraid-sync"
        else
          log "warning: could not restart snapraid-sync.timer"
        fi
        SNAPRAID_STOPPED_SYNC=0
      fi
      if [ "$SNAPRAID_STOPPED_SCRUB" = "1" ]; then
        if systemctl restart snapraid-scrub.timer >/dev/null 2>&1; then
          restarted=1
          [ -n "$details" ] && details="$details and "
          details="''${details}snapraid-scrub"
        else
          log "warning: could not restart snapraid-scrub.timer"
        fi
        SNAPRAID_STOPPED_SCRUB=0
      fi
      if [ "$restarted" = "1" ]; then
        notify_gotify "SnapRAID timer restarted" \
          "media-tier stopped $details mid-run while moving data; restarted its timer because parity work was interrupted."
      fi
    }

    mountpoint -q "$SSD" || { log "$SSD is not a mount point"; exit 0; }
    mountpoint -q "$HDD_POOL" || { log "$HDD_POOL is not a mount point"; exit 0; }

    # The scheduled and critical units share one non-blocking lock. A timer
    # firing while the other pass is running must not kill it mid-copy; the
    # later run simply exits and the next tick will check again. The
    # auto-update and auto-reboot units take the same lock, so a rebuild or
    # kernel reboot cannot run while a pass owns it (and vice versa).
    LOCK_FILE="$SSD/.media-tier.lock"
    ACTIVE_FILE="$SSD/.media-tier.active"
    exec 9>"$LOCK_FILE" || { log "cannot open $LOCK_FILE"; exit 1; }
    if ! flock -n 9; then
      log "media-tier lock is held by another pass or a system update; exiting"
      exit 0
    fi

    remove_stage() {
      [ -n "$STAGE_DIR" ] || return 0
      if [ -d "$STAGE_DIR" ]; then
        rm -rf -- "$STAGE_DIR" || log "warning: could not remove staging dir $STAGE_DIR"
      fi
      STAGE_DIR=""
    }

    # SnapRAID uses this marker as a start condition, so a sync/scrub timer
    # cannot begin while a real mover pass is relocating files. The lock is
    # released by the kernel even after SIGKILL, so any marker found after
    # acquiring it is from a dead pass and must not block parity forever.
    cleanup() {
      rm -f "$ACTIVE_FILE"
      resume_deluge
      remove_stage
      restart_snapraid
    }
    trap cleanup EXIT
    trap 'cleanup; exit 143' TERM
    trap 'cleanup; exit 130' INT

    if [ -e "$ACTIVE_FILE" ]; then
      active_age=0
      active_mtime=$(stat -c '%Y' "$ACTIVE_FILE" 2>/dev/null || echo 0)
      now=$(date +%s 2>/dev/null || echo 0)
      active_age=$((now - active_mtime))
      log "clearing stale $ACTIVE_FILE from a previous pass (age ''${active_age}s)"
      rm -f "$ACTIVE_FILE" || { log "cannot clear $ACTIVE_FILE"; exit 1; }
    fi

    if ! read -r ssd_size_kib ssd_used_kib < <(df -Pk "$SSD" 2>/dev/null | awk 'NR==2 {print $2, $3}'); then
      log "cannot read capacity of $SSD"
      exit 1
    fi
    [ "$ssd_size_kib" -gt 0 ] 2>/dev/null || { log "invalid capacity for $SSD"; exit 1; }
    [ "$ssd_used_kib" -ge 0 ] 2>/dev/null || { log "invalid usage for $SSD"; exit 1; }

    # Pick the data disk with the most free space that can fit the group while
    # still keeping minFreeGiB free. Writing to the disk directly (not the
    # pool) guarantees every hardlink in a media group stays on one filesystem.
    pick_target() {
      local need_kib=$1 best="" best_free=0 free d
      for d in "''${HDD_MOUNTS[@]}"; do
        mountpoint -q "$d" || continue
        free=$(df -Pk "$d" 2>/dev/null | awk 'NR==2 {print $4}')
        [ -n "$free" ] || continue
        [ "$free" -ge $((need_kib + MIN_FREE_KIB)) ] || continue
        if [ "$free" -gt "$best_free" ]; then
          best=$d
          best_free=$free
        fi
      done
      printf '%s' "$best"
    }

    prune_media_empty() {
      # Keep the well-known top-level dirs: library/{movies,tv,music} and
      # torrents/{complete,xseeds}. Only remove empty release/torrent shells.
      # NAS directories are user-facing and are deliberately left alone.
      find "$SSD/data/library" -mindepth 2 -type d -empty -delete 2>/dev/null || true
      find "$SSD/data/torrents/complete" "$SSD/data/torrents/xseeds" \
        -mindepth 1 -type d -empty -delete 2>/dev/null || true
    }

    current_pct() {
      if [ "$DRY_RUN" = "1" ]; then
        printf '%s' "$projected_pct"
      else
        usage_pct "$SSD"
      fi
    }

    # smbstatus reports open files by the path in smb.conf. Map the two SMB
    # listeners (public and private) plus the two bind mounts back to the raw
    # SSD paths the mover scans. Both the reported path and its SSD equivalent
    # are kept so either side of a hardlink set can be matched.
    declare -A SMB_ACTIVE=()
    refresh_smb_active() {
      local config p raw
      SMB_ACTIVE=()
      for config in /etc/samba/smb.conf /etc/samba/smb-private.conf; do
        [ -r "$config" ] || continue
        while IFS= read -r p; do
          [ -n "$p" ] || continue
          case "$p" in
            "$UNIFIED"/data/*)
              raw="$SSD/''${p#"$UNIFIED"/}"
              SMB_ACTIVE["$raw"]=1
              SMB_ACTIVE["$p"]=1
              ;;
            "$PUBLIC_MOUNT"/*)
              raw="$SSD/data/nas/public/''${p#"$PUBLIC_MOUNT"/}"
              SMB_ACTIVE["$raw"]=1
              SMB_ACTIVE["$p"]=1
              ;;
            "$PRIVATE_MOUNT"/*)
              raw="$SSD/data/nas/private/''${p#"$PRIVATE_MOUNT"/}"
              SMB_ACTIVE["$raw"]=1
              SMB_ACTIVE["$p"]=1
              ;;
          esac
        done < <(smbstatus -j -L -s "$config" 2>/dev/null \
                  | jq -r '.open_files // {} | keys[]' 2>/dev/null)
      done
    }

    # True when a raw SSD path (or its union view) is held open by Deluge,
    # Samba, or another process. fuser sees both namespaces because the mover
    # is not restricted with ProcSubset/ProtectProc. SMB checks come first so
    # an open Samba handle is caught even when smbd itself shows up in fuser.
    path_active() {
      local p=$1
      local union_p="$UNIFIED/''${p#"$SSD"/}"
      [ -n "''${SMB_ACTIVE[$p]:-}" ] && return 0
      [ -n "''${SMB_ACTIVE[$union_p]:-}" ] && return 0
      fuser -s "$p" 2>/dev/null && return 0
      fuser -s "$union_p" 2>/dev/null && return 0
      return 1
    }

    # Move one inode group. Return 0 to keep scanning, 1 when the pass reached
    # lowPercent, and 2 when no safe target remains. Both queues share this so
    # the fallback cannot bypass open-file, hardlink, or placement checks.
    move_candidate() {
      local key=$1 path=$2 class=$3 phase=$4 seen_name=$5
      local -n seen=$seen_name
      local -a links rel stat_before=() installed_rels=()
      local i l r installed skip size_kib target used stat_after
      local first_inode stage_inode rollback_failed=0

      [ -n "''${seen[$key]:-}" ] && return 0
      seen[$key]=1

      # Incomplete torrents must stay on the SSD: Deluge finishes downloads
      # there, and moving them would strand active downloads on the HDD.
      case "$path" in
        "$SSD/data/torrents/incomplete"/*) return 0 ;;
      esac

      # Every hardlink to this inode, including library, torrent, and
      # cross-seed copies, moves as one group. Prune incomplete so a link from
      # an active download can never be pulled into the relocation set.
      mapfile -d "" -t links < <(find "$SSD/data" -xdev \
        -path "$SSD/data/torrents/incomplete" -prune -o \
        -samefile "$path" -print0 2>/dev/null | sort -z)
      [ "''${#links[@]}" -gt 0 ] || return 0

      # Samba and other processes may hold either the raw branch path or the
      # union path; path_active checks both and the pass skips open files.
      skip=0
      for l in "''${links[@]}"; do
        if path_active "$l"; then
          log "skip open: ''${l#"$SSD"/}"
          skip=1
          break
        fi
      done
      [ "$skip" = 1 ] && return 0

      size_kib=$(du -ck "''${links[@]}" 2>/dev/null | awk 'END {print $1}')
      [ -n "$size_kib" ] || return 0

      target=$(pick_target "$size_kib")
      if [ -z "$target" ]; then
        log "no data disk with room for ''${size_kib} KiB; stopping"
        return 2
      fi

      rel=()
      for l in "''${links[@]}"; do
        rel+=("''${l#"$SSD"/}")
      done

      # Quiesce: refresh Samba state, require a short quiet interval, then make
      # sure every link is still closed and unchanged immediately before rsync.
      refresh_smb_active
      for l in "''${links[@]}"; do
        stat_before+=("$(stat -c '%s %Y' "$l" 2>/dev/null)")
      done
      sleep "$SETTLE_SECONDS"
      refresh_smb_active
      for i in "''${!links[@]}"; do
        l="''${links[$i]}"
        if path_active "$l"; then
          log "skip recently active: ''${l#"$SSD"/}"
          return 0
        fi
        stat_after=$(stat -c '%s %Y' "$l" 2>/dev/null)
        if [ "$stat_after" != "''${stat_before[$i]}" ]; then
          log "skip changed during quiesce: ''${l#"$SSD"/}"
          return 0
        fi
      done

      log "moving ''${phase}/''${class}: ''${#links[@]} link(s), ''${size_kib} KiB -> $target: ''${rel[0]}"
      if [ "$DRY_RUN" = "1" ]; then
        printf '  %s\n' "''${rel[@]}" >&2
        projected_used_kib=$((projected_used_kib - size_kib))
        [ "$projected_used_kib" -ge 0 ] || projected_used_kib=0
        projected_pct=$((projected_used_kib * 100 / ssd_size_kib))
        if [ "$projected_pct" -lt "$LOW" ]; then
          log "dry run would leave SSD at ''${projected_pct}%; below stop threshold ''${LOW}%"
          return 1
        fi
        return 0
      fi

      # Copy the whole inode group to a staging directory on the destination
      # disk first. Sources are removed only after every staged link has been
      # installed on the HDD, so an interrupted copy cannot split hardlinks.
      mkdir -p -- "$target/.rsync-partial" || {
        log "cannot create staging parent on $target; stopping"
        return 2
      }
      STAGE_DIR=$(mktemp -d "$target/.rsync-partial/media-tier.XXXXXX") || {
        log "cannot create staging dir on $target; stopping"
        return 2
      }

      if ! (cd "$SSD" && rsync -axHAXWES --preallocate --relative \
            "''${rel[@]}" "$STAGE_DIR/"); then
        log "staged copy failed; sources left in place"
        remove_stage
        return 2
      fi

      first_inode=$(stat -c '%D:%i' "$STAGE_DIR/''${rel[0]}" 2>/dev/null)
      if [ -z "$first_inode" ]; then
        log "staged copy is missing its first link; sources left in place"
        remove_stage
        return 2
      fi
      for r in "''${rel[@]}"; do
        stage_inode=$(stat -c '%D:%i' "$STAGE_DIR/$r" 2>/dev/null)
        if [ "$stage_inode" != "$first_inode" ]; then
          log "staged copy did not preserve hardlinks; sources left in place: $r"
          remove_stage
          return 2
        fi
        if [ -e "$target/$r" ] || [ -L "$target/$r" ]; then
          log "target already exists; sources left in place: $r"
          remove_stage
          return 0
        fi
      done

      for r in "''${rel[@]}"; do
        if ! mkdir -p -- "$(dirname -- "$target/$r")"; then
          log "cannot create target directory; sources left in place: $r"
          remove_stage
          return 2
        fi
      done

      for r in "''${rel[@]}"; do
        if mv -n -- "$STAGE_DIR/$r" "$target/$r" \
           && [ ! -e "$STAGE_DIR/$r" ] && [ ! -L "$STAGE_DIR/$r" ]; then
          installed_rels+=("$r")
        else
          log "install failed; rolling group back: $r"
          for installed in "''${installed_rels[@]}"; do
            if [ -e "$target/$installed" ] && [ ! -e "$STAGE_DIR/$installed" ]; then
              mv -f -- "$target/$installed" "$STAGE_DIR/$installed" \
                || { log "warning: rollback failed for $installed"; rollback_failed=1; }
            fi
          done
          [ "$rollback_failed" = "1" ] && log "warning: staged copies remain under $STAGE_DIR"
          remove_stage
          return 2
        fi
      done

      remove_stage

      if ! rm -f -- "''${links[@]}"; then
        log "warning: could not remove some source files; installed HDD copies are complete"
        return 2
      fi

      prune_media_empty
      used=$(usage_pct "$SSD")
      if [ -n "$used" ] && [ "$used" -lt "$LOW" ]; then
        log "SSD at ''${used}%; below stop threshold ''${LOW}%"
        return 1
      fi
      return 0
    }

    # One coldest-first queue covers NAS and media. Files with atime > mtime
    # were read after their last write and have no age gate. Files with
    # atime <= mtime look never accessed since their last write; relatime and
    # whole-second timestamps make that an approximation, so they get a grace
    # period based on mtime before they enter the normal queue.
    never_grace_cutoff=$(date -d "-$NEVER_GRACE_DAYS days" +%s 2>/dev/null) || {
      log "cannot compute never-accessed grace cutoff"
      exit 1
    }

    used=$(usage_pct "$SSD")
    [ -n "$used" ] || { log "cannot read usage of $SSD"; exit 1; }
    if [ "$used" -lt "$HIGH" ]; then
      log "SSD at ''${used}% (start threshold ''${HIGH}%); nothing to do"
      exit 0
    fi
    if [ "$CRITICAL_ONLY" = "1" ] && [ "$used" -lt "$CRITICAL" ]; then
      log "SSD at ''${used}% (critical threshold ''${CRITICAL}%); deferring to scheduled window $WINDOWS"
      exit 0
    fi

    # Dry runs do not free space, so project usage instead of re-reading df.
    projected_used_kib=$ssd_used_kib
    projected_pct=$((projected_used_kib * 100 / ssd_size_kib))

    # Log why this pass runs before touching Deluge, so a hung pause/resume is
    # always attributable to a pass that reached a threshold.
    start_reason="scheduled window"
    [ "$CRITICAL_ONLY" = "1" ] && start_reason="critical fill guard"
    if [ "$DRY_RUN" = "1" ]; then
      if [ "$CRITICAL_ONLY" = "1" ]; then
        log "dry run at ''${used}% (critical ''${CRITICAL}%); previewing coldest NAS and media data"
      else
        log "dry run at ''${used}% (window $WINDOWS); previewing coldest NAS and media data"
      fi
    else
      if [ "$CRITICAL_ONLY" = "1" ]; then
        log "SSD at ''${used}% (critical ''${CRITICAL}%); moving coldest NAS and media data now"
      else
        log "SSD at ''${used}% (window $WINDOWS); moving coldest NAS and media data"
      fi
      notify_gotify "media-tier started" \
        "SSD at ''${used}% (''${start_reason}); moving coldest NAS and media data."
    fi

    # Dry runs are pure inspection: never touch Deluge, SnapRAID, or the
    # active marker. A real pass writes the marker before pausing so parity
    # work cannot begin while files are being relocated.
    if [ "$DRY_RUN" = "0" ]; then
      printf '%s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" > "$ACTIVE_FILE" \
        || { log "cannot write $ACTIVE_FILE"; exit 1; }
      stop_snapraid
      pause_deluge
    fi
    refresh_smb_active

    declare -A SEEN_PRIMARY=() SEEN_FALLBACK=() FALLBACK_COLLECTED=()
    fallback_entries=()
    STOPPED=0

    while IFS= read -r -d "" entry; do
      atime=''${entry%%$'\t'*}
      rest=''${entry#*$'\t'}
      mtime=''${rest%%$'\t'*}
      rest=''${rest#*$'\t'}
      key=''${rest%%$'\t'*}
      path=''${rest#*$'\t'}
      atime=''${atime%.*}
      mtime=''${mtime%.*}

      [ -f "$path" ] || continue

      if [ "$atime" -le "$mtime" ]; then
        class=never
        if [ "$mtime" -gt "$never_grace_cutoff" ]; then
          # Keep grace-protected files aside. If the normal queue cannot get
          # the SSD below LOW, they move by age (oldest mtime first) instead of
          # leaving the drive under pressure.
          if [ -z "''${FALLBACK_COLLECTED[$key]:-}" ]; then
            FALLBACK_COLLECTED[$key]=1
            fallback_entries+=("$entry")
          fi
          continue
        fi
      else
        class=accessed
      fi

      move_candidate "$key" "$path" "$class" primary SEEN_PRIMARY
      case $? in
        0) ;;
        *) STOPPED=1; break ;;
      esac
    done < <(find "$SSD/data/nas" "$SSD/data/library" "$SSD/data/torrents/complete" \
               "$SSD/data/torrents/xseeds" -xdev -type f \
               -printf '%A@\t%T@\t%D:%i\t%p\0' 2>/dev/null \
             | sort -z -t $'\t' -k1,1n -k3,3 2> >(sort_stderr_filter))

    used_now=$(current_pct)
    if [ "$STOPPED" = "0" ] && [ "''${#fallback_entries[@]}" -gt 0 ] \
       && [ -n "$used_now" ] && [ "$used_now" -ge "$LOW" ]; then
      log "normal queue exhausted at ''${used_now}%; falling back to file age"
      while IFS= read -r -d "" entry; do
        atime=''${entry%%$'\t'*}
        rest=''${entry#*$'\t'}
        mtime=''${rest%%$'\t'*}
        rest=''${rest#*$'\t'}
        key=''${rest%%$'\t'*}
        path=''${rest#*$'\t'}
        [ -f "$path" ] || continue
        move_candidate "$key" "$path" never fallback SEEN_FALLBACK
        case $? in
          0) ;;
          *) STOPPED=1; break ;;
        esac
      done < <(printf '%s\0' "''${fallback_entries[@]}" \
               | sort -z -t $'\t' -k2,2n 2> >(sort_stderr_filter))
    elif [ "''${#fallback_entries[@]}" -gt 0 ] && [ "$STOPPED" = "0" ]; then
      log "left ''${#fallback_entries[@]} grace-protected file(s) untouched"
    fi

    if [ "$DRY_RUN" = "1" ]; then
      log "dry run complete; would leave SSD at ''${projected_pct}%"
    else
      final_pct=$(usage_pct "$SSD")
      log "finished; SSD at ''${final_pct:-unknown}% after ''${SECONDS}s"
      notify_gotify "media-tier finished" \
        "Move complete in ''${SECONDS}s; SSD at ''${final_pct:-unknown}% after moving coldest NAS and media data."
    fi
  '';
in
{
  config = lib.mkIf (cfg.enable && tier.enable) {
    systemd.services = {
      media-tier = commonMoverService // {
        description = "SSD-to-HDD tier mover (scheduled window)";
        serviceConfig = commonMoverService.serviceConfig // {
          ExecStart = "${mover}/bin/media-tier";
        };
      };
      media-tier-critical = commonMoverService // {
        description = "SSD-to-HDD tier mover (critical fill guard)";
        serviceConfig = commonMoverService.serviceConfig // {
          ExecStart = "${mover}/bin/media-tier --critical-only";
        };
      };
    };

    systemd.timers = {
      media-tier = {
        description = "SSD-to-HDD tier mover (scheduled window)";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = map (t: "*-*-* ${t}:00") tier.windowTimes;
          # A missed nightly window is skipped, never replayed during the day.
          Persistent = false;
        };
      };
      media-tier-critical = {
        description = "SSD-to-HDD tier mover (critical fill guard)";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Offset from the hour so :00 windows and SnapRAID never collide.
          OnCalendar = "*:1/${toString tier.checkIntervalMinutes}";
          Persistent = false;
        };
      };
    };

    # Expose the mover so the README's dry-run step works without digging the
    # store path out of systemd.
    environment.systemPackages = [ mover ];
  };
}
