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

  # Query the daemon through Deluge's own client library instead of parsing the
  # human-readable console output: info -d truncates long file names and its
  # directory indentation is ambiguous. The console is still used for pause and
  # resume actions, but every call (including these queries) is timeout-bound.
  delugePy = pkgs.python3.withPackages (ps: [
    ps.twisted
    ps.rencode
    ps.pyopenssl
    ps.service-identity
  ]);
  delugeSite = "${config.services.deluge.package}/${pkgs.python3.sitePackages}";
  delugeMapScript = pkgs.writeText "media-tier-deluge-map.py" ''
    import json
    import os
    import sys

    sys.path.insert(0, "${delugeSite}")

    from twisted.internet import reactor

    STATUS_KEYS = ['state', 'download_location', 'files', 'name']
    RESULT = 1

    def finish(code):
        global RESULT
        RESULT = code
        if reactor.running:
            reactor.stop()

    def fail(message):
        sys.stderr.write('media-tier deluge map: ' + message + chr(10))
        finish(1)

    def canonical(path, branches, unified):
        path = os.path.normpath(path)
        for branch in branches:
            if path == branch or path.startswith(branch + os.sep):
                return os.path.normpath(unified + path[len(branch):])
        if path == unified or path.startswith(unified + os.sep):
            return path
        return path

    def query():
        from deluge.ui.client import client
        reactor.callLater(12, lambda: fail('timed out'))

        def connected(_):
            return client.core.get_torrents_status({}, STATUS_KEYS)

        def on_status(status):
            mode = sys.argv[1]
            if mode == 'snapshot':
                payload = json.dumps(
                    status, sort_keys=True, ensure_ascii=False, default=str
                ).encode('utf-8', 'surrogateescape')
                sys.stdout.buffer.write(payload + b'\n')
                finish(0)
                return
            ids = []
            with open(sys.argv[2], 'r', encoding='utf-8') as handle:
                for line in handle:
                    line = line.strip()
                    if line:
                        ids.append(line)
            not_paused = [
                torrent_id
                for torrent_id in ids
                if status.get(torrent_id, {}).get('state') != 'Paused'
            ]
            if not_paused:
                sys.stdout.write(chr(10).join(not_paused) + chr(10))
            finish(0)

        def on_error(reason):
            sys.stderr.write(str(reason) + chr(10))
            finish(1)

        d = client.connect('127.0.0.1', 58846, 'localclient', 'deluge')
        d.addCallback(connected)
        d.addCallbacks(on_status, on_error)

    def match():
        global RESULT
        status_path = sys.argv[2]
        unified = sys.argv[3]
        branches = sys.argv[4:]
        with open(status_path, 'r', encoding='utf-8', errors='surrogateescape') as handle:
            status = json.load(handle)
        candidates = set()
        raw = sys.stdin.buffer.read()
        for item in raw.split(b'\0'):
            if not item:
                continue
            path = item.decode('utf-8', 'surrogateescape')
            if not os.path.isabs(path):
                fail('relative link path: ' + path)
                return
            candidates.add(canonical(path, branches, unified))
        matches = set()
        unreliable = False
        for torrent_id, info in status.items():
            base = info.get('download_location') or info.get('save_path')
            files = info.get('files')
            if not isinstance(base, str) or not base or not isinstance(files, list) or not files:
                unreliable = True
                continue
            for entry in files:
                rel = entry.get('path') if isinstance(entry, dict) else entry
                if not isinstance(rel, str) or not rel:
                    unreliable = True
                    continue
                if canonical(os.path.join(base, rel), branches, unified) in candidates:
                    matches.add(torrent_id)
        if unreliable:
            # Fail closed: an unknown file layout means the index is incomplete.
            fail('incomplete torrent file data')
            return
        if matches:
            sys.stdout.write(chr(10).join(sorted(matches)) + chr(10))
        RESULT = 0

    def main():
        if len(sys.argv) < 2:
            fail('missing mode')
            return
        if sys.argv[1] == 'match':
            if len(sys.argv) < 4:
                fail('match needs a status file and union path')
                return
            match()
            return
        if sys.argv[1] not in ('snapshot', 'verify'):
            fail('unknown mode: ' + sys.argv[1])
            return
        if sys.argv[1] == 'verify' and len(sys.argv) < 3:
            fail('verify needs an ID file')
            return
        query()
        reactor.run()

    main()
    sys.exit(RESULT)
  '';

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
      delugePy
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
    DELUGE_DATA_DIR=${lib.escapeShellArg delugeDataDir}
    RESUME_FILE="$DELUGE_DATA_DIR/.media-tier-resume"
    DELUGE_MAP_SCRIPT=${lib.escapeShellArg delugeMapScript}
    DELUGE_PYTHON=${lib.escapeShellArg "${delugePy}/bin/python3"}
    DELUGE_STATUS_FILE=""
    DELUGE_TOUCHED=0
    DELUGE_SNAPSHOT_OK=0
    DELUGE_CONNECTED=0
    DELUGE_MAP_OK=0
    SNAPRAID_STOPPED_SYNC=0
    SNAPRAID_STOPPED_SCRUB=0
    STAGE_DIR=""
    declare -a DELUGE_IDS=() GROUP_PAUSED_IDS=()
    declare -A DELUGE_MANUAL_PAUSED=() DELUGE_PAUSED_BY_MOVER=()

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

    deluge_cmd() {
      local limit=$1
      shift
      timeout --kill-after=5s -s TERM "''${limit}s" \
        runuser -u ${lib.escapeShellArg delugeUser} -- \
          env HOME="$DELUGE_DATA_DIR" TERM=dumb NO_COLOR=1 \
        ${lib.escapeShellArg delugeConsole} "$CONSOLE_CMD $*" </dev/null
    }

    # The structured query uses the same bounded timeout as info calls. It runs
    # as the caller (not through runuser) because it only reads a store path and
    # connects to the daemon socket; this avoids private /tmp permission issues.
    deluge_map_cmd() {
      timeout --kill-after=5s -s TERM "''${DELUGE_INFO_TIMEOUT}s" \
        env HOME="$DELUGE_DATA_DIR" TERM=dumb NO_COLOR=1 \
        "$DELUGE_PYTHON" "$DELUGE_MAP_SCRIPT" "$@"
    }

    # Refresh the path index without changing the pass-start manual-pause set.
    # Called before each group so a torrent added or paused during a long pass
    # cannot be missed or accidentally resumed.
    refresh_deluge_status() {
      local status_file
      DELUGE_MAP_OK=0
      status_file=$(mktemp) || { log "cannot create Deluge status temp file"; return 1; }
      if ! deluge_map_cmd snapshot > "$status_file" 2>/dev/null; then
        log "warning: could not read Deluge torrent state"
        rm -f -- "$status_file"
        return 1
      fi
      DELUGE_CONNECTED=1
      if ! jq -e 'type == "object"' "$status_file" >/dev/null 2>&1; then
        log "warning: could not parse Deluge torrent state"
        rm -f -- "$status_file"
        return 1
      fi
      mapfile -t DELUGE_IDS < <(jq -r 'keys[]' "$status_file" 2>/dev/null)
      [ -n "$DELUGE_STATUS_FILE" ] && rm -f -- "$DELUGE_STATUS_FILE"
      DELUGE_STATUS_FILE=$status_file
      DELUGE_MAP_OK=1
      return 0
    }

    # Snapshot torrent state and file layout once per pass. The saved status
    # file is used to map a link group back to every torrent that owns one of
    # its paths, including cross-seeds. Manually paused torrents are remembered
    # so they are never resumed after a mover pause.
    snapshot_deluge() {
      local id state
      DELUGE_IDS=()
      DELUGE_MANUAL_PAUSED=()
      DELUGE_SNAPSHOT_OK=0
      DELUGE_CONNECTED=0
      DELUGE_MAP_OK=0
      if ! refresh_deluge_status; then
        return 1
      fi
      while IFS=$'\t' read -r id state; do
        [ -n "$id" ] || continue
        [ "$state" = "Paused" ] && DELUGE_MANUAL_PAUSED["$id"]=1
      done < <(jq -r 'to_entries[] | [.key, (.value.state // "")] | @tsv' "$DELUGE_STATUS_FILE" 2>/dev/null)
      DELUGE_SNAPSHOT_OK=1
      return 0
    }

    # Map the raw SSD links of one group to every Deluge torrent with a file at
    # any of those paths. Any nonzero exit means no trustworthy ID mapping is
    # available, so the caller pauses every active torrent for this group.
    deluge_ids_for_links() {
      local rc=0
      if [ "$DELUGE_MAP_OK" != "1" ] || [ -z "$DELUGE_STATUS_FILE" ]; then
        return 2
      fi
      local output
      output=$(
        printf '%s\0' "$@" \
          | deluge_map_cmd match "$DELUGE_STATUS_FILE" "$UNIFIED" "$SSD" "''${HDD_MOUNTS[@]}" 2>/dev/null
      ) || rc=$?
      [ "$rc" = "0" ] || return "$rc"
      GROUP_PAUSED_IDS=()
      if [ -n "$output" ]; then
        mapfile -t GROUP_PAUSED_IDS <<< "$output"
      fi
      return 0
    }

    # List active torrents from the current status index. The caller refreshes
    # the index first; refreshing in a command substitution would discard the
    # new status path and leave the caller pointing at a removed temp file.
    deluge_active_ids() {
      local active
      if [ -z "$DELUGE_STATUS_FILE" ] || [ ! -r "$DELUGE_STATUS_FILE" ]; then
        log "warning: no current Deluge status file; cannot list active torrents"
        return 1
      fi
      if ! active=$(jq -r 'to_entries[] | select(.value.state != "Paused") | .key' \
                       "$DELUGE_STATUS_FILE" 2>/dev/null); then
        log "warning: could not parse refreshed Deluge state"
        return 1
      fi
      [ -n "$active" ] && printf '%s\n' "$active"
      return 0
    }

    verify_deluge_paused() {
      local ids_file output id
      [ "$#" -gt 0 ] || return 0
      ids_file=$(mktemp) || { log "cannot create Deluge ID temp file"; return 1; }
      printf '%s\n' "$@" > "$ids_file"
      if ! output=$(deluge_map_cmd verify "$ids_file" 2>/dev/null); then
        log "warning: could not verify Deluge pause state"
        rm -f -- "$ids_file"
        return 1
      fi
      rm -f -- "$ids_file"
      if [ -n "$output" ]; then
        while IFS= read -r id; do
          [ -n "$id" ] || continue
          log "warning: Deluge torrent $id is still active; not moving this group"
        done <<< "$output"
        return 1
      fi
      return 0
    }

    # Keep failure notices useful without dumping hundreds of fallback names
    # into Gotify. Torrent names come from the structured status snapshot.
    deluge_torrent_names() {
      local id name total shown
      local -a names=()
      total=''${#GROUP_PAUSED_IDS[@]}
      [ "$total" -gt 0 ] || return 1
      for id in "''${GROUP_PAUSED_IDS[@]}"; do
        [ "''${#names[@]}" -lt 3 ] || break
        name=$(jq -r --arg id "$id" '.[$id].name // empty' "$DELUGE_STATUS_FILE" 2>/dev/null)
        [ -n "$name" ] || name=$id
        names+=("$name")
      done
      shown=''${#names[@]}
      if [ "$total" -gt "$shown" ]; then
        names+=("and $((total - shown)) more")
      fi
      local IFS=', '
      printf '%s' "''${names[*]}"
      return 0
    }

    notify_move_failure() {
      local reason=$1 group=$2 names detail
      detail="group: $group"
      if names=$(deluge_torrent_names); then
        detail="$detail; torrents: $names"
      fi
      log "move failed: $reason ($detail)"
      notify_gotify "media-tier move failed" "$reason. $detail."
    }

    # The resume list must survive a power cut, because the in-memory snapshot
    # is lost if the mover is killed after pausing. It lives beside Deluge's
    # state so it is available before the daemon (and the mover) start again.
    clear_resume_file() {
      rm -f -- "$RESUME_FILE" || return 1
      sync -f "$DELUGE_DATA_DIR" || return 1
      return 0
    }

    write_resume_file() {
      local tmp
      tmp=$(mktemp "$DELUGE_DATA_DIR/.media-tier-resume.XXXXXX") || return 1
      if [ "$#" -gt 0 ]; then
        printf '%s\n' "$@" > "$tmp" || { rm -f -- "$tmp"; return 1; }
      else
        : > "$tmp" || { rm -f -- "$tmp"; return 1; }
      fi
      # Sync the contents and the rename before pausing so a crash can never
      # leave torrents paused without a durable list to resume them.
      sync -f "$tmp" || { rm -f -- "$tmp"; return 1; }
      mv -f -- "$tmp" "$RESUME_FILE" || { rm -f -- "$tmp"; return 1; }
      sync -f "$DELUGE_DATA_DIR" || return 1
      return 0
    }

    # Pause only previously active torrents in this group. The durable list is
    # written before the pause so a crash at any later point can be recovered.
    # Verification is fail closed: a group is not moved until every targeted
    # torrent reports Paused. Return 3 when a user resumed a torrent that was
    # paused before the pass: the group is left in place instead of overriding
    # the user's latest choice.
    pause_deluge_ids() {
      local -a requested=("$@") args=() all=()
      local id state is_arg arg
      if [ -z "$DELUGE_STATUS_FILE" ] || [ ! -r "$DELUGE_STATUS_FILE" ]; then
        log "warning: no current Deluge status file; refusing to pause"
        return 1
      fi
      for id in "''${requested[@]}"; do
        [ -n "$id" ] || continue
        state=$(jq -r --arg id "$id" '.[$id].state // empty' "$DELUGE_STATUS_FILE" 2>/dev/null)
        if [ -n "''${DELUGE_MANUAL_PAUSED[$id]:-}" ]; then
          # It was paused before the pass. If it is active now the user resumed
          # it during the pass; moving its group would touch live data.
          if [ "$state" = "Paused" ] || [ -z "$state" ]; then
            continue
          fi
          log "warning: torrent $id was resumed after the pass snapshot; deferring this group"
          return 3
        fi
        if [ -n "''${DELUGE_PAUSED_BY_MOVER[$id]:-}" ]; then
          # A torrent we already paused can be resumed by the user before a
          # later cross-seed group shares its inode. Pause it again; it stays
          # in the durable list and is restored after this group.
          [ "$state" = "Paused" ] && continue
          args+=("$id")
          continue
        fi
        # A torrent paused after the pass snapshot was paused by the user, not
        # by us; record it and never resume it.
        if [ "$state" = "Paused" ]; then
          DELUGE_MANUAL_PAUSED["$id"]=1
          continue
        fi
        # A missing state is still targeted: pause attempts are verified, and a
        # torrent that does not report Paused afterwards blocks only this group.
        args+=("$id")
      done
      [ "''${#args[@]}" -gt 0 ] || return 0

      for id in "''${!DELUGE_PAUSED_BY_MOVER[@]}"; do
        is_arg=0
        for arg in "''${args[@]}"; do
          [ "$arg" = "$id" ] && { is_arg=1; break; }
        done
        [ "$is_arg" = "0" ] && all+=("$id")
      done
      all+=("''${args[@]}")
      if ! write_resume_file "''${all[@]}"; then
        log "cannot persist the Deluge resume list; deferring without pausing"
        return 1
      fi
      for id in "''${args[@]}"; do
        DELUGE_PAUSED_BY_MOVER["$id"]=1
      done
      DELUGE_TOUCHED=1
      if ! deluge_cmd "$DELUGE_CMD_TIMEOUT" "pause ''${args[*]}" >/dev/null 2>&1; then
        log "warning: could not pause Deluge; will still restore tracked torrents"
      fi
      if ! verify_deluge_paused "''${args[@]}"; then
        return 1
      fi
      log "paused ''${#args[@]} Deluge torrent(s) linked to this group"
      return 0
    }

    # Pause one group and immediately undo a partial pause when verification
    # fails. Return 1 when the candidate can safely be skipped; return 2 when a
    # partial pause could not be restored and the pass should stop so cleanup
    # retries promptly instead of leaving torrents paused for hours.
    pause_group_ids() {
      local rc=0
      pause_deluge_ids "$@" || rc=$?
      case "$rc" in
        0|3) return "$rc" ;;
      esac
      if resume_deluge_ids "$@"; then
        return 1
      fi
      log "warning: could not restore Deluge torrents after a failed pause"
      return 2
    }

    # Used when the path index is incomplete: pause every torrent that is active
    # right now, then resume exactly those after this group finishes.
    pause_deluge_all() {
      local output rc=0
      local -a ids=()
      if ! refresh_deluge_status; then
        log "warning: cannot refresh Deluge state; not moving this group"
        return 1
      fi
      if ! output=$(deluge_active_ids); then
        log "warning: cannot enumerate active Deluge torrents; not moving this group"
        return 1
      fi
      if [ -n "$output" ]; then
        mapfile -t ids <<< "$output"
      fi
      GROUP_PAUSED_IDS=("''${ids[@]}")
      pause_group_ids "''${ids[@]}" || rc=$?
      return "$rc"
    }

    resume_deluge_ids() {
      [ "$DELUGE_TOUCHED" = "1" ] || return 0
      local -a scoped=("$@") args=() remaining=()
      local id scope_id resume_all=0 match
      [ "''${#scoped[@]}" -eq 0 ] && resume_all=1
      for id in "''${!DELUGE_PAUSED_BY_MOVER[@]}"; do
        match=0
        if [ "$resume_all" = "0" ]; then
          for scope_id in "''${scoped[@]}"; do
            [ "$scope_id" = "$id" ] && { match=1; break; }
          done
        else
          match=1
        fi
        if [ "$match" = "1" ]; then
          args+=("$id")
        else
          remaining+=("$id")
        fi
      done
      [ "''${#args[@]}" -gt 0 ] || return 0
      if ! deluge_cmd "$DELUGE_CMD_TIMEOUT" "resume ''${args[*]}" >/dev/null 2>&1; then
        log "warning: could not resume ''${#args[@]} Deluge torrent(s); leaving $RESUME_FILE for recovery"
        return 1
      fi
      for id in "''${args[@]}"; do
        unset "DELUGE_PAUSED_BY_MOVER[$id]"
      done
      log "resumed ''${#args[@]} Deluge torrent(s); manually paused torrents left paused"
      if [ "''${#DELUGE_PAUSED_BY_MOVER[@]}" -eq 0 ]; then
        DELUGE_TOUCHED=0
        clear_resume_file || log "warning: could not clear $RESUME_FILE"
      else
        write_resume_file "''${remaining[@]}" \
          || log "warning: could not update $RESUME_FILE after resume"
      fi
      return 0
    }

    resume_deluge() {
      resume_deluge_ids
    }

    # Recover the pre-pause list after an interrupted pass. Only torrents that
    # are still present and still paused are resumed, so stale entries for
    # already-running (or removed) torrents are ignored.
    recover_deluge_resume() {
      [ -e "$RESUME_FILE" ] || return 0
      local -a saved=() args=()
      local id state
      if ! mapfile -t saved < "$RESUME_FILE"; then
        log "warning: cannot read $RESUME_FILE; leaving it in place"
        return 1
      fi
      for id in "''${saved[@]}"; do
        [ -n "$id" ] || continue
        if [[ ! "$id" =~ ^[0-9a-fA-F]+$ ]]; then
          log "warning: invalid torrent ID in $RESUME_FILE; leaving it in place"
          return 1
        fi
      done
      if ! snapshot_deluge; then
        log "warning: cannot reach Deluge; leaving $RESUME_FILE for recovery"
        return 1
      fi
      for id in "''${saved[@]}"; do
        [ -n "$id" ] || continue
        state=$(jq -r --arg id "$id" '.[$id].state // empty' "$DELUGE_STATUS_FILE" 2>/dev/null)
        [ "$state" = "Paused" ] && args+=("$id")
      done
      if [ "''${#args[@]}" -gt 0 ]; then
        if ! deluge_cmd "$DELUGE_CMD_TIMEOUT" "resume ''${args[*]}" >/dev/null 2>&1; then
          log "warning: could not resume ''${#args[@]} torrent(s) from $RESUME_FILE; leaving it for retry"
          return 1
        fi
      fi
      if ! clear_resume_file; then
        log "warning: resumed torrents but could not clear $RESUME_FILE"
        return 1
      fi
      log "recovered Deluge state; resumed ''${#args[@]} torrent(s) from an interrupted pass"
      notify_gotify "media-tier recovered Deluge" \
        "Resumed ''${#args[@]} torrent(s) that were active before an interrupted mover pass."
      return 0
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
      local rc=0
      # Do not resume torrents until every journaled group is fully installed
      # and its SSD sources are gone. A failed roll-forward leaves the durable
      # resume file for the boot service to retry instead of exposing a
      # half-installed group to Deluge.
      if ! reconcile_inflight; then
        log "warning: in-flight group recovery failed; leaving Deluge paused"
        return 1
      fi
      recover_deluge_resume || rc=1
      return "$rc"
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
      [ -z "$DELUGE_STATUS_FILE" ] || rm -f -- "$DELUGE_STATUS_FILE"
      # A journal means sources have not all been removed yet. Keep the whole
      # staging dir so the next start can roll the group forward instead of
      # deleting a half-installed copy.
      if [ -n "$STAGE_DIR" ] && [ -e "$STAGE_DIR/.inflight" ]; then
        log "leaving in-flight staging for recovery: $STAGE_DIR"
        STAGE_DIR=""
      fi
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

    # Recover a torn pass before reading thresholds. Only staging dirs need
    # the active marker: resuming Deluge does not move HDD data. Dry runs stay
    # read-only.
    if [ "$RECOVER_ONLY" = "1" ] || [ "$DRY_RUN" = "0" ]; then
      if staging_pending; then
        log "recovering an interrupted move"
        printf '%s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" > "$ACTIVE_FILE" \
          || { log "cannot write $ACTIVE_FILE"; exit 1; }
        stop_snapraid
      elif [ -e "$RESUME_FILE" ]; then
        log "recovering Deluge state from an interrupted pass"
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

    # A group with no complete/cross-seed link cannot contain a Deluge file, so
    # NAS- and library-only groups avoid a daemon round trip entirely.
    deluge_group_has_torrents() {
      local link
      for link in "$@"; do
        case "$link" in
          "$SSD/data/torrents/complete"/*|"$SSD/data/torrents/xseeds"/*) return 0 ;;
        esac
      done
      return 1
    }

    # Move one inode group. Return 0 to keep scanning, 1 when the pass reached
    # lowPercent, and 2 when no safe target remains. Both queues share this so
    # the fallback cannot bypass open-file, hardlink, or placement checks.
    move_candidate() {
      local key=$1 path=$2 class=$3 phase=$4 seen_name=$5
      local -n seen=$seen_name
      local -a links rel
      local l skip size_kib target pause_rc=0 rc=0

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

      # Pause before the quiesce window. The path index maps every torrent that
      # owns a file in this group, including cross-seeds. If any file layout was
      # unreadable the index is incomplete, so pause all active torrents until
      # this one group finishes. A failed candidate is restored, reported, and
      # skipped; the pass continues with the next candidate.
      GROUP_PAUSED_IDS=()
      if [ "$DRY_RUN" = "0" ] && deluge_group_has_torrents "''${links[@]}"; then
        if ! refresh_deluge_status; then
          notify_move_failure "cannot read Deluge state" "''${rel[0]}"
          return 0
        fi
        if ! deluge_ids_for_links "''${links[@]}"; then
          log "Deluge path index is incomplete; pausing all active torrents for this group"
          pause_deluge_all || pause_rc=$?
        elif [ "''${#GROUP_PAUSED_IDS[@]}" -eq 0 ]; then
          log "Deluge path index found no torrent for this group; pausing all active torrents"
          pause_deluge_all || pause_rc=$?
        else
          pause_group_ids "''${GROUP_PAUSED_IDS[@]}" || pause_rc=$?
        fi
        case "$pause_rc" in
          0) ;;
          3) return 0 ;;
          1)
            notify_move_failure "could not pause or verify Deluge torrents" "''${rel[0]}"
            return 0
            ;;
          *)
            notify_move_failure "could not restore Deluge torrents after a failed pause" "''${rel[0]}"
            return 2
            ;;
        esac
      fi

      move_candidate_body "$target" "$size_kib" "$class" "$phase" links rel
      rc=$?
      if [ "$DRY_RUN" = "0" ]; then
        if ! resume_deluge_ids "''${GROUP_PAUSED_IDS[@]}"; then
          notify_move_failure "could not resume Deluge torrents" "''${rel[0]}"
          return 2
        fi
      fi
      if [ "$rc" = "2" ]; then
        notify_move_failure "copy, link verification, or SSD removal failed" "''${rel[0]}"
        return 0
      fi
      return "$rc"
    }

    # Copy one already-selected group. Deluge is paused by the caller and
    # resumed there on every exit path, including failures.
    move_candidate_body() {
      local target=$1 size_kib=$2 class=$3 phase=$4
      local -n group_links=$5 group_rel=$6
      local -a stat_before=() installed_rels=()
      local i l r installed used stat_after source_stat stage_stat target_stat
      local first_inode stage_inode target_inode rollback_failed=0

      # Quiesce: refresh Samba state, require a short quiet interval, then make
      # sure every link is still closed and unchanged immediately before rsync.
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

      log "moving ''${phase}/''${class}: ''${#group_links[@]} link(s), ''${size_kib} KiB -> $target: ''${group_rel[0]}"
      if [ "$DRY_RUN" = "1" ]; then
        printf '  %s\n' "''${group_rel[@]}" >&2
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
            "''${group_rel[@]}" "$STAGE_DIR/"); then
        log "staged copy failed; sources left in place"
        remove_stage
        return 2
      fi

      first_inode=$(stat -c '%D:%i' "$STAGE_DIR/''${group_rel[0]}" 2>/dev/null)
      if [ -z "$first_inode" ]; then
        log "staged copy is missing its first link; sources left in place"
        remove_stage
        return 2
      fi
      for r in "''${group_rel[@]}"; do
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

      for r in "''${group_rel[@]}"; do
        source_stat=$(stat -c '%s %Y' "$SSD/$r" 2>/dev/null)
        stage_stat=$(stat -c '%s %Y' "$STAGE_DIR/$r" 2>/dev/null)
        if [ -z "$source_stat" ] || [ "$stage_stat" != "$source_stat" ]; then
          log "staged copy differs from source; sources left in place: $r"
          remove_stage
          return 2
        fi
      done

      for r in "''${group_rel[@]}"; do
        if ! mkdir -p -- "$(dirname -- "$target/$r")"; then
          log "cannot create target directory; sources left in place: $r"
          remove_stage
          return 2
        fi
      done

      # From here on the staging dir is journaled. If this pass dies, the next
      # start rolls the group forward instead of deleting a half-installed copy
      # or letting the target-exists check skip the remaining sources forever.
      if ! write_inflight_journal "$target" "$STAGE_DIR" group_rel group_links; then
        log "cannot persist in-flight journal; sources left in place"
        remove_stage
        return 2
      fi

      for r in "''${group_rel[@]}"; do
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
      first_inode=$(stat -c '%D:%i' "$target/''${group_rel[0]}" 2>/dev/null)
      if [ -z "$first_inode" ]; then
        log "installed copy is missing its first link; sources and journal kept for recovery"
        return 2
      fi
      for r in "''${group_rel[@]}"; do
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

      remove_stage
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
      # A real pass is deferred if Deluge cannot be queried: with no reliable
      # state we cannot honour the per-group pause (or its pause-all fallback).
      if ! snapshot_deluge; then
        log "deferring: cannot read Deluge state; no torrents will be paused or moved"
        notify_gotify "media-tier deferred" \
          "Deluge state was unreadable at pass start, so no data was moved."
        exit 1
      fi
      printf '%s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" > "$ACTIVE_FILE" \
        || { log "cannot write $ACTIVE_FILE"; exit 1; }
      stop_snapraid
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
      # Retry while Deluge and its proxy are still starting after the recovery
      # timer triggers. A successful pass exits cleanly and is not restarted.
      media-tier-recover = commonMoverService // {
        description = "Recover an interrupted SSD-to-HDD tier move";
        wants = [
          "deluged.service"
          "proxy-deluge.service"
        ];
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
