#!/usr/bin/env python3
"""
MovistX LT3 Turbo Streaming Daemon (libtorrent-rasterbar 2.1+ C++ native arm64).
v1.5.2 Consensus Optimizations:
- Event-driven piece_finished_alert + threading.Condition wakeup (<1ms piece handoff)
- Dynamic sliding-window piece_priority (7=playhead+MKV tail Cues, 4=+4..+24 readahead, 1=base)
- Deduped reprioritization without <2 dead-zone starvation
- Simultaneous all-tracker announce + fast unchoke slots (16, 5s optimistic)
- 512 KB aligned stream reads, persistent DHT, 0B cleanup on switch/quit
"""

import argparse
import json
import mimetypes
import os
import re
import shutil
import signal
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import libtorrent as lt

VIDEO_EXTS = {
    ".mkv", ".mp4", ".m4v", ".mov", ".avi", ".webm", ".ts", ".m2ts", ".mpg", ".mpeg", ".flv", ".wmv"
}

FAST_TRACKERS = [
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
    "udp://open.demonii.com:1337/announce",
    "udp://open.tracker.cl:1337/announce",
    "udp://tracker.qu.ax:6969/announce",
    "udp://tracker-udp.gbitt.info:80/announce",
    "udp://tracker.startwork.cv:1337/announce",
    "udp://tracker.corpscorp.online:80/announce",
    "udp://tracker.bittor.pw:1337/announce",
    "udp://tracker2.dler.org:80/announce",
    "udp://tracker.dler.org:6969/announce",
    "http://tracker.dler.com:6969/announce",
    "http://tracker.dler.org:6969/announce",
    "udp://explodie.org:6969/announce",
    "https://tracker.aburaya.live:443/announce",
    "https://track3r.site:443/announce",
    "https://t1.hloli.org:443/announce",
    "http://tracker.edkj.club:6969/announce",
    "udp://tracker.t-rb.org:6969/announce",
    "udp://tracker.ixuexi.click:6969/announce",
    "udp://tracker.edkj.club:6969/announce",
    "udp://tracker.tryhackx.org:6969/announce",
    "udp://tracker.peerfect.org:6969/announce",
    "udp://tracker.opentrackr.com:6969/announce",
    "udp://tracker.ilibr.org:6969/announce",
    "udp://mail.segso.net:6969/announce",
    "udp://tracker.ducks.party:1984/announce",
    "udp://tracker.nyaa.vc:6969/announce",
    "udp://tracker.gmi.gd:6969/announce",
    "http://tracker.opentrackr.org:1337/announce",
    "udp://exodus.desync.com:6969/announce",
    "udp://opentracker.io:6969/announce",
]


def log(msg: str) -> None:
    sys.stderr.write(f"[MovistX/LT3] {msg}\n")
    sys.stderr.flush()


class TorrentEntry:
    def __init__(self, tid: int, handle, save_dir: str, file_idx: int, file_path: str, file_offset: int, file_size: int, piece_len: int, num_pieces: int):
        self.tid = tid
        self.handle = handle
        self.save_dir = save_dir
        self.file_idx = file_idx
        self.file_path = file_path
        self.file_offset = file_offset
        self.file_size = file_size
        self.piece_len = piece_len
        self.num_pieces = num_pieces
        self.start_piece = file_offset // piece_len
        self.end_piece = (file_offset + max(0, file_size - 1)) // piece_len
        self.lock = threading.RLock()
        self.cond = threading.Condition(self.lock)
        self.stream_gen = 0
        self.last_deadline_piece = -999
        self.last_prio_time = 0.0
        self.prev_hot_pieces: set[int] = set()
        self.last_was_laser = False
        self.closed = False
        self.piece_buffers: dict[int, bytes] = {}
        self.pending_reads: set[int] = set()

    def read_piece_bytes(self, piece: int, timeout: float = 15.0) -> bytes | None:
        t0 = time.monotonic()
        with self.cond:
            if piece in self.piece_buffers:
                return self.piece_buffers[piece]
            if piece not in self.pending_reads:
                self.pending_reads.add(piece)
                self.handle.read_piece(piece)
            while piece not in self.piece_buffers:
                if self.closed or time.monotonic() - t0 > timeout:
                    self.pending_reads.discard(piece)
                    return None
                self.cond.wait(timeout=0.1)
            return self.piece_buffers.get(piece)

    def prioritize_from(self, piece: int, force_reset: bool = False) -> None:
        with self.lock:
            if self.closed or not self.handle.is_valid():
                return
            now = time.monotonic()
            laser_mode = not self.handle.have_piece(piece)
            if (not force_reset and piece == self.last_deadline_piece and laser_mode == self.last_was_laser
                    and (now - self.last_prio_time) < 0.20):
                return
            self.last_deadline_piece = piece
            self.last_was_laser = laser_mode
            self.last_prio_time = now
            if force_reset:
                self.handle.clear_piece_deadlines()

            new_hot: set[int] = set()
            max_piece = min(self.end_piece, self.num_pieces - 1)

            if laser_mode:
                # Laser-focus: cold start / seek miss - concentrate peers on the missing playhead piece
                if self.start_piece <= piece <= max_piece:
                    new_hot.add(piece)
                    self.handle.piece_priority(piece, 7)
                    self.handle.set_piece_deadline(piece, 0)
                p1 = piece + 1
                if self.start_piece <= p1 <= max_piece:
                    new_hot.add(p1)
                    if not self.handle.have_piece(p1):
                        self.handle.piece_priority(p1, 2)
                        self.handle.set_piece_deadline(p1, 800)
                if self.start_piece <= self.end_piece <= max_piece and self.end_piece != piece:
                    new_hot.add(self.end_piece)
                    if not self.handle.have_piece(self.end_piece):
                        self.handle.piece_priority(self.end_piece, 7)
                        self.handle.set_piece_deadline(self.end_piece, 50)
            else:
                # Sliding window: stream is flowing (playhead piece already available)
                for offset, dl in ((1, 0), (2, 25), (3, 50), (4, 75)):
                    p = piece + offset
                    if p > max_piece:
                        break
                    if p >= self.start_piece:
                        new_hot.add(p)
                        if not self.handle.have_piece(p):
                            self.handle.piece_priority(p, 7)
                            self.handle.set_piece_deadline(p, dl)

                # Prioritize MKV tail metadata region (Cues, Info, SeekHead)
                if self.start_piece <= self.end_piece <= max_piece:
                    for offset in range(-1, 3):  # end_piece-1 to end_piece+2
                        tail_p = self.end_piece + offset
                        if self.start_piece <= tail_p <= max_piece:
                            new_hot.add(tail_p)
                            if not self.handle.have_piece(tail_p):
                                # Higher priority for end_piece itself
                                pri = 7 if offset == 0 else 5
                                dl = 50 if offset == 0 else 400
                                self.handle.piece_priority(tail_p, pri)
                                self.handle.set_piece_deadline(tail_p, dl)

                for offset in range(5, 21):  # p+5..p+20 bounded readahead
                    p = piece + offset
                    if p > max_piece:
                        break
                    if p >= self.start_piece:
                        new_hot.add(p)
                        if not self.handle.have_piece(p):
                            self.handle.piece_priority(p, 4)
                            # Reduced deadline scaling with cap for far-ahead pieces
                            deadline_ms = min(offset * 10, 200) if offset >= 15 else offset * 10
                            self.handle.set_piece_deadline(p, deadline_ms)

            # Demote stale pieces outside active window back to 0 so 100% bandwidth stays inside active window
            for old_p in self.prev_hot_pieces - new_hot:
                if self.start_piece <= old_p <= max_piece and not self.handle.have_piece(old_p):
                    self.handle.piece_priority(old_p, 0)

            self.prev_hot_pieces = new_hot


SUB_EXTS = {".srt", ".ass", ".ssa", ".vtt", ".sub"}
VI_FILE = re.compile(r"(?:^|[._ \-\[\(/])(?:vie|vi|vn|viet|vietnamese|vietsub)(?:[\]\)])?(?:[._\-](?:forced|sdh|cc))?$|vietnam|vietsub", re.I)
VI_NAME = re.compile(r"viet|vi\u1ec7t|l\u1ed3ng ti\u1ebfng|thuy\u1ebft minh", re.I)


def _vint(buf: bytes, pos: int, keep_marker: bool):
    """EBML variable-length integer -> (value, next_pos). Value None means 'unknown size'."""
    first = buf[pos]
    length = 9 - first.bit_length()
    if first == 0 or pos + length > len(buf):
        raise IndexError
    value = first if keep_marker else first & ((1 << (8 - length)) - 1)
    for byte in buf[pos + 1:pos + length]:
        value = value << 8 | byte
    if not keep_marker and value == (1 << (7 * length)) - 1:
        value = None
    return value, pos + length


def _elements(buf: bytes, pos: int, end: int):
    while pos < end:
        eid, pos = _vint(buf, pos, True)
        size, pos = _vint(buf, pos, False)
        stop = None if size is None else pos + size
        yield eid, pos, stop
        if stop is None:
            return
        pos = stop


def mkv_vietnamese(buf: bytes):
    """(has_vi_audio, has_vi_sub) from the head of a Matroska file, or None if Tracks is not in `buf` yet."""
    try:
        for eid, start, stop in _elements(buf, 0, len(buf)):
            if eid != 0x18538067:  # Segment
                continue
            for cid, cstart, cstop in _elements(buf, start, len(buf)):
                if cid != 0x1654AE6B:  # Tracks
                    continue
                if cstop is None or cstop > len(buf):
                    return None
                audio = subs = False
                for tid, tstart, tstop in _elements(buf, cstart, cstop):
                    if tid != 0xAE:
                        continue
                    f = {i: buf[a:b] for i, a, b in _elements(buf, tstart, tstop)}
                    kind = int.from_bytes(f.get(0x83, b""), "big")
                    lang = f.get(0x22B59D) or f.get(0x22B59C, b"eng")
                    lang = lang.rstrip(b"\0").decode("ascii", "replace").lower().split("-")[0]
                    vi = lang in ("vi", "vie") or bool(VI_NAME.search(f.get(0x536E, b"").decode("utf-8", "replace")))
                    audio |= vi and kind == 2
                    subs |= vi and kind == 17
                return audio, subs
    except IndexError:
        pass
    return None


LOCAL_EXTS = {".mkv", ".webm"}
LOCAL_READ = 4 * 1024 * 1024
LOCAL_MAX_FILES = 5000


def scan_local_folder(folder: str) -> dict:
    """Duyệt thư mục máy, đọc 4MB đầu mỗi file .mkv/.webm, dò track Việt."""
    if not folder or not os.path.isdir(folder):
        return {"error": "thư mục không tồn tại", "path": folder, "files": []}
    files = []
    seen = 0
    for root, dirs, names in os.walk(folder):
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for name in sorted(names):
            if seen >= LOCAL_MAX_FILES:
                break
            if os.path.splitext(name)[1].lower() not in LOCAL_EXTS:
                continue
            seen += 1
            full = os.path.join(root, name)
            try:
                with open(full, "rb") as fh:
                    buf = fh.read(LOCAL_READ)
                size = os.path.getsize(full)
            except OSError:
                continue
            found = mkv_vietnamese(buf)
            files.append({
                "path": full,
                "name": name,
                "dir": os.path.relpath(root, folder),
                "size": size,
                "vi_audio": bool(found and found[0]),
                "vi_sub": bool(found and found[1]),
                "known": found is not None,
            })
        if seen >= LOCAL_MAX_FILES:
            break
    # Lồng tiếng lên trước, rồi sub Việt, rồi tên.
    files.sort(key=lambda f: (not f["vi_audio"], not f["vi_sub"], f["name"].lower()))
    return {"path": folder, "truncated": seen >= LOCAL_MAX_FILES, "files": files}


class LT3Engine:
    def __init__(self, state_dir: str, cache_dir: str):
        self.state_dir = state_dir
        self.cache_dir = cache_dir
        os.makedirs(self.state_dir, exist_ok=True)
        shutil.rmtree(self.cache_dir, ignore_errors=True)
        os.makedirs(self.cache_dir, exist_ok=True)
        self.dht_file = os.path.join(self.state_dir, "lt_dht.dat")

        alert_mask = (
            lt.alert.category_t.piece_progress_notification
            | lt.alert.category_t.status_notification
            | lt.alert.category_t.error_notification
            | lt.alert.category_t.storage_notification
        )
        settings = {
            "listen_interfaces": "0.0.0.0:0",
            "enable_dht": True,
            "enable_lsd": True,
            "enable_upnp": False,
            "enable_natpmp": False,
            "dht_bootstrap_nodes": "router.bittorrent.com:6881,router.utorrent.com:6881,dht.transmissionbt.com:6881,dht.aelitis.com:6881",
            "torrent_connect_boost": 255,
            "connection_speed": 200,
            "connections_limit": 200,
            "peer_connect_timeout": 3,
            "close_redundant_connections": False,
            "min_reconnect_time": 1,
            "request_timeout": 5,
            "piece_timeout": 4,
            "inactivity_timeout": 20,
            "strict_end_game_mode": True,
            "mixed_mode_algorithm": 0,
            "enable_outgoing_utp": True,
            "enable_incoming_utp": True,
            "send_buffer_watermark": 2 * 1024 * 1024,
            "recv_socket_buffer_size": 2 * 1024 * 1024,
            "whole_pieces_threshold": 5,
            "request_queue_time": 1,
            "max_out_request_queue": 1500,
            "allow_multiple_connections_per_ip": True,
            "announce_to_all_trackers": True,
            "announce_to_all_tiers": True,
            "unchoke_slots_limit": 16,
            "optimistic_unchoke_interval": 5,
            "disk_write_mode": int(lt.mmap_write_mode_t.always_pwrite),
            "disk_io_write_mode": int(lt.io_buffer_mode_t.enable_os_cache),
            "use_write_cache": False,
            "alert_mask": alert_mask,
        }
        self.ses = lt.session(settings)
        if os.path.exists(self.dht_file):
            try:
                self.ses.load_state(lt.bdecode(open(self.dht_file, "rb").read()))
                log("loaded persistent DHT state")
            except Exception as e:
                log(f"DHT load skipped: {e}")

        self.lock = threading.Lock()
        self.next_id = 1
        self.entries: dict[int, TorrentEntry] = {}
        self.probes: dict[str, TorrentEntry] = {}
        self.probe_dir = os.path.join(self.state_dir, "probe")
        shutil.rmtree(self.probe_dir, ignore_errors=True)
        self.stopping = False
        self.alert_thread = threading.Thread(target=self._alert_loop, daemon=True)
        self.alert_thread.start()

    def _alert_loop(self) -> None:
        while not self.stopping:
            try:
                if self.ses.wait_for_alert(150) is None:
                    continue
                alerts = self.ses.pop_alerts()
                if not alerts:
                    continue
                should_wake = False
                read_alerts = []
                for a in alerts:
                    if isinstance(a, lt.piece_finished_alert):
                        should_wake = True
                    elif isinstance(a, lt.read_piece_alert):
                        read_alerts.append(a)
                if should_wake or read_alerts:
                    with self.lock:
                        snapshot = list(self.entries.values()) + list(self.probes.values())
                    for a in read_alerts:
                        for e in snapshot:
                            if e.handle == a.handle:
                                with e.cond:
                                    e.pending_reads.discard(a.piece)
                                    if a.buffer is not None and a.size > 0:
                                        e.piece_buffers[a.piece] = bytes(a.buffer)
                                        while len(e.piece_buffers) > 4:
                                            del e.piece_buffers[next(iter(e.piece_buffers))]
                                    e.cond.notify_all()
                                break
                    if should_wake:
                        for e in snapshot:
                            with e.cond:
                                e.cond.notify_all()
            except Exception:
                time.sleep(0.05)

    def save_dht(self) -> None:
        try:
            data = lt.bencode(self.ses.save_state())
            tmp = self.dht_file + ".tmp"
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, self.dht_file)
        except Exception:
            pass

    def _pick_video_file(self, fs, preferred_idx):
        n = fs.num_files()

        def is_vid(i):
            _, ext = os.path.splitext(fs.file_path(i).lower())
            return ext in VIDEO_EXTS

        if preferred_idx is not None and 0 <= preferred_idx < n and is_vid(preferred_idx):
            return preferred_idx
        vids = [i for i in range(n) if is_vid(i)]
        if vids:
            return max(vids, key=lambda i: fs.file_size(i))
        return max(range(n), key=lambda i: fs.file_size(i))

    def probe(self, magnet: str, preferred_idx=None, timeout: float = 25.0) -> dict:
        """Look for Vietnamese audio/subtitles by reading only the file list and the MKV header."""
        result = {"audio": False, "sub": False, "external": False, "known": False}
        params = lt.parse_magnet_uri(magnet)
        key = str(params.info_hashes.get_best())
        save_dir = os.path.join(self.probe_dir, key)
        with self.lock:
            # never touch a torrent that is playing or already being probed
            if key in self.probes or self.ses.find_torrent(params.info_hashes.get_best()).is_valid():
                return result
            params.trackers = list(dict.fromkeys(list(params.trackers) + FAST_TRACKERS))
            params.save_path = save_dir
            params.flags |= lt.torrent_flags.default_dont_download
            entry = TorrentEntry(0, self.ses.add_torrent(params), save_dir, 0, "", 0, 0, 1, 0)
            self.probes[key] = entry
        h = entry.handle
        deadline = time.monotonic() + timeout
        try:
            while not h.status().has_metadata:
                if entry.closed or time.monotonic() > deadline:
                    return result
                time.sleep(0.1)
            ti = h.torrent_file()
            fs = ti.orig_files() if hasattr(ti, "orig_files") else ti.files()
            idx = self._pick_video_file(fs, preferred_idx)
            video = fs.file_path(idx)
            stem = os.path.splitext(os.path.basename(video))[0].lower()
            episodic = sum(os.path.splitext(fs.file_path(i))[1].lower() in VIDEO_EXTS for i in range(fs.num_files())) > 1
            for i in range(fs.num_files()):
                name, ext = os.path.splitext(fs.file_path(i))
                if ext.lower() in SUB_EXTS and VI_FILE.search(name) and (not episodic or stem in name.lower()):
                    result.update(sub=True, external=True)
            if not video.lower().endswith((".mkv", ".webm")):
                return result
            offset, piece_len = fs.file_offset(idx), ti.piece_length()
            data, have = b"", offset // piece_len
            for limit in (512 * 1024, 4 * 1024 * 1024):
                want = range(have, (offset + min(limit, fs.file_size(idx)) - 1) // piece_len + 1)
                for piece in want:
                    h.piece_priority(piece, 7)
                    h.set_piece_deadline(piece, 0)
                for piece in want:
                    while not h.have_piece(piece):
                        if entry.closed or time.monotonic() > deadline:
                            return result
                        time.sleep(0.05)
                    buf = entry.read_piece_bytes(piece, timeout=max(1.0, deadline - time.monotonic()))
                    if not buf:
                        return result
                    data += buf[max(0, offset - piece * piece_len):]
                    have = piece + 1
                found = mkv_vietnamese(data)
                if found:
                    result.update(audio=found[0], sub=result["sub"] or found[1], known=True)
                    if found[1]:
                        result["external"] = False
                    break
            return result
        finally:
            self._end_probe(key, entry)

    def _end_probe(self, key: str, entry: TorrentEntry) -> None:
        with self.lock:
            if self.probes.get(key) is not entry:
                return
            del self.probes[key]
            entry.closed = True
            try:
                self.ses.remove_torrent(entry.handle, lt.session.delete_files)
            except Exception:
                pass
        shutil.rmtree(entry.save_dir, ignore_errors=True)

    def add_magnet(self, magnet: str, preferred_idx=None) -> TorrentEntry:
        for key, probe in list(self.probes.items()):
            self._end_probe(key, probe)
        self.wipe_all()

        with self.lock:
            tid = self.next_id
            self.next_id += 1

        save_dir = os.path.join(self.cache_dir, f"t_{tid}")
        os.makedirs(save_dir, exist_ok=True)

        params = lt.parse_magnet_uri(magnet)
        merged = list(params.trackers)
        seen = set(merged)
        for tr in FAST_TRACKERS:
            if tr not in seen:
                merged.append(tr)
                seen.add(tr)
        params.trackers = merged
        params.save_path = save_dir
        params.storage_mode = lt.storage_mode_t.storage_mode_sparse
        h = self.ses.add_torrent(params)

        t0 = time.time()
        while not h.status().has_metadata:
            if time.time() - t0 > 24.0:
                self.ses.remove_torrent(h, lt.session.delete_files)
                shutil.rmtree(save_dir, ignore_errors=True)
                raise TimeoutError("metadata timeout after 24s")
            time.sleep(0.05)

        ti = h.torrent_file()
        fs = ti.orig_files() if hasattr(ti, "orig_files") else ti.files()
        vid_idx = self._pick_video_file(fs, preferred_idx)
        # File priority 1 unlocks per-piece priority overrides; wait for async settle before zeroing unused pieces
        prio = [0] * fs.num_files()
        prio[vid_idx] = 1
        h.prioritize_files(prio)

        rel_path = fs.file_path(vid_idx)
        full_path = os.path.join(save_dir, rel_path)
        file_offset = fs.file_offset(vid_idx)
        file_size = fs.file_size(vid_idx)
        piece_len = ti.piece_length()
        num_pieces = ti.num_pieces()

        for _ in range(80):
            if list(h.get_file_priorities()) == prio:
                break
            time.sleep(0.005)
        h.prioritize_pieces([0] * num_pieces)

        entry = TorrentEntry(tid, h, save_dir, vid_idx, full_path, file_offset, file_size, piece_len, num_pieces)
        entry.prioritize_from(entry.start_piece, force_reset=True)

        with self.lock:
            self.entries[tid] = entry

        meta_ms = int((time.time() - t0) * 1000)
        st = h.status()
        log(f"metadata ready in {meta_ms}ms id={tid} peers={st.num_peers} fileIdx={vid_idx} file={os.path.basename(rel_path)} size={file_size/1073741824:.2f}GB")
        threading.Thread(target=self.save_dht, daemon=True).start()
        return entry

    def get_entry(self, tid: int):
        with self.lock:
            return self.entries.get(tid)

    def delete_torrent(self, tid: int) -> None:
        with self.lock:
            entry = self.entries.pop(tid, None)
        if entry:
            with entry.cond:
                entry.closed = True
                entry.stream_gen += 1
                entry.cond.notify_all()
            try:
                if entry.handle.is_valid():
                    self.ses.remove_torrent(entry.handle, lt.session.delete_files)
            except Exception:
                pass
            shutil.rmtree(entry.save_dir, ignore_errors=True)

    def wipe_all(self) -> None:
        with self.lock:
            ids = list(self.entries.keys())
        for tid in ids:
            self.delete_torrent(tid)
        if os.path.isdir(self.cache_dir):
            for name in os.listdir(self.cache_dir):
                shutil.rmtree(os.path.join(self.cache_dir, name), ignore_errors=True)

    def shutdown(self) -> None:
        self.stopping = True
        self.save_dht()
        self.wipe_all()
        shutil.rmtree(self.cache_dir, ignore_errors=True)


ENGINE: LT3Engine = None


class LT3Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        return

    def _send_json(self, code: int, obj: dict):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/health" or path == "/torrents":
            with ENGINE.lock:
                items = [{"id": e.tid, "file": os.path.basename(e.file_path)} for e in ENGINE.entries.values()]
            self._send_json(200, {"engine": "libtorrent-lt3", "version": lt.__version__, "torrents": items})
            return

        if path == "/scan-local":
            folder = (qs.get("path") or [""])[0]
            self._send_json(200, scan_local_folder(folder))
            return

        if path.startswith("/stream/"):
            try:
                tid = int(path.split("/")[2])
            except Exception:
                self.send_error(400)
                return
            self._serve_stream(tid, head_only=False)
            return

        self.send_error(404)

    def do_HEAD(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path.startswith("/stream/"):
            try:
                tid = int(parsed.path.split("/")[2])
            except Exception:
                self.send_error(400)
                return
            self._serve_stream(tid, head_only=True)
            return
        self.send_error(404)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(length) if length > 0 else b""

        if path == "/torrents":
            magnet = raw.decode("utf-8", errors="replace").strip()
            if not magnet.startswith("magnet:"):
                self._send_json(400, {"error": "invalid magnet"})
                return
            pref_idx = None
            if "file_idx" in qs:
                try:
                    pref_idx = int(qs["file_idx"][0])
                except Exception:
                    pass
            try:
                entry = ENGINE.add_magnet(magnet, preferred_idx=pref_idx)
                self._send_json(200, {
                    "id": entry.tid,
                    "file_idx": entry.file_idx,
                    "file_name": os.path.basename(entry.file_path),
                    "file_size": entry.file_size,
                    "stream_path": f"/stream/{entry.tid}",
                })
            except Exception as e:
                self._send_json(500, {"error": str(e)})
            return

        if path.startswith("/torrents/") and path.endswith("/delete"):
            try:
                tid = int(path.split("/")[2])
                ENGINE.delete_torrent(tid)
                self._send_json(200, {"ok": True})
            except Exception as e:
                self._send_json(400, {"error": str(e)})
            return

        if path == "/probe":
            try:
                pref = int(qs["file_idx"][0]) if "file_idx" in qs else None
                timeout = float(qs["timeout"][0]) if "timeout" in qs else 25.0
                timeout = max(2.0, min(25.0, timeout))
                self._send_json(200, ENGINE.probe(raw.decode("utf-8", errors="replace").strip(), pref, timeout))
            except Exception as e:
                self._send_json(500, {"error": str(e)})
            return

        if path == "/wipe":
            ENGINE.wipe_all()
            self._send_json(200, {"ok": True})
            return

        self.send_error(404)

    def _serve_stream(self, tid: int, head_only: bool):
        entry = ENGINE.get_entry(tid)
        if not entry:
            log(f"stream request for tid={tid}: entry not found")
            self.send_error(404)
            return

        total = entry.file_size
        start = 0
        end = total - 1
        status = 200

        range_hdr = self.headers.get("Range")
        if range_hdr and range_hdr.startswith("bytes="):
            spec = range_hdr[6:].split(",")[0].strip()
            parts = spec.split("-", 1)
            if parts[0]:
                start = int(parts[0])
                if len(parts) > 1 and parts[1]:
                    end = min(total - 1, int(parts[1]))
            elif len(parts) > 1 and parts[1]:
                suffix = int(parts[1])
                start = max(0, total - suffix)
            status = 206

        if start < 0 or start >= total or end < start:
            log(f"stream tid={tid}: invalid range start={start} end={end} total={total}")
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{total}")
            self.end_headers()
            return

        content_len = end - start + 1
        ctype, _ = mimetypes.guess_type(entry.file_path)
        if not ctype:
            ctype = "video/x-matroska" if entry.file_path.lower().endswith(".mkv") else "application/octet-stream"

        self.send_response(status)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(content_len))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.send_header("Connection", "close")
        self.end_headers()
        if head_only:
            return

        req_piece = (entry.file_offset + start) // entry.piece_len
        is_tail_probe = (total - start) <= (4 * 1024 * 1024)
        is_small_probe = is_tail_probe or (content_len <= 4 * 1024 * 1024)
        log(f"stream tid={tid} range={start}-{end} ({content_len} bytes) piece={req_piece} small_probe={is_small_probe}")
        with entry.cond:
            if not is_small_probe:
                entry.stream_gen += 1
                entry.cond.notify_all()
            my_gen = entry.stream_gen
        entry.prioritize_from(req_piece, force_reset=(not is_small_probe))

        pos = start
        remaining = content_len
        chunk_size = 512 * 1024
        bytes_sent = 0

        try:
            while remaining > 0:
                if entry.closed:
                    log(f"stream tid={tid}: entry closed, sent {bytes_sent}/{content_len} bytes")
                    break
                if not is_small_probe and entry.stream_gen != my_gen:
                    log(f"stream tid={tid}: stream superseded (gen {my_gen} -> {entry.stream_gen}), sent {bytes_sent}/{content_len} bytes")
                    break

                cur_piece = (entry.file_offset + pos) // entry.piece_len
                entry.prioritize_from(cur_piece, force_reset=False)

                wait_start = time.monotonic()
                max_wait = 45.0
                reprio_interval = 0.5
                last_reprio = wait_start
                with entry.cond:
                    while not entry.handle.have_piece(cur_piece):
                        if entry.closed:
                            log(f"stream tid={tid}: entry closed while waiting piece {cur_piece}")
                            return
                        if not is_small_probe and entry.stream_gen != my_gen:
                            log(f"stream tid={tid}: stream superseded while waiting piece {cur_piece}")
                            return
                        now = time.monotonic()
                        if now - wait_start > max_wait:
                            st = entry.handle.status()
                            log(f"stream tid={tid}: timeout waiting for piece {cur_piece} after {max_wait}s (peers={st.num_peers} down={st.download_rate/1024:.1f}KB/s)")
                            return
                        if now - last_reprio > reprio_interval:
                            entry.prioritize_from(cur_piece, force_reset=False)
                            last_reprio = now
                        entry.cond.wait(timeout=0.1)

                # Piece just became available: transition laser-focus -> sliding window immediately
                entry.prioritize_from(cur_piece, force_reset=False)

                piece_data = entry.read_piece_bytes(cur_piece)
                offset_in_piece = (entry.file_offset + pos) - (cur_piece * entry.piece_len)
                if not piece_data or offset_in_piece < 0 or offset_in_piece >= len(piece_data):
                    log(f"stream tid={tid}: read_piece failed for piece {cur_piece} (offset={offset_in_piece}, len={len(piece_data) if piece_data else 0})")
                    break
                take = min(remaining, chunk_size, len(piece_data) - offset_in_piece)
                self.wfile.write(piece_data[offset_in_piece : offset_in_piece + take])
                pos += take
                remaining -= take
                bytes_sent += take
        except (BrokenPipeError, ConnectionResetError, OSError) as e:
            log(f"stream tid={tid}: connection error after {bytes_sent}/{content_len} bytes: {type(e).__name__}")
        except Exception as e:
            log(f"stream tid={tid}: unexpected error after {bytes_sent}/{content_len} bytes: {e}")
        finally:
            if bytes_sent == content_len:
                log(f"stream tid={tid}: completed {bytes_sent} bytes")


def main():
    global ENGINE
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18090)
    ap.add_argument("--state-dir", required=True)
    ap.add_argument("--cache-dir", required=True)
    args = ap.parse_args()

    ENGINE = LT3Engine(args.state_dir, args.cache_dir)
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), LT3Handler)
    srv.daemon_threads = True

    def handle_sig(signum, frame):
        log(f"received signal {signum}, shutting down...")
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    log(f"LT3 daemon listening on http://127.0.0.1:{args.port} (libtorrent {lt.__version__})")
    try:
        srv.serve_forever()
    finally:
        ENGINE.shutdown()
        log("LT3 daemon stopped cleanly")


if __name__ == "__main__":
    main()
