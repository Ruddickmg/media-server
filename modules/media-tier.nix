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

  gotifyTokenFile = config.media-server.gotifyTokenFile;

  # SMB shares are bind-mounted, so smbstatus reports either the /media union
  # path or these top-level mounts. Both are mapped back to raw SSD paths before
  # comparing them with the mover's hardlink set.
  publicMount = config.media-server.nas.publicMount or "/nas";
  privateMount = config.media-server.nas.privateMount or "/nas-private";

  commonMoverService = {
    description = "Move coldest SSD NAS and media data to the HDD backing pool";
    after = [ "local-fs.target" ];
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
    ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      # Freeing the SSD for downloads is urgent; keep CPU low but do not let
      # relocation compete as idle I/O. Realtime would starve the writers.
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 0;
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
      # ProtectProc/ProcSubset would hide open files that fuser must inspect.
      # The mover writes through the raw SSD/HDD paths, never the union, so
      # its unlinks do not generate union inotify events. smbstatus needs
      # both the public and the private listener's state/lock dirs.
      ReadWritePaths = [
        cfg.ssdPath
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
    # Only SMB-backed groups use the quiet window; finished media is static.
    SETTLE_SECONDS=1
    HDD_MOUNTS=(${lib.escapeShellArgs hddMounts})
    # One worker per configured data disk. With a single HDD this stays serial;
    # adding disks scales relocation without splitting a hardlink group.
    MAX_WORKERS=''${#HDD_MOUNTS[@]}
    [ "$MAX_WORKERS" -lt 1 ] && MAX_WORKERS=1
    declare -A RESERVED_KIB=()
    declare -a ALL_STAGES=() ACTIVE_PIDS=()
    GOTIFY_TOKEN_FILE=${lib.escapeShellArg gotifyTokenFile}
    SNAPRAID_STOPPED_SYNC=0
    SNAPRAID_STOPPED_SCRUB=0
    STAGE_DIR=""

    DRY_RUN=0
    CRITICAL_ONLY=0
    RECOVER_ONLY=0
    for arg in "$@"; do
      case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --critical-only) CRITICAL_ONLY=1 ;;
        --recover-only) RECOVER_ONLY=1 ;;
        *) echo "media-tier: unknown argument: $arg" >&2; exit 2 ;;
      esac
    done
    if [ "$RECOVER_ONLY" = "1" ] && [ "$DRY_RUN" = "1" ]; then
      echo "media-tier: --recover-only cannot be combined with --dry-run" >&2
      exit 2
    fi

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

    notify_move_failure() {
      local reason=$1 group=$2
      log "move failed: $reason (group: $group)"
      notify_gotify "media-tier move failed" "$reason. Group: $group."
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

    # A staged group is journaled before any link is installed. The journal
    # records the target, the staging dir, every relative link, and every SSD
    # source. On the next start a journal means the copy completed and the
    # install can be rolled forward; no journal means rsync was interrupted and
    # the staging dir is safe to delete because every source is still intact.
    write_inflight_journal() {
      local target=$1 stage=$2 tmp=$2/.inflight.tmp r l
      local -n _journal_rels=$3 _journal_srcs=$4
      : > "$tmp" || return 1
      {
        printf 'target\0%s\0' "$target"
        printf 'stage\0%s\0' "$stage"
        for r in "''${_journal_rels[@]}"; do
          printf 'rel\0%s\0' "$r"
        done
        for l in "''${_journal_srcs[@]}"; do
          printf 'src\0%s\0' "$l"
        done
      } > "$tmp" || { rm -f -- "$tmp"; return 1; }
      # syncfs flushes the journal *and* every staged file's data before the
      # first mv. Do not narrow this to a journal-only fsync: a rename alone
      # does not make file contents durable.
      sync -f "$tmp" || { rm -f -- "$tmp"; return 1; }
      mv -f -- "$tmp" "$stage/.inflight" || { rm -f -- "$tmp"; return 1; }
      sync -f "$stage" || return 1
      return 0
    }

    roll_forward_stage() {
      local dir=$1 journal="$1/.inflight"
      local type value target="" stage="" r src d ok
      local i first_inode="" target_inode source_stat target_stat
      local -a rels=() srcs=()
      while IFS= read -r -d "" type && IFS= read -r -d "" value; do
        case "$type" in
          target) target=$value ;;
          stage) stage=$value ;;
          rel) rels+=("$value") ;;
          src) srcs+=("$value") ;;
          *) log "warning: unknown record in $journal; leaving it for inspection"; return 1 ;;
        esac
      done < "$journal"
      if [ "$stage" != "$dir" ] || [ -z "$target" ] \
         || [ "''${#rels[@]}" -eq 0 ] || [ "''${#rels[@]}" -ne "''${#srcs[@]}" ]; then
        log "warning: incomplete journal in $journal; leaving it for inspection"
        return 1
      fi
      ok=0
      for d in "''${HDD_MOUNTS[@]}"; do
        [ "$d" = "$target" ] && ok=1
      done
      if [ "$ok" != "1" ] || ! mountpoint -q "$target"; then
        log "warning: journal target $target is not a configured mounted HDD; leaving $journal"
        return 1
      fi
      for r in "''${rels[@]}"; do
        case "$r" in
          data/*) ;;
          *) log "warning: unsafe relative path in $journal: $r"; return 1 ;;
        esac
        case "/$r/" in
          */../*) log "warning: unsafe relative path in $journal: $r"; return 1 ;;
        esac
      done
      for src in "''${srcs[@]}"; do
        if [[ "$src" != "$SSD/data/"* ]]; then
          log "warning: unsafe source path in $journal: $src"
          return 1
        fi
        case "/$src/" in
          */../*) log "warning: unsafe source path in $journal: $src"; return 1 ;;
        esac
      done
      for r in "''${rels[@]}"; do
        if [ -e "$target/$r" ] || [ -L "$target/$r" ]; then
          if [ -e "$dir/$r" ] || [ -L "$dir/$r" ]; then
            log "warning: both staged and installed copies exist for $r; leaving $journal"
            return 1
          fi
          continue
        fi
        if [ ! -e "$dir/$r" ] && [ ! -L "$dir/$r" ]; then
          log "warning: neither staged nor installed copy exists for $r; leaving $journal"
          return 1
        fi
        if ! mkdir -p -- "$(dirname -- "$target/$r")"; then
          log "warning: cannot create target directory for $r; leaving $journal"
          return 1
        fi
        if ! mv -n -- "$dir/$r" "$target/$r" \
           || [ -e "$dir/$r" ] || [ -L "$dir/$r" ]; then
          log "warning: could not install $r; leaving $journal"
          return 1
        fi
      done
      for i in "''${!rels[@]}"; do
        r="''${rels[$i]}"
        src="''${srcs[$i]}"
        target_inode=$(stat -c '%D:%i' "$target/$r" 2>/dev/null)
        if [ -z "$target_inode" ]; then
          log "warning: installed copy is missing after recovery for $r; leaving $journal"
          return 1
        fi
        if [ -z "$first_inode" ]; then
          first_inode=$target_inode
        elif [ "$target_inode" != "$first_inode" ]; then
          log "warning: installed copy does not preserve hardlinks for $r; leaving $journal"
          return 1
        fi
        source_stat=$(stat -c '%s %Y' "$src" 2>/dev/null)
        target_stat=$(stat -c '%s %Y' "$target/$r" 2>/dev/null)
        if [ -n "$source_stat" ] && [ "$target_stat" != "$source_stat" ]; then
          log "warning: installed copy differs from source for $r; leaving $journal"
          return 1
        fi
      done
      if ! sync -f "$target"; then
        log "warning: could not sync $target; leaving sources and $journal for retry"
        return 1
      fi
      for src in "''${srcs[@]}"; do
        if ! rm -f -- "$src"; then
          log "warning: could not remove source $src; leaving $journal for retry"
          return 1
        fi
      done
      if ! rm -rf -- "$dir"; then
        log "warning: could not remove recovered staging dir $dir"
      fi
      log "rolled forward interrupted group on $target (''${#rels[@]} link(s))"
      return 0
    }

    reconcile_inflight() {
      local d dir rc=0
      for d in "''${HDD_MOUNTS[@]}"; do
        mountpoint -q "$d" || continue
        [ -d "$d/.rsync-partial" ] || continue
        for dir in "$d/.rsync-partial"/media-tier.*; do
          [ -d "$dir" ] || continue
          if [ -e "$dir/.inflight" ]; then
            roll_forward_stage "$dir" || rc=1
          else
            log "removing orphan staging dir $dir"
            rm -rf -- "$dir" \
              || { log "warning: could not remove orphan staging dir $dir"; rc=1; }
          fi
        done
      done
      return "$rc"
    }

    staging_pending() {
      local d dir
      for d in "''${HDD_MOUNTS[@]}"; do
        mountpoint -q "$d" || continue
        for dir in "$d/.rsync-partial"/media-tier.*; do
          [ -d "$dir" ] && return 0
        done
      done
      return 1
    }

    recover_state() {
      if ! reconcile_inflight; then
        log "warning: in-flight group recovery failed"
        return 1
      fi
      return 0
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
      if [ "$RECOVER_ONLY" = "1" ]; then
        log "media-tier lock is held by another pass or a system update; will retry"
        exit 1
      fi
      log "media-tier lock is held by another pass or a system update; exiting"
      exit 0
    fi

    remove_stage() {
      local dir=''${1:-$STAGE_DIR}
      [ -n "$dir" ] || return 0
      if [ -d "$dir" ]; then
        rm -rf -- "$dir" || log "warning: could not remove staging dir $dir"
      fi
      [ "$dir" = "$STAGE_DIR" ] && STAGE_DIR=""
    }

    create_stage() {
      local target=$1
      mkdir -p -- "$target/.rsync-partial" || return 1
      STAGE_DIR=$(mktemp -d "$target/.rsync-partial/media-tier.XXXXXX") || return 1
      ALL_STAGES+=("$STAGE_DIR")
    }

    # SnapRAID uses this marker as a start condition, so a sync/scrub timer
    # cannot begin while a real mover pass is relocating files. The lock is
    # released by the kernel even after SIGKILL, so any marker found after
    # acquiring it is from a dead pass and must not block parity forever.
    cleanup() {
      local dir pid
      for pid in "''${ACTIVE_PIDS[@]}"; do
        kill -TERM "$pid" 2>/dev/null || true
      done
      for pid in "''${ACTIVE_PIDS[@]}"; do
        wait "$pid" 2>/dev/null || true
      done
      ACTIVE_PIDS=()
      rm -f "$ACTIVE_FILE"
      # A journal means sources have not all been removed yet. Keep the whole
      # staging dir so the next start can roll the group forward instead of
      # deleting a half-installed copy.
      for dir in "''${ALL_STAGES[@]}"; do
        if [ -d "$dir" ] && [ -e "$dir/.inflight" ]; then
          log "leaving in-flight staging for recovery: $dir"
          continue
        fi
        remove_stage "$dir"
      done
      ALL_STAGES=()
      STAGE_DIR=""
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

    # Recover a torn pass before reading thresholds. Only staging dirs need
    # the active marker. Dry runs stay read-only.
    if [ "$RECOVER_ONLY" = "1" ] || [ "$DRY_RUN" = "0" ]; then
      if staging_pending; then
        log "recovering an interrupted move"
        printf '%s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" > "$ACTIVE_FILE" \
          || { log "cannot write $ACTIVE_FILE"; exit 1; }
        stop_snapraid
      fi
      if ! recover_state; then
        log "deferring: interrupted state could not be fully recovered"
        exit 1
      fi
      if [ "$RECOVER_ONLY" = "1" ]; then
        log "recovery complete"
        exit 0
      fi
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
        free=$((free - ''${RESERVED_KIB[$d]:-0} - need_kib))
        [ "$free" -ge "$MIN_FREE_KIB" ] || continue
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

    # Queue a candidate after discovering its hardlink group live. Finished
    # media is static; SMB-backed files can still be written and take the
    # careful two-check path in the worker. Return 1 to stop the pass.
    queue_candidate() {
      local key=$1 path=$2 class=$3 phase=$4 seen_name=$5
      local -n seen=$seen_name
      local -a links=()
      local l size_kib target smb=0 group_var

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

      for l in "''${links[@]}"; do
        case "$l" in
          "$SSD/data/nas/"*) smb=1 ;;
        esac
      done

      if [ "$smb" = "1" ]; then
        refresh_smb_active
        for l in "''${links[@]}"; do
          if path_active "$l"; then
            log "skip open: ''${l#"$SSD"/}"
            return 0
          fi
        done
      fi

      # Hardlinks share one size. Round up so target reservation is conservative.
      size_kib=$(stat -c '%s' "''${links[0]}" 2>/dev/null) || return 0
      size_kib=$(( (size_kib + 1023) / 1024 ))

      target=$(pick_target "$size_kib")
      if [ -z "$target" ]; then
        log "no data disk with room for ''${size_kib} KiB; stopping"
        return 1
      fi
      RESERVED_KIB[$target]=$(( ''${RESERVED_KIB[$target]:-0} + size_kib ))

      # Keep the group in a real Bash array so filenames containing newlines
      # survive the trip to a background worker unchanged.
      GROUP_SEQ=$((GROUP_SEQ + 1))
      group_var="READY_GROUP_$GROUP_SEQ"
      declare -ga "$group_var"
      local -n group_dest=$group_var
      group_dest=("''${links[@]}")

      READY_KEYS+=("$key")
      READY_PATHS+=("$path")
      READY_CLASSES+=("$class")
      READY_PHASES+=("$phase")
      READY_GROUPS+=("$group_var")
      READY_SIZES+=("$size_kib")
      READY_TARGETS+=("$target")
      READY_SMB+=("$smb")

      if [ "''${#READY_KEYS[@]}" -ge "$MAX_WORKERS" ]; then
        dispatch_batch || return 1
      fi
      return 0
    }

    # Copy one already-queued group. A worker gets a private staging dir and
    # its own journal; the parent owns the lock and active marker for the whole
    # batch. All durability checks stay on this side of source removal.
    move_candidate_body() {
      local target=$1 stage=$2 class=$3 phase=$4 smb=$5 group_var=$6 size_kib=$7
      local -n group_links=$group_var
      local -a rel=() stat_before=() installed_rels=() rescan=()
      local i l r installed used stat_after source_stat stage_stat target_stat
      local first_inode stage_inode target_inode rollback_failed=0 mismatch=0

      for l in "''${group_links[@]}"; do
        rel+=("''${l#"$SSD"/}")
      done

      # SMB files can still be written. Two checks separated by a short quiet
      # window close the close/reopen race; static media paths skip both.
      if [ "$smb" = "1" ]; then
        refresh_smb_active
        for l in "''${group_links[@]}"; do
          stat_before+=("$(stat -c '%s %Y' "$l" 2>/dev/null)")
        done
        sleep "$SETTLE_SECONDS"
        refresh_smb_active
        for i in "''${!group_links[@]}"; do
          l="''${group_links[$i]}"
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
      fi

      log "moving ''${phase}/''${class}: ''${#group_links[@]} link(s), ''${size_kib} KiB -> $target: ''${rel[0]}"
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

      STAGE_DIR=$stage

      # Copy the whole inode group to a staging directory on the destination
      # disk first. Sources are removed only after every staged link has been
      # installed on the HDD, so an interrupted copy cannot split hardlinks.
      if ! (cd "$SSD" && rsync -axHAXWES --preallocate --relative \
            "''${rel[@]}" "$STAGE_DIR/"); then
        log "staged copy failed; sources left in place"
        remove_stage "$STAGE_DIR"
        return 2
      fi

      first_inode=$(stat -c '%D:%i' "$STAGE_DIR/''${rel[0]}" 2>/dev/null)
      if [ -z "$first_inode" ]; then
        log "staged copy is missing its first link; sources left in place"
        remove_stage "$STAGE_DIR"
        return 2
      fi
      for r in "''${rel[@]}"; do
        stage_inode=$(stat -c '%D:%i' "$STAGE_DIR/$r" 2>/dev/null)
        if [ "$stage_inode" != "$first_inode" ]; then
          log "staged copy did not preserve hardlinks; sources left in place: $r"
          remove_stage "$STAGE_DIR"
          return 2
        fi
        if [ -e "$target/$r" ] || [ -L "$target/$r" ]; then
          log "target already exists; sources left in place: $r"
          remove_stage "$STAGE_DIR"
          return 0
        fi
      done

      for r in "''${rel[@]}"; do
        source_stat=$(stat -c '%s %Y' "$SSD/$r" 2>/dev/null)
        stage_stat=$(stat -c '%s %Y' "$STAGE_DIR/$r" 2>/dev/null)
        if [ -z "$source_stat" ] || [ "$stage_stat" != "$source_stat" ]; then
          log "staged copy differs from source; sources left in place: $r"
          remove_stage "$STAGE_DIR"
          return 2
        fi
      done

      # Re-discover the group after the copy but before any journal or install.
      # A hardlink created while rsync ran must be moved on a later pass, not
      # left behind by removing only the links we knew about.
      mapfile -d "" -t rescan < <(find "$SSD/data" -xdev \
        -path "$SSD/data/torrents/incomplete" -prune -o \
        -samefile "''${group_links[0]}" -print0 2>/dev/null | sort -z)
      if [ "''${#rescan[@]}" -ne "''${#group_links[@]}" ]; then
        mismatch=1
      else
        for i in "''${!group_links[@]}"; do
          if [ "''${rescan[$i]}" != "''${group_links[$i]}" ]; then
            mismatch=1
            break
          fi
        done
      fi
      if [ "$mismatch" = "1" ]; then
        log "hardlink group changed during copy; sources left in place: ''${rel[0]}"
        remove_stage "$STAGE_DIR"
        return 2
      fi

      for r in "''${rel[@]}"; do
        if ! mkdir -p -- "$(dirname -- "$target/$r")"; then
          log "cannot create target directory; sources left in place: $r"
          remove_stage "$STAGE_DIR"
          return 2
        fi
      done

      # From here on the staging dir is journaled. If this pass dies, the next
      # start rolls the group forward instead of deleting a half-installed copy
      # or letting the target-exists check skip the remaining sources forever.
      if ! write_inflight_journal "$target" "$STAGE_DIR" rel group_links; then
        log "cannot persist in-flight journal; sources left in place"
        remove_stage "$STAGE_DIR"
        return 2
      fi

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
          # Keep the journal and staging dir for the next start to retry.
          return 2
        fi
      done

      # Verify the installed HDD paths before any source is removed: every link
      # must exist and still be the same inode group it was in staging.
      first_inode=$(stat -c '%D:%i' "$target/''${rel[0]}" 2>/dev/null)
      if [ -z "$first_inode" ]; then
        log "installed copy is missing its first link; sources and journal kept for recovery"
        return 2
      fi
      for r in "''${rel[@]}"; do
        target_inode=$(stat -c '%D:%i' "$target/$r" 2>/dev/null)
        if [ "$target_inode" != "$first_inode" ]; then
          log "installed copy does not preserve hardlinks; sources and journal kept for recovery: $r"
          return 2
        fi
        source_stat=$(stat -c '%s %Y' "$SSD/$r" 2>/dev/null)
        target_stat=$(stat -c '%s %Y' "$target/$r" 2>/dev/null)
        if [ -z "$source_stat" ] || [ "$target_stat" != "$source_stat" ]; then
          log "installed copy differs from source; sources and journal kept for recovery: $r"
          return 2
        fi
      done

      # The installed HDD copies must be durable before the SSD sources are
      # removed, otherwise a power cut between the two would lose the only copy.
      if ! sync -f "$target"; then
        log "warning: could not sync $target; leaving sources and journal for recovery"
        return 2
      fi

      if ! rm -f -- "''${group_links[@]}"; then
        log "warning: could not remove some source files; installed copies are complete and journal kept for retry"
        return 2
      fi
      for l in "''${group_links[@]}"; do
        if [ -e "$l" ] || [ -L "$l" ]; then
          log "warning: source still present after removal; installed copies are complete and journal kept for retry: $l"
          return 2
        fi
      done

      remove_stage "$STAGE_DIR"
      prune_media_empty
      used=$(usage_pct "$SSD")
      if [ -n "$used" ] && [ "$used" -lt "$LOW" ]; then
        log "SSD at ''${used}%; below stop threshold ''${LOW}%"
        return 1
      fi
      return 0
    }

    move_group_worker() {
      # Do not run the parent's cleanup trap when a background worker exits.
      trap - EXIT TERM INT
      move_candidate_body "$@"
    }

    release_reservation() {
      local target=$1 size_kib=$2 left
      left=$(( ''${RESERVED_KIB[$target]:-0} - size_kib ))
      [ "$left" -lt 0 ] && left=0
      RESERVED_KIB[$target]=$left
    }

    dispatch_batch() {
      local n="''${#READY_KEYS[@]}" i rc stop=0
      local -a pids=() stages=() paths=() targets=() sizes=() groups=()
      [ "$n" -eq 0 ] && return 0
      paths=("''${READY_PATHS[@]}")
      targets=("''${READY_TARGETS[@]}")
      sizes=("''${READY_SIZES[@]}")
      groups=("''${READY_GROUPS[@]}")

      # Dry runs stay in the parent so projected usage remains accurate.
      if [ "$DRY_RUN" = "1" ]; then
        for ((i = 0; i < n; i++)); do
          move_candidate_body "''${targets[$i]}" "" \
            "''${READY_CLASSES[$i]}" "''${READY_PHASES[$i]}" \
            "''${READY_SMB[$i]}" "''${groups[$i]}" "''${sizes[$i]}"
          rc=$?
          release_reservation "''${targets[$i]}" "''${sizes[$i]}"
          [ "$rc" = "1" ] && stop=1
        done
        unset "''${groups[@]}"
        READY_KEYS=() READY_PATHS=() READY_CLASSES=() READY_PHASES=()
        READY_GROUPS=() READY_SIZES=() READY_TARGETS=() READY_SMB=()
        [ "$stop" = "1" ] && return 1
        return 0
      fi

      # Create all staging dirs before launching workers so cleanup knows about
      # every possible journal and no half-launched batch is left behind.
      for ((i = 0; i < n; i++)); do
        if ! create_stage "''${targets[$i]}"; then
          log "cannot create staging dir on ''${targets[$i]}; stopping"
          local j
          for ((j = 0; j < i; j++)); do
            remove_stage "''${stages[$j]}"
          done
          for ((j = 0; j < n; j++)); do
            release_reservation "''${targets[$j]}" "''${sizes[$j]}"
          done
          unset "''${groups[@]}"
          READY_KEYS=() READY_PATHS=() READY_CLASSES=() READY_PHASES=()
          READY_GROUPS=() READY_SIZES=() READY_TARGETS=() READY_SMB=()
          return 1
        fi
        stages[$i]=$STAGE_DIR
      done

      ACTIVE_PIDS=()
      for ((i = 0; i < n; i++)); do
        move_group_worker "''${targets[$i]}" "''${stages[$i]}" \
          "''${READY_CLASSES[$i]}" "''${READY_PHASES[$i]}" \
          "''${READY_SMB[$i]}" "''${groups[$i]}" "''${sizes[$i]}" &
        pids[$i]=$!
        ACTIVE_PIDS+=("''${pids[$i]}")
      done
      READY_KEYS=() READY_PATHS=() READY_CLASSES=() READY_PHASES=()
      READY_GROUPS=() READY_SIZES=() READY_TARGETS=() READY_SMB=()

      for ((i = 0; i < n; i++)); do
        if wait "''${pids[$i]}"; then
          rc=0
        else
          rc=$?
        fi
        release_reservation "''${targets[$i]}" "''${sizes[$i]}"
        case "$rc" in
          0) ;;
          1) stop=1 ;;
          2) notify_move_failure "copy, link verification, or SSD removal failed" "''${paths[$i]#"$SSD"/}" ;;
          *) log "warning: mover worker exited with status $rc"; stop=1 ;;
        esac
      done
      unset "''${groups[@]}"
      ACTIVE_PIDS=()
      [ "$stop" = "1" ] && return 1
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

    # Record why this pass reached the thresholds and started moving data.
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

    # Dry runs are pure inspection: never stop SnapRAID or write the active
    # marker. A real pass writes the marker so parity work cannot begin while
    # files are being relocated.
    if [ "$DRY_RUN" = "0" ]; then
      printf '%s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" > "$ACTIVE_FILE" \
        || { log "cannot write $ACTIVE_FILE"; exit 1; }
      stop_snapraid
    fi
    refresh_smb_active

    declare -A SEEN_PRIMARY=() SEEN_FALLBACK=() FALLBACK_COLLECTED=()
    fallback_entries=()
    declare -a READY_KEYS=() READY_PATHS=() READY_CLASSES=() READY_PHASES=()
    declare -a READY_GROUPS=() READY_SIZES=() READY_TARGETS=() READY_SMB=()
    GROUP_SEQ=0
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

      queue_candidate "$key" "$path" "$class" primary SEEN_PRIMARY || {
        STOPPED=1
        break
      }
    done < <(find "$SSD/data/nas" "$SSD/data/library" "$SSD/data/torrents/complete" \
               "$SSD/data/torrents/xseeds" -xdev -type f \
               -printf '%A@\t%T@\t%D:%i\t%p\0' 2>/dev/null \
             | sort -z -t $'\t' -k1,1n -k3,3 2> >(sort_stderr_filter))

    if [ "$STOPPED" = "0" ]; then
      dispatch_batch || STOPPED=1
    fi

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
        queue_candidate "$key" "$path" never fallback SEEN_FALLBACK || {
          STOPPED=1
          break
        }
      done < <(printf '%s\0' "''${fallback_entries[@]}" \
               | sort -z -t $'\t' -k2,2n 2> >(sort_stderr_filter))
      if [ "$STOPPED" = "0" ]; then
        dispatch_batch || STOPPED=1
      fi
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
      # Retry transient recovery failures after the timer triggers. A
      # successful pass exits cleanly and is not restarted.
      media-tier-recover = commonMoverService // {
        description = "Recover an interrupted SSD-to-HDD tier move";
        unitConfig = commonMoverService.unitConfig // {
          StartLimitBurst = 10;
          StartLimitIntervalSec = 300;
        };
        serviceConfig = commonMoverService.serviceConfig // {
          ExecStart = "${mover}/bin/media-tier --recover-only";
          Restart = "on-failure";
          RestartSec = 30;
        };
      };
    };

    systemd.timers = {
      # Activation starts only this timer, never the recovery service itself.
      # OnActiveSec is relative to timer activation, so installing it during
      # nixos-auto-update cannot immediately collide with the update's mover lock.
      media-tier-recover = {
        description = "Recover an interrupted SSD-to-HDD tier move after boot";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = "1min";
          Persistent = false;
        };
      };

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
