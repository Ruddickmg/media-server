#!/usr/bin/env python3
import argparse
import json
import os
import stat
import sys
import time
import urllib.request
from collections import defaultdict
from dataclasses import dataclass
from typing import Iterable

from inotify_simple import INotify, flags, masks

LABEL = "library-deleted"
STATUS_KEYS = ["files", "download_location", "name"]
WATCH_MASK = (
    flags.CREATE
    | flags.DELETE
    | masks.MOVE
    | flags.DELETE_SELF
    | flags.MOVE_SELF
    | flags.ONLYDIR
)


def log(message):
    print(f"library-deletions: {message}", file=sys.stderr, flush=True)


def file_generation(path):
    if not path:
        return None
    try:
        info = os.stat(path)
    except FileNotFoundError:
        return None
    return info.st_mtime_ns


def storage_generation(args):
    # The lock is truncated when a pass starts, so its mtime changes even if
    # the pass finishes before the second sample.
    return (file_generation(args.mover_lock), file_generation(args.mover_active))


def mover_busy(args):
    # media-tier writes this marker just before relocating files and removes
    # it on exit. The lock alone is not enough: a scan that begins while a
    # pass is already running would see an unchanged lock mtime.
    return bool(args.mover_active) and os.path.exists(args.mover_active)


@dataclass
class FileIndex:
    by_path: dict[str, tuple[int, int]]
    by_inode: dict[tuple[int, int], set[str]]
    errors: int = 0

    @classmethod
    def scan(cls, roots: Iterable[str]):
        by_path = {}
        by_inode = defaultdict(set)
        errors = 0

        def walk_error(error):
            raise error

        for root in roots:
            if not os.path.isdir(root):
                raise FileNotFoundError(f"scan root is missing: {root}")
            for dirpath, dirnames, filenames in os.walk(root, onerror=walk_error):
                dirnames.sort()
                filenames.sort()
                for filename in filenames:
                    path = os.path.join(dirpath, filename)
                    try:
                        info = os.stat(path, follow_symlinks=False)
                    except FileNotFoundError:
                        # The entry can disappear during a scan. The event that
                        # removed it is handled separately.
                        continue
                    except OSError:
                        # An unreadable entry is not a missing one. Counting it
                        # keeps a partial index from looking like a deletion.
                        errors += 1
                        continue
                    if not stat.S_ISREG(info.st_mode):
                        continue
                    key = (info.st_dev, info.st_ino)
                    by_path[path] = key
                    by_inode[key].add(path)
        return cls(by_path, dict(by_inode), errors)


def build_associations(library: FileIndex, torrents: FileIndex):
    associations = {}
    for path, key in library.by_path.items():
        torrent_paths = torrents.by_inode.get(key)
        if torrent_paths:
            associations[path] = set(torrent_paths)
    return associations


def select_candidate_paths(deletions, library: FileIndex, torrents: FileIndex):
    candidates = {}
    for library_path, old_torrent_paths in deletions.items():
        # An *arr upgrade replaces the old release at the same path (the naming
        # formats carry no quality token), so the old hardlink disappears while
        # a new file takes its place. That is not a removal: the torrent should
        # keep seeding until its tracker requirement is met, so never label a
        # path that has been recreated, whatever its new inode is.
        if library_path in library.by_path:
            log(f"{library_path} was replaced; not labeling")
            continue
        current_keys = {
            torrents.by_path[path]
            for path in old_torrent_paths
            if path in torrents.by_path
        }
        if not current_keys:
            log(f"no remaining torrent links for {library_path}; not labeling")
            continue
        if any(key in library.by_inode for key in current_keys):
            # A rename or a newly created library link means this content is
            # still represented in the library.
            continue
        current_paths = set()
        for key in current_keys:
            current_paths.update(torrents.by_inode[key])
        candidates[library_path] = current_paths
    return candidates


def select_torrent_ids(candidates, library: FileIndex, torrents: FileIndex, status):
    path_to_ids = defaultdict(set)
    torrent_files = {}
    for torrent_id, info in status.items():
        base = info.get("download_location")
        files = info.get("files")
        if not isinstance(base, str) or not isinstance(files, list) or not files:
            continue
        paths = []
        for entry in files:
            relative = entry.get("path") if isinstance(entry, dict) else None
            if not isinstance(relative, str) or not relative:
                paths = []
                break
            paths.append(os.path.normpath(os.path.join(base, relative)))
        if not paths:
            continue
        for path in paths:
            path_to_ids[path].add(torrent_id)
        torrent_files[torrent_id] = paths

    selected = set()
    for candidate_paths in candidates.values():
        for path in candidate_paths:
            for torrent_id in path_to_ids.get(path, ()):
                # Files that were never downloaded are absent from the torrent
                # tree and cannot have a library hardlink. Only existing files
                # decide whether the torrent is still represented in the library.
                if any(
                    torrents.by_path[torrent_path] in library.by_inode
                    for torrent_path in torrent_files[torrent_id]
                    if torrent_path in torrents.by_path
                ):
                    # Another file in this torrent still has a library copy.
                    continue
                selected.add(torrent_id)
    return selected


def deluge_call(opener, url, method, params):
    payload = json.dumps({"method": method, "params": params, "id": 1}).encode()
    request = urllib.request.Request(
        url, data=payload, headers={"Content-Type": "application/json"}
    )
    with opener.open(request, timeout=20) as response:
        body = json.load(response)
    if body.get("error"):
        raise RuntimeError(body["error"].get("message", body["error"]))
    return body.get("result")


def apply_labels(candidates, library, torrents, args):
    if not candidates:
        return True

    import http.cookiejar

    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
    )
    try:
        if not deluge_call(opener, args.deluge_url, "auth.login", [args.deluge_password]):
            raise RuntimeError("authentication failed")
        status = deluge_call(opener, args.deluge_url, "web.update_ui", [STATUS_KEYS, {}])
        if not status.get("connected"):
            raise RuntimeError("Deluge is not connected to the daemon")
        torrents_status = status.get("torrents")
        if not isinstance(torrents_status, dict):
            raise RuntimeError("Deluge returned invalid torrent status")
        selected = select_torrent_ids(candidates, library, torrents, torrents_status)
        if not selected:
            return True
        if args.dry_run:
            for torrent_id in sorted(selected):
                log(f"dry run: would label {torrent_id} {args.label}")
            return True
        for torrent_id in sorted(selected):
            deluge_call(opener, args.deluge_url, "label.set_torrent", [torrent_id, args.label])
        names = ", ".join(
            str(torrents_status.get(torrent_id, {}).get("name", torrent_id))
            for torrent_id in sorted(selected)
        )
        log(f"labeled {len(selected)} torrent(s) with {args.label}: {names}")
        return True
    except Exception as error:
        log(f"Deluge operation failed: {error}")
        return False


class Watcher:
    def __init__(self, args):
        self.args = args
        self.associations = {}
        # Snapshot from before the last rebuild. Deletions that happen while a
        # scan is running are read after it, when the deleted path is already
        # absent from the fresh index.
        self.previous_associations = {}
        self.deletions = {}
        self.deletion_times = {}
        self.moves = {}
        self.watch_paths = {}
        self.dirty = False
        self.last_event = time.monotonic()
        self.next_reindex = 0.0
        self.last_attempt = 0.0
        self.inotify = INotify()

    def mounts_ok(self):
        if self.args.no_mount_check:
            return True
        missing = [path for path in self.args.mount if not os.path.ismount(path)]
        if missing:
            log(f"storage is not fully mounted ({', '.join(missing)}); not labeling")
            return False
        return True

    def refresh_watches(self):
        watched = set(self.watch_paths.values())
        for dirpath, dirnames, _ in os.walk(self.args.library_root):
            dirnames.sort()
            if dirpath in watched:
                continue
            try:
                wd = self.inotify.add_watch(dirpath, WATCH_MASK)
            except FileNotFoundError:
                # The directory can disappear between os.walk and add_watch.
                continue
            self.watch_paths[wd] = dirpath
            watched.add(dirpath)

    def association_for(self, path):
        if path in self.associations:
            return self.associations[path]
        # The event was queued while the last scan was running, so the file is
        # absent from the new index but present in the snapshot before it.
        return self.previous_associations.get(path)

    def storage_scan(self):
        """Return fresh library/torrent indexes, or None if the view is torn."""
        if not self.mounts_ok():
            return None
        if mover_busy(self.args):
            return None
        generation = storage_generation(self.args)
        library = FileIndex.scan([self.args.library_root])
        torrents = FileIndex.scan(self.args.torrent_root)
        if library.errors or torrents.errors:
            log(
                f"could not stat {library.errors + torrents.errors} "
                "entries; indexes discarded"
            )
            return None
        if mover_busy(self.args) or storage_generation(self.args) != generation:
            # A group moved between branches while scanning, so the union
            # inode keys of the two trees do not line up. Scan again later.
            log("mover changed storage during scan; indexes discarded")
            return None
        return library, torrents

    def reindex(self):
        now = time.monotonic()
        scan = self.storage_scan()
        if scan is None:
            # Retry the cheap checks sooner than a full rescan. While a mover
            # pass is running there is nothing useful to index anyway.
            self.next_reindex = now + 30
            return
        library, torrents = scan
        self.previous_associations = self.associations
        self.associations = build_associations(library, torrents)
        self.refresh_watches()
        self.next_reindex = now + self.args.rescan_seconds
        log(f"indexed {len(self.associations)} library link(s)")

    def process_deletions(self):
        if not self.deletions:
            return
        now = time.monotonic()
        grace = self.args.delete_grace_seconds
        # An import that replaces the old file can leave the path missing for a
        # while. Only act on deletions that stayed absent for the whole window;
        # select_candidate_paths then rejects a path that was recreated anyway.
        ready = {
            path: torrent_paths
            for path, torrent_paths in self.deletions.items()
            if now - self.deletion_times.get(path, now) >= grace
        }
        if not ready:
            self.last_attempt = now
            return
        scan = self.storage_scan()
        if scan is None:
            # Keep pending deletions and revalidate them against a stable view.
            self.last_attempt = time.monotonic() + 60
            return
        library, torrents = scan
        candidates = select_candidate_paths(ready, library, torrents)
        if apply_labels(candidates, library, torrents, self.args):
            for path in ready:
                self.deletions.pop(path, None)
                self.deletion_times.pop(path, None)
        # Pending deletions retain their old associations independently of this
        # refresh, so a failed Deluge call can be retried safely.
        self.previous_associations = self.associations
        self.associations = build_associations(library, torrents)
        self.refresh_watches()
        self.next_reindex = time.monotonic() + self.args.rescan_seconds
        self.dirty = False

    def run(self):
        self.refresh_watches()
        self.reindex()
        log("watching for library deletions")
        while True:
            events = self.inotify.read(timeout=1000)
            now = time.monotonic()
            scanned = False
            for event in events:
                if event.mask & flags.Q_OVERFLOW:
                    log("event queue overflow; missed deletions will not be guessed")
                    # Confirmed deletions are still valid. Only discard moves:
                    # their MOVED_TO may have been lost to the overflow.
                    self.moves.clear()
                    self.reindex()
                    scanned = True
                    continue
                if event.mask & flags.IGNORED:
                    self.watch_paths.pop(event.wd, None)
                    continue
                parent = self.watch_paths.get(event.wd)
                if parent is None:
                    continue
                path = os.path.join(parent, event.name)
                is_dir = bool(event.mask & flags.ISDIR)

                if event.mask & flags.MOVED_FROM:
                    self.moves.pop(event.cookie, None)
                    torrent_paths = None if is_dir else self.association_for(path)
                    if torrent_paths is not None:
                        self.moves[event.cookie] = (path, torrent_paths, now)
                    self.dirty = True
                if event.mask & flags.MOVED_TO:
                    self.moves.pop(event.cookie, None)
                    self.dirty = True
                if event.mask & flags.CREATE:
                    self.dirty = True
                if event.mask & flags.DELETE:
                    torrent_paths = None if is_dir else self.association_for(path)
                    if torrent_paths is not None:
                        self.deletions[path] = torrent_paths
                        self.deletion_times[path] = now
                    self.dirty = True
                self.last_event = now

            for cookie, (path, torrent_paths, timestamp) in list(self.moves.items()):
                if now - timestamp >= 5:
                    self.deletions[path] = torrent_paths
                    self.deletion_times[path] = now
                    del self.moves[cookie]
                    self.last_event = now

            # Only one rebuild per read cycle. An event queued while a scan is
            # running is read next iteration, and the single previous
            # association snapshot still predates it.
            if (
                not scanned
                and self.deletions
                and now - self.last_event >= 2
                and now - self.last_attempt >= 10
            ):
                self.last_attempt = now
                self.process_deletions()
                scanned = True
            if not scanned and self.dirty and now - self.last_event >= 2:
                self.reindex()
                self.dirty = False
                scanned = True
            if not scanned and now >= self.next_reindex:
                self.reindex()


def parse_args():
    parser = argparse.ArgumentParser(description="Label torrents whose library hardlinks were deleted")
    parser.add_argument("--library-root", default="/media/data/library")
    parser.add_argument("--torrent-root", action="append")
    parser.add_argument("--mount", action="append", default=[])
    parser.add_argument("--no-mount-check", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--label", default=LABEL)
    parser.add_argument("--rescan-seconds", type=int, default=300)
    parser.add_argument("--delete-grace-seconds", type=int, default=60)
    parser.add_argument("--mover-lock")
    parser.add_argument("--mover-active")
    parser.add_argument("--deluge-url", default="http://127.0.0.1:8112/json")
    parser.add_argument("--deluge-password", default="deluge")
    args = parser.parse_args()
    if not args.torrent_root:
        args.torrent_root = ["/media/data/torrents/complete", "/media/data/torrents/xseeds"]
    return args


def main():
    args = parse_args()
    try:
        Watcher(args).run()
    except Exception as error:
        log(f"fatal: {error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
