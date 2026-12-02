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


def mover_generation(path):
    if not path:
        return None
    try:
        info = os.stat(path)
    except FileNotFoundError:
        return None
    return info.st_mtime_ns


@dataclass
class FileIndex:
    by_path: dict[str, tuple[int, int]]
    by_inode: dict[tuple[int, int], set[str]]

    @classmethod
    def scan(cls, roots: Iterable[str]):
        by_path = {}
        by_inode = defaultdict(set)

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
                    except OSError:
                        # The entry can disappear during a scan. The event that
                        # removed it is handled separately.
                        continue
                    if not stat.S_ISREG(info.st_mode):
                        continue
                    key = (info.st_dev, info.st_ino)
                    by_path[path] = key
                    by_inode[key].add(path)
        return cls(by_path, dict(by_inode))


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
        log(f"labeled {len(selected)} torrent(s) with {args.label}")
        return True
    except Exception as error:
        log(f"Deluge operation failed: {error}")
        return False


class Watcher:
    def __init__(self, args):
        self.args = args
        self.associations = {}
        self.deletions = {}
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

    def reindex(self):
        now = time.monotonic()
        if not self.mounts_ok():
            # Retry the cheap mount check sooner than a full rescan.
            self.next_reindex = now + 30
            return
        generation = mover_generation(self.args.mover_lock)
        library = FileIndex.scan([self.args.library_root])
        torrents = FileIndex.scan(self.args.torrent_root)
        if mover_generation(self.args.mover_lock) != generation:
            # A group moved between branches while scanning, so the union
            # inode keys of the two trees do not line up. Scan again later.
            log("mover changed storage during scan; reindexing later")
            self.next_reindex = now + 60
            return
        self.associations = build_associations(library, torrents)
        self.refresh_watches()
        self.next_reindex = now + self.args.rescan_seconds
        log(f"indexed {len(self.associations)} library link(s)")

    def process_deletions(self):
        if not self.deletions or not self.mounts_ok():
            return
        generation = mover_generation(self.args.mover_lock)
        library = FileIndex.scan([self.args.library_root])
        torrents = FileIndex.scan(self.args.torrent_root)
        if mover_generation(self.args.mover_lock) != generation:
            # The mover changes a hardlink group's branch and therefore its
            # union inode key. A torn scan could mistake a file that is still
            # in the library for a removed one, so keep the deletions pending.
            log("mover changed storage during scan; will retry")
            self.last_attempt = time.monotonic() + 60
            return
        candidates = select_candidate_paths(self.deletions, library, torrents)
        if apply_labels(candidates, library, torrents, self.args):
            self.deletions.clear()
        # Pending deletions retain their old associations independently of this
        # refresh, so a failed Deluge call can be retried safely.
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
            for event in events:
                if event.mask & flags.Q_OVERFLOW:
                    log("event queue overflow; missed deletions will not be guessed")
                    # Confirmed deletions are still valid. Only discard moves:
                    # their MOVED_TO may have been lost to the overflow.
                    self.moves.clear()
                    self.reindex()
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
                    if not is_dir and path in self.associations:
                        self.moves[event.cookie] = (path, self.associations[path], now)
                    self.dirty = True
                if event.mask & flags.MOVED_TO:
                    self.moves.pop(event.cookie, None)
                    self.dirty = True
                if event.mask & flags.CREATE:
                    self.dirty = True
                if event.mask & flags.DELETE:
                    if not is_dir and path in self.associations:
                        self.deletions[path] = self.associations[path]
                    self.dirty = True
                self.last_event = now

            for cookie, (path, torrent_paths, timestamp) in list(self.moves.items()):
                if now - timestamp >= 5:
                    self.deletions[path] = torrent_paths
                    del self.moves[cookie]
                    self.last_event = now

            if self.deletions and now - self.last_event >= 2 and now - self.last_attempt >= 10:
                self.last_attempt = now
                self.process_deletions()
            if self.dirty and now - self.last_event >= 2:
                self.reindex()
                self.dirty = False
            if now >= self.next_reindex:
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
    parser.add_argument("--mover-lock")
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
