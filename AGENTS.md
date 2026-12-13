# Agent Instructions

## Documentation Conventions

### README.md

Contains only:
- Setup/installation instructions
- Connection URLs and access methods
- User-facing configuration options
- Post-deploy steps (things a user must do after deploying)

Omit automatic steps from the README.md: anything the system does on its own must not be documented as a user step. Only tell users what they need to do — never describe setup that happens automatically.

### Implementation-specific Details

Nix comments are only for behavior that is not obvious from the options, or a tradeoff a future editor could accidentally reverse. Do not restate documentation, explain what a property does, or record why a value was chosen. Put durable project-wide reminders in this file instead.

Examples:
- non-obvious systemd hardening side effects — comment in the service module, not in README
- declarr sync configuration — comment in `modules/declarr.nix`
- Tailscale serve path setup — comment in `modules/services/tailscale.nix`
- API key derivation — comment in the module that defines the key derivation

### This File

Records project-wide conventions and durable implementation reminders for LLM agents. Update it when new patterns are established.

## Never Commit

Do not commit, push, or create PRs. The user handles version control manually. Make edits only; tell the user what was changed and let them decide when to commit.

## Remote Server

The target server is remote. This machine is a development workstation. Nix config changes are edited here, pushed to git, and applied on the remote via `nixos-rebuild switch`.

This workstation is NOT the remote server:
- Do NOT run system commands (systemctl, journalctl, ss, ps, etc.) to check service state — those won't reflect the remote.
- Do NOT attempt a full-flake build or eval locally — `hosts/media-server/hardware-configuration.nix` is intentionally absent, so the system closure cannot be built here. Only isolated module checks (e.g. `nix-instantiate --parse`, rendering a module with a stub config) are possible.
- Diagnose remote runtime issues only from logs the user pastes. Verification of fixes happens only after the user pushes and runs `nixos-rebuild switch` on the remote.

## Hardware Configuration

DO NOT touch `hosts/media-server/hardware-configuration.nix`. It is generated on the target host system via `nixos-generate-config` and is intentionally untracked in git. It is not meant to be edited, committed, or synthesized on the development workstation.

## NixOS configuration declaration

Prefer declarative NixOS options over scripts whenever possible. Use `networking.nftables.tables` instead of shelling out to `nft`, and `boot.kernel.sysctl` instead of writing sysctl config files via `writeText`/`environment.etc`. Prefer `networking.firewall` options over ad-hoc firewall scripting. Reserve scripts (`writeShellScript`, `ExecStartPre/Post`) only for bugs and mitigation that cannot be expressed declaratively (e.g. netavark cleanup workaround).

## Deluge tuning

- `services.deluge.config` is the source of truth for keys Deluge exposes; ltConfig applies afterward and must not duplicate them.
- ltConfig's per-peer buffers scale with connection count. Size them for the peers actually connected (a few MiB each), never alongside a raised `max_connections_global`; the old 1 MiB socket buffers + 3 MiB watermarks + 8000-connection preset is the combination that produced multi-gigabyte RSS.
- Never set `recv_socket_buffer_size`/`send_socket_buffer_size`: they lock `SO_RCVBUF`/`SO_SNDBUF` and disable kernel TCP autotuning, capping each connection instead of raising it. Enlarge `net.ipv4.tcp_rmem`/`tcp_wmem` instead.
- Deluge's Blocklist plugin has an upstream import bug; seed `blocklist.conf` once via tmpfiles `f` and never clobber it in `preStart`.
- The Label plugin keeps its torrent-to-label mappings in `label.conf`. tmpfiles `f` only creates the file when absent, so labels added to the Nix list later never reach an existing install; `deluged.preStart` merges the list in place. Keep that merge additive (never replace the file) and add new labels to `delugeLabels` rather than the tmpfiles block. Because it is additive, removing a label from the list only affects fresh installs; delete it manually on existing ones.

## VPN namespace networking

- TCP sysctls (`tcp_congestion_control`, `tcp_rmem`, `tcp_wmem`, `tcp_mtu_probing`) are per-netns. A `boot.kernel.sysctl` value reaches a namespace only if the namespace is created after `systemd-sysctl` runs, and `tcp_mtu_probing` is never inherited. Confined services must be tuned inside `create-netns-<ns>`.
- WireGuard keeps the kernel default MTU of 1420 (1500 − 80). Do not lower it without a measured path MTU; every 20 bytes costs ~1.4% goodput.

## Thunderbolt 10GbE stability

- The CalDigit Connect-10G is an Aquantia AQC113 (`1d6a:04c0`) behind an Intel Thunderbolt PCIe switch (`8086:15da`). Low-power transitions can cause `BadDLLP` AER spam, link loss, or a wedged `atlantic` driver. Keep `pcie_aspm.policy=performance`, `pcie_port_pm=off`, `thunderbolt.clx=0`, and the PCI udev runtime-PM rules in `modules/thunderbolt.nix`. Do not replace this with `pci=noaer` (hides errors) or `pcie_aspm=off` (leaves firmware ASPM state and gives up native PCIe/AER control).
- `atlantic` has no `error_detected` callback, so a fatal AER is not recoverable in-kernel and the watchdog must not be simplified to a plain carrier poll. Recovery is a ladder: open the netdev, then reset the endpoint, then deauthorize/reauthorize the Thunderbolt device (the software equivalent of a replug). An endpoint-only remove/rescan cannot clear a wedged Thunderbolt downstream port, and a rescan creates the netdev administratively down — `carrier` is `0` for any admin-down interface, so never treat admin-down as link loss.
- Opening the AQC113 allocates order-6 (256 KiB) rings. `vm.min_free_kbytes` is raised so that allocation survives a fragmented heap after a fault, and recovery compacts before retrying. Do not lower it without reproducing a successful re-enable under memory pressure.
- Recovery notifications go to the local Gotify instance, which queues them while the uplink is down. Do not point them at an external endpoint that fails with the link.

## /media union hardlink invariants

Everything that hardlinks or renames media files goes through the `/media` mergerfs union (never the raw `/mnt/ssd` / `/mnt/hdd*` branch mounts — those are two different filesystem views and `link(2)` between them is EXDEV). mergerfs places the link on the source file's branch itself. Two rules keep this working:

- **Primary group `media`, not supplementary.** A FUSE request header carries only the caller's primary gid, and mergerfs (< 2.42) switches fsuid/fsgid to it for branch-side operations — supplementary groups and capabilities (e.g. CAP_FOWNER) do not cross. With `fs.protected_hardlinks=1`, hardlinking a file you don't own then requires the file to be group-writable by that primary gid. Every media-touching service (sonarr, radarr, lidarr, bazarr, unpackerr, deluge, plex, cross-seed) runs with primary group `media` for this reason.
- **One `ReadWritePaths` bind per link/rename scope.** Under `ProtectSystem=strict` (or any mount-namespacing option), each `ReadWritePaths` entry becomes a separate bind mount, and `link(2)`/`rename(2)` fail with EXDEV across different bind mounts even on the same filesystem (the kernel compares vfsmounts, not st_dev). List a single common ancestor (e.g. `/media/data`) instead of per-tree entries.

## Library deletion cleanup

- `library-deletions` keeps only in-memory library-to-torrent path associations. Missed events and deletions while the watcher is down are intentionally ignored rather than inferred.
- The watcher monitors `/media`, so raw SSD/HDD branch deletions (including mover unlinks) are not reported. SSH deletions should use `/media/data/library` paths.
- The watcher labels through Deluge's loopback web JSON API on `127.0.0.1:8112` (same `deluge` password as Cleanuparr). Do not reintroduce a Twisted daemon client; it cannot restart a reactor across deletion batches.
- The watcher discards a scan that spans a change to the media-tier lock file (`/mnt/ssd/.media-tier.lock`) or the active marker (`/mnt/ssd/.media-tier.active`), and refuses to index while the marker exists. The lock is only truncated at pass start, so its mtime cannot detect a scan that begins mid-pass. Moving a hardlink group between branches changes its union inode key, so a torn scan could mark a torrent gone while its library link still exists.
- Events read after a rebuild fall back to the association snapshot from before it. An unlink that lands during a long scan is queued, and the fresh index no longer contains its path; without the snapshot the deletion would be silently dropped. Keep at most one rebuild per event-read cycle so the single previous snapshot always predates queued events.
- Cleanuparr's unlinked detection is disabled. Only the `library-deleted` label triggers deletion; multi-file torrents are labeled only after every library-linked payload file is gone.
- A deletion is only labeled when the path is still absent after `--delete-grace-seconds` and no file exists at that path in the fresh scan. Replacement is not removal: an *arr upgrade overwrites the same path (naming has no quality token), and `moveonenospc`/branch moves change the inode while the file stays. The inode-presence check alone cannot see those, so do not drop the path-exists guard.

## Mover crash recovery

- A staging dir is journaled (`<stage>/.inflight`) before the first link is installed. Never delete a journaled staging dir, and never delete the journal before target hardlinks/statistics are verified, `sync -f <target>` succeeds, and sources are removed. A journal-free staging dir is an interrupted rsync and is safe to sweep.
- The mover deliberately has no Deluge RPC or pause/resume integration. `torrents/incomplete` is pruned from every hardlink group; completed payload outside it is treated as read-only seed data. Do not make Deluge availability a mover dependency.
- Only groups with a link under `data/nas` use `smbstatus`/`fuser` and the 1s quiesce; `data/library`, `data/torrents/complete`, and `data/torrents/xseeds` are finished/static and skip handle checks. Every group is re-discovered with `find -samefile` after staging but before journaling, so a link created during the copy aborts that group with sources intact.
- Worker count equals the number of configured HDD mounts. Each worker owns a private staging dir/journal; target free-space reservations are released when its group finishes, whether it moved, skipped, or failed.
- `media-tier --recover-only` runs shortly after boot from `media-tier-recover.timer` and at the start of every real pass under the mover lock. The service is not started directly during activation: `nixos-auto-update` holds the mover lock while switching configurations. Recovery sets the active marker before rolling a group forward so SnapRAID cannot scan mid-recovery.
- Candidate-level failures must not stop the pass: copy, target-link verification, and SSD removal restore or preserve the group, send Gotify context, and continue with the next candidate.
