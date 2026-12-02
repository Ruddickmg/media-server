# Media Server — NixOS Flake

NixOS configuration for a media server running Plex, Deluge, and the *arr suite.

## Quick Start

### 1. Boot the NixOS ISO

Boot the target machine with the [NixOS minimal ISO](https://nixos.org/download).

### 2. Clone the flake

```bash
nix-shell -p git
git clone <repo-url> /mnt/etc/nixos
```

### 3. Set the target disk

Edit `hosts/media-server/disko.nix` and change the `device` path to match your disk (e.g. `/dev/nvme0n1` or `/dev/sda`).

Then replace the storage placeholders in `hosts/media-server/storage-paths.nix` with the real HDD mount points and `/dev/disk/by-id/...` device paths (see [Storage layout](#storage-layout)).

### 4. Add your SSH public key

Public keys are committed to the repo and baked into the system at build time, so add yours before installing:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/media-server
cat ~/.ssh/media-server.pub
```

Add the output to `hosts/media-server/default.nix`:

```nix
media-server.headless.authorizedKeys = [
  "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL4J... user@laptop"
];
```

The private key (`~/.ssh/media-server`) is yours alone — never commit it. To add a key after installation, edit the same list and run `nixos-rebuild switch`.

### 5. Create the Tailscale auth key

Place a reusable Tailscale auth key on the install media before installing:

```bash
mkdir -p /mnt/etc/nixos/secrets
echo "tskey-auth-<your-auth-key>" > /mnt/etc/nixos/secrets/tailscale-auth
chmod 600 /mnt/etc/nixos/secrets/tailscale-auth
```

Generate the auth key from the [Tailscale admin console](https://login.tailscale.com/admin/settings/keys) — use a **reusable** key so it persists across rebuilds. The `secrets/` directory is gitignored and never committed to the repository.

### 6. Partition and format

```bash
sudo nix run --extra-experimental-features nix-command --extra-experimental-features flakes github:nix-community/disko -- --mode disko /mnt/etc/nixos/hosts/media-server/disko.nix
```

### 7. Generate hardware config

```bash
nixos-generate-config --root /mnt --dir hosts/media-server --no-filesystems
```

### 8. Install

```bash
sudo nixos-install --flake /mnt/etc/nixos#media-server
```

Set the root password when prompted.

### 9. Reboot

```bash
sudo reboot
```

## Files & secrets

The system expects the flake at `/etc/nixos` and reads a few files from fixed locations. `secrets/` and `hardware-configuration.nix` are gitignored, so they live only on the server.

| Path | Contents | How it gets there |
|------|----------|-------------------|
| `/etc/nixos` | This flake — the system rebuilds from it and auto-update pulls into it | `git clone` the repo there before installing ([step 2](#2-clone-the-flake)) |
| `/etc/nixos/hosts/media-server/disko.nix` | Disk layout | You edit `device` before installing ([step 3](#3-set-the-target-disk)) |
| `/etc/nixos/hosts/media-server/storage-paths.nix` | SSD/HDD mount points and device IDs | You replace the placeholders before the first switch ([step 3](#3-set-the-target-disk)) |
| `/etc/nixos/hosts/media-server/default.nix` | Includes your SSH public key(s) | You add them before installing ([step 4](#4-add-your-ssh-public-key)) |
| `/etc/nixos/hosts/media-server/hardware-configuration.nix` | Host hardware config | Generated on the host by `nixos-generate-config` ([step 7](#7-generate-hardware-config)); gitignored |
| `/etc/nixos/secrets/tailscale-auth` | Reusable Tailscale auth key | You create it before installing ([step 5](#5-create-the-tailscale-auth-key)); gitignored |
| `/etc/nixos/secrets/vpn-key` | WireGuard private key | You create it before enabling VPN (see [VPN confinement](#vpn-confinement)); gitignored |
| `/etc/nixos/secrets/gotify-token` | Gotify app token for notifications | Created automatically on first boot — do not add it |
| `/etc/nixos/secrets/bazarr/opensubtitlescom-username` | OpenSubtitles.com username | You create it on the server ([Bazarr — subtitle providers](#bazarr--subtitle-providers)); gitignored |
| `/etc/nixos/secrets/bazarr/opensubtitlescom-password` | OpenSubtitles.com password | You create it on the server ([Bazarr — subtitle providers](#bazarr--subtitle-providers)); gitignored |
| `/etc/nixos/secrets/bazarr/subdl-api-key` | SubDL API key | You create it on the server ([Bazarr — subtitle providers](#bazarr--subtitle-providers)); gitignored |
| `/etc/nixos/secrets/wireless.conf` | Wi-Fi PSK for the optional fallback uplink | You create it only if you enable [Wi-Fi fallback](#wi-fi-fallback-uplink); gitignored |

The clone must leave the repo at `/etc/nixos` and tracking `origin/main`: the auto-update service pulls that branch on the server, so changes made on your workstation are pushed and then applied automatically.

## Storage layout

Media lives on two tiers joined into a single `/media` view:

| Path | What it is |
|------|------------|
| `/mnt/ssd` | 4TB NVMe ext4 data disk — the SSD tier. New downloads land here. |
| `/mnt/hdd1`, `/mnt/hdd2`, … | Data HDDs in the JBOD enclosure, one ext4 filesystem each |
| `/mnt/hddpool` | mergerfs union of the data HDDs (backing pool) |
| `/mnt/parity1` | SnapRAID parity disk |
| `/media` | mergerfs union of `/mnt/ssd` then `/mnt/hddpool` — the path every service uses |
| `/nas` | bind mount of `/media/data/nas/public` — shared SMB share |
| `/nas-private` | bind mount of `/media/data/nas/private` — private SMB share |


```
/media/data/torrents/incomplete   active downloads (SSD only)
/media/data/torrents/complete     finished torrents (SSD, moved to the HDDs when cold)
/media/data/torrents/xseeds       cross-seed hard links
/media/data/library/movies
/media/data/library/tv
/media/data/library/music
/media/data/nas/public            shared NAS share
/media/data/nas/private           private NAS share
```

### Set the real paths and devices

`hosts/media-server/storage-paths.nix` is the single source of truth for the mounts. Replace the placeholders before the first switch on a host:

```nix
{
  ssd = "/mnt/ssd";
  hddPool = "/mnt/hddpool";
  unified = "/media";

  hddDisks = {
    hdd1 = {
      mountPoint = "/mnt/hdd1";
      device = "/dev/disk/by-id/ata-WDC_WD240EDAZZ-...";   # ls -l /dev/disk/by-id/
    };
  };

  parityDisks = { };
  parityFiles = [ "/mnt/parity1/snapraid.parity" ];
}
```

Use `/dev/disk/by-uuid/...` (the filesystem UUID from `blkid`) or `/dev/disk/by-id/...` so the disk order in the enclosure does not matter. Format a new data disk as ext4, for example:

```bash
sudo mkfs.ext4 -L hdd1 /dev/disk/by-id/ata-WDC_WD240EDAZZ-...
```

Add each additional data disk to `hddDisks`; both mergerfs pools pick it up automatically.

### SSD-to-HDD mover

The mover checks every 5 minutes to see how much space there is on the SSD. If usage has gone above 85% it will start a move at 3am; if usage has crossed 88% it will immediately move data onto the HDD drives until the SSD is below 75%.

To change the thresholds or schedule, set them in your host config:

```nix
media-server.storage.ssdReserveGiB = 50; # keep this much SSD free for new writes

media-server.storage.tiering = {
  enable = true;
  highPercent = 85;            # start a pass at or above this SSD usage
  criticalPercent = 88;        # run immediately at or above this SSD usage
  lowPercent = 75;             # keep moving until the SSD is below this usage
  minFreeGiB = 150;            # never fill an HDD past this reserve
  checkIntervalMinutes = 5;    # how often to check for bursts
  neverAccessedGraceDays = 14; # grace period for files never read since written
  windowTimes = [ "03:00" ];   # additional full-pass OnCalendar times
};
```

Preview what it would move without changing anything:

```bash
sudo media-tier --dry-run
sudo media-tier --dry-run --critical-only  # preview the immediate-fill path
```

Run it now instead of waiting for the timer:

```bash
sudo systemctl start media-tier
journalctl -u media-tier -f
```

The mover ignores torrents in the `/media/data/torrents/incomplete` directory (incomplete torrents cannot be moved) and the auto-update rebuild, daily kernel reboot check, and mover will not run at the same time.

### SnapRAID parity

SnapRAID is preconfigured but disabled. It protects the HDD data disks against a disk failure; the SSD is not covered. NAS data under `data/nas` is covered by the same array. To enable it:

1. Add the parity disk to `hosts/media-server/storage-paths.nix`:

   ```nix
   parityDisks = {
     parity1 = {
       mountPoint = "/mnt/parity1";
       device = "/dev/disk/by-id/ata-WDC_WD240EDAZZ-...";
     };
   };
   ```

   The parity disk must be at least as large as the largest data disk.

2. Format it:

   ```bash
   sudo mkfs.ext4 -L parity1 /dev/disk/by-id/ata-WDC_WD240EDAZZ-...
   ```

3. Enable it in `hosts/media-server/default.nix`:

   ```nix
   media-server.storage.snapraid.enable = true;
   ```

4. Apply the configuration, then create the initial parity:

   ```bash
   sudo nixos-rebuild switch --flake /etc/nixos#media-server
   sudo snapraid sync
   ```

After that, sync runs nightly at 04:00 and scrub runs weekly (8% of the array, only blocks older than 10 days). Sync and scrub skip a run when a disk is missing, and never run while the mover is active.

## Connecting

SSH is key-only (no passwords). Connect as the `media-server` user:

```bash
ssh -i ~/.ssh/media-server media-server@<machine-ip>
```

### Terminal sessions with tuios

The server ships [tuios](https://tuios.dev). You can run it on the server after logging in, or attach to sessions on the server from tuios running on your own machine — with nothing nested. Run these on your **local** machine (tuios ≥ 0.8.0):

```bash
# Add the server once. `media-server` is its MagicDNS name.
tuios hosts add media-server media-server@media-server
# or let tuios fill the address from the tailnet:
tuios hosts add media-server --tailnet

# Start the server's tuios daemon if it is not running (on demand; no systemd service).
tuios hosts test media-server --start

# Draw a session running on the server in your local client, or create one.
tuios attach --host media-server
tuios new --host media-server work
```

tuios reaches the server over ssh on the tailnet — there is no extra port to open. If your tailnet's SSH rules use check mode, approve the login once when prompted.

Running `tuios` directly on the server after `ssh` also works and starts the same per-user daemon; sessions survive an SSH drop and reattach with `tuios attach`. See `tuios --help` and the [tuios docs](https://tuios.dev) for keybindings and hosts.

### Service access

| Service | Port | Access | Auth |
|---------|------|--------|------|
| Prowlarr | 9696 | `https://media-server.tailbac0df.ts.net/prowlarr` | Tailscale admin |
| Sonarr | 8989 | `https://media-server.tailbac0df.ts.net/sonarr` | Tailscale admin |
| Radarr | 7878 | `https://media-server.tailbac0df.ts.net/radarr` | Tailscale admin |
| Lidarr | 8686 | `https://media-server.tailbac0df.ts.net/lidarr` | Tailscale admin |
| Bazarr | 6767 | `https://media-server.tailbac0df.ts.net/bazarr` | Tailscale admin (no Bazarr login) |
| autobrr | 7474 | `https://media-server.tailbac0df.ts.net/autobrr` | Tailscale admin |
| Seerr | 5055 | `https://media-server.tailbac0df.ts.net/seerr` (also root `/`) | Plex sign-in (all Tailscale users) |
| Profilarr | 6865 | `https://media-server.tailbac0df.ts.net:6868` | Onboarding wizard |
| Cleanuparr | 11011 | `https://media-server.tailbac0df.ts.net:11011` | `admin` / `administrator` |
| Beszel | 8090 | `https://media-server.tailbac0df.ts.net:28090` | Beszel login |
| Gotify | 6789 | `https://media-server.tailbac0df.ts.net:6789` | Gotify login |
| Plex | 32400 | `http://<lan-ip>:32400/web` or the Plex app | Plex.tv account |
| Deluge | 58846 | `media-server:58846` (thin client RPC) | Deluge auth file |
| Unpackerr | — | internal only | — |

The hostname is the machine's MagicDNS name (check `tailscale status` for yours).

### NAS shares (SMB)

SMB is reachable only over the tailnet

| Share | URL | Access |
|-------|-----|--------|
| `shared` | `smb://media-server/shared` | TCP 445, guest read/write |
| `media` | `smb://media-server/media` | TCP 445, guest read-only |
| `private` | `smb://media-server:1445/private` | TCP 1445, guest read/write, hidden from browse lists |
| `shared` | `smb://media-server:1445/shared` | TCP 1445, guest read/write |
| `media` | `smb://media-server:1445/media` | TCP 1445, guest read/write |
| `torrents` | `smb://media-server:1445/torrents` | TCP 1445, guest read/write, not served on 445 |

Port 445 is SMB's default, so `smb://media-server/shared` needs no `:445`. The port belongs after the hostname, e.g. `smb://media-server:1445/private`; `media-server/shared:445` is not valid SMB URL syntax. Connecting to `smb://media-server` shows the share list — Samba cannot auto-open one share as the server root.

> **Prerequisite:** Enable **HTTPS Certificates** in the Tailscale admin console (DNS → HTTPS Certificates). Without this, the HTTPS URLs above cannot provision TLS certificates.

**Admin-only access:** Prowlarr, Sonarr, Radarr, Lidarr, Bazarr, and autobrr are restricted to Tailscale users listed in `media-server.administrators` (defaults to `["ruddickmg@gmail.com"]`). Seerr is open to all Tailscale users so family members can make requests. To change the admin list:

```nix
media-server.administrators = [ "your@email.com" ];
```

**Plex** is reachable directly (LAN or public IP) because it is designed to be shared; Plex.tv account auth applies. To expose any other service on the LAN as well, see [Firewall](#firewall).

> **DLNA note:** Plex also opens UDP ports 1900 (DLNA) and 5353 (mDNS) for local device discovery, which broadcasts your library to any device on the LAN without authentication. Turn off DLNA in Plex's settings to stop this.

## Post-Deploy Steps

### Tailscale ACL for SMB access

SMB has no passwords: all shares are guest-accessible at the Samba layer, and Tailscale ACLs are the only control over which peers reach each listener. In the Tailscale admin console, grant TCP **445** to everyone who should use `shared`/`media`, and TCP **1445** only to peers that may mount `private` or use the read/write `shared`, `media`, and `torrents` shares:

```json
[
  {
    "action": "accept",
    "src": ["*"],
    "dst": ["media-server:445"]
  },
  {
    "action": "accept",
    "src": ["moon@example.com"],
    "dst": ["media-server:1445"]
  }
]
```

Replace `*` with a narrower user/group if needed, and replace `moon@example.com` with your Tailscale login or device tag. Remove any broader rule that exposes both ports to everyone.

### Cleanuparr — sign in

1. Open `https://media-server.tailbac0df.ts.net:11011`
2. Sign in with username `admin` and password `administrator`

If an SMB password was set on the server previously, remove the stale Samba account:

```bash
sudo smbpasswd -x moon
```

### Prowlarr — add indexers

1. Open `https://media-server.tailbac0df.ts.net/prowlarr`
2. Add your torrent indexers (requires your account credentials for each indexer)

### autobrr — add IRC indexers

1. Open `https://media-server.tailbac0df.ts.net/autobrr`
2. Go to **Settings → Indexers → Add New Indexer** and add your trackers' IRC announce channels and account credentials

### Seeding and ratio management

Deluge has no seeding limits by default. To set optional limits that stop torrents at a ratio or seed time, configure them in your host config:

```nix
media-server.deluge.seedRatioLimit = 3.0;   # stop at 3.0 share ratio
media-server.deluge.seedTimeLimit = 86400;   # stop after 60 days (in minutes)
```

Either or both can be set independently. When unset, there is no limit.

### Disk-space download guard

Deluge halts downloads when free disk space runs low (preventing the disk-full failure that can corrupt the system). By default it stops downloads when free space on the 4TB SSD data mount (`/mnt/ssd`) drops below **100 GiB** and resumes when it recovers above **200 GiB**, checking every 10 seconds. The guard watches the SSD, not the `/media` union, because downloads land on the SSD first.

To adjust, configure in your host config:

```nix
media-server.deluge.diskGuard.checkPath = "/mnt/ssd";       # mount whose free space is monitored
media-server.deluge.diskGuard.thresholdGiB = 100;           # halt below 100 GiB free
media-server.deluge.diskGuard.resumeGiB = 200;              # resume above 200 GiB free
media-server.deluge.diskGuard.intervalSeconds = 10;         # check every 10 seconds
media-server.deluge.diskGuard.notify = false;               # disable Gotify alerts
```

### Deleting media completely

The SMB `media` share is read-only, so media cannot be deleted over the NAS. Delete from the Plex UI or over SSH using paths under `/media/data/library` (not the raw `/mnt/ssd` or `/mnt/hdd*` branch paths). The `library-deletions` watcher labels the original and cross-seed torrents after all library-linked payload files are gone; torrents that were never imported are left alone. Cleanuparr's `library-deleted` rule then removes those torrents and their torrent-side source links. Deletions missed while the watcher is stopped are not reconstructed.

Open `https://media-server.tailbac0df.ts.net:11011` to review cleanup activity. Cleanuparr runs in dry-run mode by default; to apply cleanup actions, set:

```nix
media-server.cleanuparr.dryRun = false;
```

Leave Plex library deletion enabled so Plex and Cleanuparr handle removals together.

### Plex — add libraries

1. Open `http://<machine-ip>:32400/web`
2. Claim your server
3. Add libraries:
   - **Movies** → `/media/data/library/movies`
   - **TV Shows** → `/media/data/library/tv`
   - **Music** → `/media/data/library/music`

### Plex — subtitles

Claim Plex before Bazarr starts. If you claim it after the first rebuild, run:

```bash
sudo systemctl restart plex-token.service bazarr.service
```

For forced subtitles to show only during foreign-language dialogue, sign in at `https://app.plex.tv/desktop/#!/settings/account` and under **Audio & Subtitle Settings**:

1. Enable **Automatically select audio and subtitle tracks**.
2. Set **Preferred audio language** and **Preferred subtitle language** to English.
3. Set **Auto-select subtitle mode** to **Shown with foreign audio**.

This is an account-level Plex setting, so it cannot be set in NixOS.

### Bazarr — subtitle providers

Create a free OpenSubtitles.com account and a free SubDL API key, then write them to the server:

```bash
printf '%s' '<opensubtitlescom-username>' | sudo tee /etc/nixos/secrets/bazarr/opensubtitlescom-username >/dev/null
printf '%s' '<opensubtitlescom-password>' | sudo tee /etc/nixos/secrets/bazarr/opensubtitlescom-password >/dev/null
printf '%s' '<subdl-api-key>' | sudo tee /etc/nixos/secrets/bazarr/subdl-api-key >/dev/null

sudo chown root:root /etc/nixos/secrets/bazarr/*
sudo chmod 600 /etc/nixos/secrets/bazarr/*
sudo systemctl restart bazarr
```

### Plex — hardware transcoding

The server hardware-transcodes with the host CPU's integrated GPU (Intel Quick Sync). Turn it on in the dashboard:

1. Open **Settings → Transcoder** in the Plex web UI
2. Enable **Use hardware-accelerated video**
3. Under **Transcoder quality**, pick **Custom** and choose the **Intel (QSV)** setting

**If you move the server to a different computer, re-check the driver config.** The graphics driver in `modules/graphics.nix` is pinned to the CPU the box shipped with, and the wrong one means Plex silently drops back to software transcoding. Check the new host with `lspci | grep -i vga`, then update `modules/graphics.nix`:

| New host GPU | Change in `modules/graphics.nix` |
| --- | --- |
| Intel Broadwell (2014) or newer | No change — `intel-media-driver` is correct |
| Intel older than Broadwell | Swap `intel-media-driver` for `intel-vaapi-driver` (unmaintained; decode only) |
| NVIDIA or AMD | Different driver entirely — `intel-media-driver` will not work, and NVIDIA also needs a nonfree driver enabled |

To confirm the driver loaded after any change:

```bash
nix shell nixpkgs#libva-utils -c vainfo
```

`Driver version: Intel iHD` in the output means Plex can use the GPU. If that command reports no driver at all, the config is wrong for the host. Plex falls back to software automatically for anything the hardware cannot handle.

### Seerr — media request portal

Seerr provides a clean UI for friends and family to request movies and TV shows, which flow through Sonarr and Radarr automatically.

1. Open `https://media-server.tailbac0df.ts.net/seerr`
2. Sign in with your **Plex account** (Seerr uses Plex for authentication)
3. Configure user permissions and notification settings as desired

> Profilarr manages quality profiles and custom formats for Sonarr and Radarr. After configuring profiles in Profilarr, update the profile selection in Seerr's service settings to match.

### Beszel — monitoring hub

Access the dashboard at `https://media-server.tailbac0df.ts.net:28090`.

**Admin credentials** (configurable, simple defaults):
- Email: `ruddickmg@gmail.com` (default — change via `media-server.beszel.adminEmail`)
- Password: `admin` (default — change via `media-server.beszel.adminPassword`)

Override them in your host configuration:

```nix
media-server.beszel.adminEmail = "your@email.com";
media-server.beszel.adminPassword = "your-password";
```

> **Changing credentials:** these values are only consumed when the hub first initializes its data directory. To change them, delete `/var/lib/beszel-hub/beszel_data` and restart `beszel-hub.service`.

### Gotify — push notifications

Access the notification dashboard at `https://media-server.tailbac0df.ts.net:6789` (login: `admin` / `admin`).

For Beszel monitoring alerts, configure a notification in the Beszel web UI (Settings → Notifications) with the Shoutrrr format `gotify://127.0.0.1:6789/<your-token>?priority=1`.

### Profilarr — quality profiles and custom formats

Profilarr manages quality profiles and custom formats for Radarr and Sonarr via a web UI. It connects to curated databases (Dictionarry, TRaSH Guides) and syncs configurations directly to your *arr instances.

1. Open `https://media-server.tailbac0df.ts.net:6868`
2. Complete the onboarding wizard (set username/password)
3. Go to **Databases** and link the **Dictionarry** repository (already pre-configured)
4. Import the profiles you want (e.g., `1080p Quality`, `2160p Quality`)
5. Go to **Sync** and push profiles to both instances

> **Note:** Declarr no longer manages quality profiles or custom formats. It only handles base configuration (API keys, download clients, root folders, notifications). All profile management is done through Profilarr.

## Customization

### Disk device

The target disk is set in `hosts/media-server/disko.nix` — change `device` to match your hardware before running disko:

```nix
disko.devices.disk.main.device = "/dev/nvme0n1";  # or /dev/sda, /dev/vda, etc.
```

### API keys

Keys are derived deterministically from the hostname. To override one, set the option in your host config:

```nix
{ ... }: {
  media-server.apiKeys.sonarr = "my-custom-key";
}
```

To use external secret files (keeping keys out of the repo entirely):

```nix
{ ... }: {
  media-server.apiKeys.sonarr = builtins.readFile ./secrets/sonarr-key;
}
```

Then add `secrets/` to `.gitignore`.

### Firewall

Each service exposes its port on the tailnet only unless `openFirewall = true` is set. To expose a service on the LAN as well, set `openFirewall = true` in its host config or open the port directly:

```nix
networking.firewall.interfaces."enp0s3".allowedTCPPorts = [ 8989 7878 ];
```

### VPN confinement

Deluge can be isolated in a dedicated network namespace with a WireGuard VPN to anonymize torrent traffic. This provides a built-in kill switch — if the VPN drops, Deluge has no network access.

The module expects a standard WireGuard `.conf` file. This file contains a PrivateKey — **treat it as a secret and never commit it to the repository.**

#### Generating a config (Proton VPN)

Proton VPN provides standard WireGuard `.conf` files directly from their web dashboard.

1. Log in at [account.protonvpn.com](https://account.protonvpn.com)
2. Go to **Account → Downloads → WireGuard configuration**
3. Select a **P2P** server (double-arrow icon)
4. Enable **NAT-PMP (port forwarding)** under VPN options
5. Download the `.conf` file
6. Copy the private key to the server to a file in `/etc/nixos/secrets/vpn-key`
7. set permissions for key:
```bash
ssh media-server

# with super user privileges
chmod 600 /etc/nixos/secrets/vpn-key
```

#### Enabling

Open `hosts/media-server/default.nix` and copy the non-secret fields from the wireguard configuration into the `vpn` block:

```nix
media-server = {
  vpn.enable = true;
  vpn.privateKeyFile = "/etc/nixos/secrets/vpn-key";
  # If your provider assigns both IPv4 and IPv6 addresses, pass both as a list.
  vpn.address = [ "10.2.0.2/32" "2a07:b944::2:2/128" ];  # from [Interface] Address
  vpn.peerPublicKey = "...";                            # from [Peer] PublicKey
  vpn.endpoint = "...";                                 # from [Peer] Endpoint
  vpn.dns = [ "10.2.0.1" "2a07:b944::2:1" ];            # from [Interface] DNS
  deluge.vpnConfinement = true;
};
```

### Wi-Fi fallback uplink

The 10GbE link runs over Thunderbolt and can drop after a fatal AER. A Wi-Fi uplink keeps the server reachable (and lets Gotify deliver its queued notifications) while the link is down. It stays at a higher route metric than the wired NIC, so it is only used when the wired link has no route.

Requires a Wi-Fi card or USB adapter supported by the kernel.

1. Create the PSK file on the server:

   ```bash
   install -m 600 /dev/null /etc/nixos/secrets/wireless.conf
   echo 'psk_fallback=your-wifi-passphrase' > /etc/nixos/secrets/wireless.conf
   ```

2. Enable it in `hosts/media-server/default.nix`:

   ```nix
   media-server.fallbackWifi = {
     enable = true;
     ssid = "YourSSID";
   };
   ```

3. Rebuild, then confirm the interface associated. If it is soft-blocked, run `rfkill unblock wifi`.

## CI binary cache (Cachix, optional)

The local packages in `pkgs/` pin versions ahead of nixpkgs, so CI compiles them from source on every run unless you provide a binary cache. To set one up:

1. Create a free cache at [cachix.org](https://www.cachix.org) and note its **name** and **public key** (cache settings → Public Key).
2. Create an API token with push permission (cachix.org → tokens).
3. In CircleCI → Project Settings → Environment Variables, add:
   - `CACHIX_CACHE` — the cache name
   - `CACHIX_PUBLIC_KEY` — the cache's public key
   - `CACHIX_AUTH_TOKEN` — the API token

Without these, CI simply builds everything from source (slower, but nothing breaks).
