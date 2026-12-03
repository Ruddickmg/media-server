{
  lib,
  config,
  pkgs,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.media-server.thunderbolt;

  iface = "enp4s0";
  nicId = "1d6a:04c0";
  dockUuid = "cd010000-0090-8708-2371-468e5853c802";
  stateDir = "/var/lib/atlantic-recover";
  gotifyTokenFile = config.media-server.gotifyTokenFile or "/etc/nixos/secrets/gotify-token";
in
{
  options.media-server.thunderbolt = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Thunderbolt tooling, automatic device authorization, and CalDigit recovery.";
    };
  };

  config = mkIf cfg.enable {
    # boltctl is the CLI for inspecting Thunderbolt docks and their authorization
    # state. boltd is D-Bus activated by udev, so no extra service enable is needed.
    services.hardware.bolt.enable = true;

    # Authorize any Thunderbolt device as soon as the kernel sees it. Without
    # this, a dock can enumerate its USB hub while its DisplayPort tunnel stays
    # down, which looks like "the monitor is not picked up".
    #
    # This is deliberately permissive: any attached TB device gets DMA access.
    # IOMMU below confines that DMA; do not drop it while this rule is active.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"

      # The CalDigit Connect-10G is an AQC113 behind a Thunderbolt PCIe switch.
      # Keep both out of runtime suspend/D3cold; usbcore.autosuspend only
      # covers USB and does not protect this NIC.
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x1d6a", ATTR{device}=="0x04c0", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x15da", ATTR{power/control}="on", ATTR{d3cold_allowed}="0"
    '';

    # Persist enrollment of the CalDigit Connect-10G in boltd so reconnects
    # are tracked cleanly across bus resets.
    systemd.services.bolt-enroll-caldigit = {
      description = "Enroll CalDigit Connect-10G in boltd";
      after = [
        "bolt.service"
        "multi-user.target"
      ];
      wants = [ "bolt.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.bolt ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        UUID="${dockUuid}"
        if boltctl info "$UUID" >/dev/null 2>&1; then
          boltctl enroll --policy=auto "$UUID" || true
        fi
      '';
    };

    # Keep enough contiguous free memory for the AQC113 receive ring. The driver
    # allocates its rings with order-6 (256 KiB) allocations when the interface
    # is opened, and after a fatal AER on a busy 16 GiB box that allocation can
    # fail, leaving the re-enumerated NIC permanently down until a replug.
    boot.kernel.sysctl."vm.min_free_kbytes" = 262144;

    # Recover the CalDigit 10GbE link after an uncorrectable AER error.
    #
    # Removing and rescanning the endpoint is not enough on its own: after a
    # fatal DLP the Thunderbolt downstream port can stay wedged, and a rescan
    # creates the netdev administratively down. The ladder therefore brings the
    # interface up first, then resets the endpoint, then cycles the Thunderbolt
    # tunnel (the software equivalent of unplugging the dock), verifying carrier
    # after every step.
    systemd.services.atlantic-pcie-recover = {
      description = "Auto-recover CalDigit AQC113 NIC after fatal PCIe AER drop";
      after = [ "bolt.service" ];
      wants = [ "bolt.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.pciutils
        pkgs.coreutils
        pkgs.findutils
        pkgs.gawk
        pkgs.bash
        pkgs.iproute2
        pkgs.ethtool
        pkgs.bolt
        pkgs.dhcpcd
        pkgs.curl
        config.systemd.package
      ];
      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = "10s";
        StateDirectory = "atlantic-recover";
        StateDirectoryMode = "0700";
      };
      script = ''
        IFACE=${lib.escapeShellArg iface}
        NIC_ID=${lib.escapeShellArg nicId}
        TB_UUID=${lib.escapeShellArg dockUuid}
        STATE_DIR=${lib.escapeShellArg stateDir}
        GOTIFY_TOKEN_FILE=${lib.escapeShellArg gotifyTokenFile}

        log() { echo "atlantic-recover: $*" >&2; }

        # Gotify is local, so the message is accepted even while the uplink is
        # down and is delivered when the client reconnects.
        notify() {
          local title=$1 message=$2 token
          [ -r "$GOTIFY_TOKEN_FILE" ] || return 0
          token=$(cat "$GOTIFY_TOKEN_FILE" 2>/dev/null || true)
          [ -n "$token" ] || return 0
          curl -sf --connect-timeout 2 -X POST "http://127.0.0.1:6789/message?token=$token" \
            -F "title=$title" -F "message=$message" -F "priority=8" >/dev/null 2>&1 || true
        }

        nic_dev() { lspci -D -d "$NIC_ID" 2>/dev/null | awk 'NR==1 {print $1}'; }

        iface_up() {
          local flags
          flags=$(cat "/sys/class/net/$IFACE/flags" 2>/dev/null) || return 1
          [ $(( flags & 1 )) -eq 1 ]
        }

        carrier_up() { [ "$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)" = 1 ]; }

        # admin-down is not a link failure: a freshly rescanned netdev starts
        # down, and carrier reads 0 for any interface that is administratively
        # down. Treating the two as the same is what made the previous watchdog
        # reset PCI forever after a successful rescan.
        state() {
          if [ ! -e "/sys/class/net/$IFACE" ]; then
            if [ -n "$(nic_dev)" ]; then echo "no-iface"; else echo "gone"; fi
          elif ! iface_up; then
            echo "admin-down"
          elif carrier_up; then
            echo "ok"
          else
            echo "no-carrier"
          fi
        }

        snapshot() {
          local dir=$1 f
          mkdir -p "$dir" 2>/dev/null || return 0
          {
            echo "time: $(date -u +%FT%TZ)"
            echo "state: $(state)"
            echo "nic: $(nic_dev)"
            echo
            echo "## lspci tree"
            lspci -tv
            echo
            for f in 00:07.0 02:00.0 03:01.0 04:00.0; do
              echo "## $f"
              lspci -nnvvD -s "$f"
              echo
            done
            echo "## boltctl"
            boltctl list -a
            echo
            echo "## interface"
            ip -d link show dev "$IFACE"
            echo
            echo "## ethtool counters"
            ethtool -S "$IFACE" 2>/dev/null | grep -iE 'err|drop|reset|discard' || true
            echo
            echo "## memory"
            grep -E 'MemFree|MemAvailable' /proc/meminfo
            cat /proc/buddyinfo
          } >"$dir/snapshot.txt" 2>&1
          journalctl -k -n 500 --no-pager >"$dir/kernel.log" 2>&1 || true
          log "wrote diagnostics to $dir"
          find "$STATE_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null || true
        }

        # Opening the netdev allocates the order-6 rings, so compact before each
        # attempt and retry: this is the step that failed after the 2026-12-02
        # fatal AER and left the link down until a physical replug.
        bring_up() {
          local attempt i
          [ -e "/sys/class/net/$IFACE" ] || return 1
          for attempt in 1 2 3; do
            echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
            if iface_up; then
              ip link set dev "$IFACE" down 2>/dev/null || true
            fi
            ip link set dev "$IFACE" up 2>/dev/null || true
            # 10G autoneg with the switch can take several seconds.
            for i in $(seq 1 10); do
              if carrier_up; then
                log "link is up after $attempt attempt(s)"
                if systemctl is-active --quiet dhcpcd.service; then
                  dhcpcd -n "$IFACE" 2>/dev/null || true
                fi
                return 0
              fi
              sleep 1
            done
            log "bring-up attempt $attempt: iface_up=$(iface_up && echo yes || echo no) carrier=$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)"
          done
          return 1
        }

        endpoint_reset() {
          local dev i
          dev=$(nic_dev)
          [ -n "$dev" ] || return 1
          [ -e "/sys/bus/pci/devices/$dev/remove" ] || return 1
          log "removing PCI device $dev"
          echo 1 >"/sys/bus/pci/devices/$dev/remove" 2>/dev/null || true
          sleep 2
          # Rescan the Thunderbolt root port rather than the whole bus so only
          # this tunnel is re-enumerated.
          if ! echo 1 >/sys/bus/pci/devices/0000:00:07.0/rescan 2>/dev/null; then
            echo 1 >/sys/bus/pci/rescan 2>/dev/null || true
          fi
          for i in $(seq 1 30); do
            if [ -n "$(nic_dev)" ] && [ -e "/sys/class/net/$IFACE" ]; then
              return 0
            fi
            sleep 1
          done
          return 1
        }

        # Deauthorizing the Thunderbolt device tears down the whole tunnel
        # (the 15da switch ports and the AQC113), which clears the "Downstream
        # Port link has been reset" state an endpoint-only reset cannot reach.
        tb_cycle() {
          local uuid_hex dir f i
          uuid_hex=$(echo "$TB_UUID" | tr -d '-')
          dir=""
          for f in /sys/bus/thunderbolt/devices/*/uid; do
            [ -f "$f" ] || continue
            if [ "$(od -An -tx1 -v "$f" 2>/dev/null | tr -d ' \n')" = "$uuid_hex" ]; then
              dir=$(dirname "$f")
              break
            fi
          done
          if [ -z "$dir" ]; then
            log "CalDigit Thunderbolt device not present; cannot cycle tunnel"
            return 1
          fi
          log "deauthorizing Thunderbolt device $dir"
          timeout 10 bash -c "echo 0 >'$dir/authorized'" 2>/dev/null || log "deauthorize failed"
          sleep 3
          # boltctl restores the stored key before authorizing; writing 1
          # directly only works on security=none domains.
          if ! timeout 20 boltctl authorize "$TB_UUID" >/dev/null 2>&1; then
            timeout 10 bash -c "echo 1 >'$dir/authorized'" 2>/dev/null || log "reauthorize failed"
          fi
          for i in $(seq 1 30); do
            if [ -n "$(nic_dev)" ] && [ -e "/sys/class/net/$IFACE" ]; then
              log "Thunderbolt tunnel re-enumerated"
              return 0
            fi
            sleep 1
          done
          return 1
        }

        recover_once() {
          local st=$1 dir
          dir="$STATE_DIR/$(date -u +%Y%m%dT%H%M%SZ)"
          snapshot "$dir"

          if bring_up; then return 0; fi
          log "bring-up failed in state '$st'; resetting AQC113 endpoint"
          if endpoint_reset && bring_up; then return 0; fi
          log "endpoint reset did not restore the link; cycling the Thunderbolt tunnel"
          if tb_cycle && bring_up; then return 0; fi
          return 1
        }

        # Give the dock time to enumerate on cold boot.
        sleep 20

        down_since=0
        last_attempt=0
        failures=0
        notified_down=0
        retry_delay=60

        while true; do
          sleep 10
          st=$(state)
          now=$(date +%s)

          if [ "$st" = "ok" ]; then
            if [ "$down_since" -ne 0 ]; then
              log "link recovered on its own after $(( now - down_since ))s"
            fi
            down_since=0
            failures=0
            notified_down=0
            retry_delay=60
            continue
          fi

          [ "$down_since" -eq 0 ] && down_since=$now
          elapsed=$(( now - down_since ))

          # Ignore brief flaps and switch reboots; only act on a sustained loss.
          [ "$elapsed" -ge 30 ] || continue

          [ "$failures" -ge 3 ] && retry_delay=300
          [ $(( now - last_attempt )) -lt "$retry_delay" ] && continue

          log "state '$st' for ''${elapsed}s; recovery attempt $(( failures + 1 ))"
          if recover_once "$st"; then
            notify "10GbE link recovered" "$IFACE restored after ''${elapsed}s."
            down_since=0
            failures=0
            notified_down=0
            retry_delay=60
          else
            failures=$(( failures + 1 ))
            if [ "$failures" -ge 3 ] && [ "$notified_down" -eq 0 ]; then
              notify "10GbE link unrecoverable" "$IFACE still down after $failures recovery attempts; a physical replug may be required."
              notified_down=1
            fi
          fi
          # Measure the retry delay from the end of the attempt: a full ladder
          # (bring-up, endpoint reset, tunnel cycle) already takes minutes.
          last_attempt=$(date +%s)
        done
      '';
    };

    # Thunderbolt DMA is only safe when the IOMMU is actually translating; on
    # 11th/12th-gen Intel hosts it is often left off by firmware.
    #
    # The AQC113/Thunderbolt path can emit BadDLLP AERs or drop the NIC after
    # low-power transitions. performance disables ASPM on links Linux manages
    # without giving up native PCIe/AER control; pcie_port_pm blocks port D3
    # and clx=0 disables low-power states on the Thunderbolt lanes themselves.
    boot.kernelParams = [
      "intel_iommu=on"
      "pcie_aspm.policy=performance"
      "pcie_port_pm=off"
      "thunderbolt.clx=0"
    ];

    # Dock firmware can fix display-link negotiation bugs. LVFS distributes
    # Sonnet/Thunderbolt dock updates through fwupd on Linux.
    services.fwupd.enable = true;
  };
}
