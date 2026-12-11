#!/usr/bin/env python3
"""Media download API and post-download organizer for LXC 102.

The service is intentionally dependency-free (Python standard library only).
It listens on 0.0.0.0:8099, accepts download requests from Lampa, adds the
torrent to qBittorrent with the right category, and then moves finished files
into the Jellyfin library using Jellyfin-friendly names.

Download requests require a short-lived token issued by /auth after the user
enters the download PIN from /opt/media/secrets/secrets.json.
"""
import base64
import bz2
import concurrent.futures
import email.utils
import gzip
import hashlib
import hmac
import html
import json
import logging
import lzma
import math
import os
import re
import secrets
import shutil
import socket
import sqlite3
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import xml.sax.saxutils
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

def _absolute_path(value, fallback):
    """Resolve a configured path against the install root.

    Older installers wrote relative values such as
    ``MOVIES_DIR=./content/movies`` into /etc/default/media-api.  The API
    process happens to start in the install root, so reading those files
    works, but child processes (ffmpeg, ffprobe) run inside their own cache
    directory.  A relative source path then points at nothing and every HLS
    session fails with an empty playlist.  Make every media path absolute
    once, at startup, so no caller can reintroduce that bug.
    """
    path = Path(value) if value else Path(fallback)
    if not path.is_absolute():
        path = BASE / path
    return path.resolve()


BASE = Path(os.environ.get("MEDIA_ROOT", "/opt/media")).resolve()
SECRETS = BASE / "secrets" / "secrets.json"
DB_PATH = BASE / "api" / "jobs.db"
INCOMING = _absolute_path(os.environ.get("INCOMING_DIR"), BASE / "content" / ".incoming")
MOVIES = _absolute_path(os.environ.get("MOVIES_DIR"), BASE / "content" / "movies")
SERIES = _absolute_path(os.environ.get("SERIES_DIR"), BASE / "content" / "series")
MUSIC = _absolute_path(os.environ.get("MUSIC_DIR"), BASE / "content" / "music")
QBT_BASE = os.environ.get("QBT_BASE", "http://127.0.0.1:8080").rstrip("/")
TORRSERVER_BASE = os.environ.get("TORRSERVER_BASE", "http://127.0.0.1:8090").rstrip("/")
LISTEN_HOST = "0.0.0.0"
LISTEN_PORT = int(os.environ.get("MEDIA_API_PORT", "8099"))
TOKEN_TTL = 12 * 3600
PIN_SESSION_DEFAULT = TOKEN_TTL
MAX_BODY = 512 * 1024

# Jackett torznab aggregation.  TorrServer queries its TorznabUrls one after
# another, so pointing it at 10+ indexers costs the sum of every response.
# This service fans the query out to all enabled Jackett indexers in parallel
# and returns whatever answered before the deadline, which keeps a one-click
# search inside Lampa's parse timeout even when one tracker is slow.
JACKETT_BASE = os.environ.get("JACKETT_BASE", "http://127.0.0.1:9117")


def _detect_lan_ip():
    """Best-effort LAN address that the TorrServer container can reach.

    TorrServer runs in its own container, so ``127.0.0.1`` is useless there.
    A UDP ``connect`` only selects the outbound interface and sends no
    packets; it works even when the box has no internet access as long as a
    default route exists.
    """
    for target in ("8.8.8.8", "1.1.1.1"):
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sock.connect((target, 80))
                address = sock.getsockname()[0]
            finally:
                sock.close()
            if address and not address.startswith("127."):
                return address
        except OSError:
            continue
    try:
        address = socket.gethostbyname(socket.gethostname())
        if address and not address.startswith("127."):
            return address
    except OSError:
        pass
    return "127.0.0.1"


# Jackett builds .torrent download links from the Host header it was queried
# with, so every item came back as http://127.0.0.1:9117/dl/... which the
# TorrServer container cannot reach.  Rewrite them to an address both the
# containers and the LAN can use.  Never leave the placeholder in a link:
# TorrServer follows it and fails with "no such host", which Lampa reports as
# "Не удалось получить HASH".
JACKETT_PUBLIC = (os.environ.get("JACKETT_PUBLIC") or "").strip()
if not JACKETT_PUBLIC or "YOUR_LAN_IP" in JACKETT_PUBLIC:
    JACKETT_PUBLIC = "http://%s:9117" % _detect_lan_ip()
JACKETT_PUBLIC = JACKETT_PUBLIC.rstrip("/")
JACKETT_DIR = BASE / "jackett" / "config" / "Jackett"
JACKETT_INDEXERS = JACKETT_DIR / "Indexers"
JACKETT_CONFIG = JACKETT_DIR / "ServerConfig.json"
TORZNAB_TIMEOUT = float(os.environ.get("TORZNAB_TIMEOUT", "9"))
TORZNAB_CACHE_TTL = float(os.environ.get("TORZNAB_CACHE_TTL", "60"))
TORZNAB_ITEM_RE = re.compile(r"<item\b.*?</item>", re.S | re.I)
_torznab_cache = {}
_torznab_lock = threading.Lock()

# Indexer selection and ordering come from the installer or the environment.
# The project does not hardcode tracker names or domains: Jackett's Indexers
# directory is the source of truth for what is configured.
def _env_list(name):
    return [
        part.strip()
        for part in (os.environ.get(name) or "").split(",")
        if part.strip()
    ]


INDEXER_ALLOWLIST = set(_env_list("INDEXER_ALLOWLIST"))
INDEXER_PRIORITY = _env_list("INDEXER_PRIORITY")
TORZNAB_WORKERS = int(os.environ.get("TORZNAB_WORKERS", "6"))
TORZNAB_EARLY_INDEXERS = int(os.environ.get("TORZNAB_EARLY_INDEXERS", "3"))
# Once enough indexers have answered, keep collecting for a short grace
# period.  Without it a fast set of indexers cancels slower ones (often the
# largest Russian catalogue), so their releases silently vanish from the
# results even though they answered well within the deadline.
TORZNAB_EARLY_GRACE = float(os.environ.get("TORZNAB_EARLY_GRACE", "0.9"))

# Optional per-indexer timeouts, e.g. INDEXER_TIMEOUTS=id1=4,id2=6.
INDEXER_TIMEOUTS = {}
for _item in _env_list("INDEXER_TIMEOUTS"):
    if "=" in _item:
        _key, _value = _item.split("=", 1)
        try:
            INDEXER_TIMEOUTS[_key.strip()] = float(_value)
        except ValueError:
            pass


def _indexer_timeout(name):
    return INDEXER_TIMEOUTS.get(name, TORZNAB_TIMEOUT)

# Per-indexer result cache and circuit breaker.  Lampa issues several query
# variants (Russian title, original title, title+year, ...).  Without a cache
# every variant re-hits every indexer; with it the second and third searches
# are instant and slow indexers are not hammered.  Indexers that keep failing
# are skipped for a while instead of costing a worker on every request.
INDEXER_CACHE_TTL = float(os.environ.get("INDEXER_CACHE_TTL", "180"))
INDEXER_FAIL_COOLDOWN = float(os.environ.get("INDEXER_FAIL_COOLDOWN", "300"))
INDEXER_FAIL_THRESHOLD = int(os.environ.get("INDEXER_FAIL_THRESHOLD", "2"))
_indexer_cache = {}
_indexer_failures = {}
_indexer_lock = threading.Lock()

# Optional public meta-search.  It is disabled unless META_SEARCH_BASE is set;
# the installer asks the user for the URL instead of hardcoding one.
META_SEARCH_BASE = (os.environ.get("META_SEARCH_BASE") or "").rstrip("/")
META_SEARCH_NAME = os.environ.get("META_SEARCH_NAME", "Meta")
META_SEARCH_TIMEOUT = float(os.environ.get("META_SEARCH_TIMEOUT", "5"))
META_SEARCH_CACHE_TTL = float(os.environ.get("META_SEARCH_CACHE_TTL", "300"))
META_SEARCH_ROW_RE = re.compile(r'<tr class="text-nowrap border-start".*?</tr>', re.S | re.I)
_meta_cache = {}
_meta_lock = threading.Lock()

VIDEO_EXT = {".mkv", ".mp4", ".avi", ".m4v", ".mov", ".ts", ".m2ts", ".wmv", ".webm", ".mpg", ".mpeg", ".flv"}
SUB_EXT = {".srt", ".ass", ".ssa", ".vtt", ".sub"}
SAMPLE_RE = re.compile(
    r"(?i)(^|[._ -])(sample|trailer|teaser|featurette|interview|bonus|extras?|"
    r"deleted|behind|making|обзор|реклама|трейлер)([._ -]|$)"
)


def is_sample(name):
    """Sample/trailer detection must ignore the directories in a path.

    qBittorrent file names look like "Show/Season 01/sample.mkv", where the
    slash before "sample" hides the boundary from SAMPLE_RE.
    """
    return bool(SAMPLE_RE.search(os.path.basename(str(name or ""))))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("media-api")

_db_lock = threading.Lock()
_auth_lock = threading.Lock()
_pin_failures = {}
_organize_lock = threading.Lock()

PIN_LOCKOUT_DEFAULT = 5 * 3600


# --------------------------------------------------------------------------
# settings / database
# --------------------------------------------------------------------------

def load_settings():
    with open(SECRETS, "r", encoding="utf-8") as fh:
        return json.load(fh)


def _setting_int(settings, name, default, minimum=0):
    try:
        value = int(settings.get(name, default))
    except (TypeError, ValueError):
        value = default
    return max(minimum, value)


def pin_session_ttl(settings):
    """Lifetime of a PIN session token, in seconds.

    ``pin_session_seconds`` is written by the installer and may be set to
    minutes, hours or days there.  A missing or non-positive value keeps the
    historical 12-hour default.
    """
    ttl = _setting_int(settings, "pin_session_seconds", PIN_SESSION_DEFAULT)
    return ttl if ttl > 0 else PIN_SESSION_DEFAULT


def db():
    conn = sqlite3.connect(str(DB_PATH), timeout=30)
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    with _db_lock, db() as conn:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS jobs (
                hash TEXT PRIMARY KEY,
                title TEXT,
                year TEXT,
                media_type TEXT,
                season INTEGER,
                episode INTEGER,
                tmdb_id TEXT,
                imdb_id TEXT,
                category TEXT,
                savepath TEXT,
                qbt_name TEXT,
                status TEXT,
                dest TEXT,
                scope TEXT,
                target_file TEXT,
                created_at REAL,
                updated_at REAL
            );
            CREATE TABLE IF NOT EXISTS tokens (
                token TEXT PRIMARY KEY,
                expires REAL NOT NULL
            );
            """
        )
        # Databases created before whole-series downloads have no scope /
        # target_file columns.  SQLite cannot add two columns in one ALTER,
        # so migrate each one separately and keep the operation idempotent.
        columns = {row["name"] for row in conn.execute("PRAGMA table_info(jobs)")}
        if "scope" not in columns:
            conn.execute("ALTER TABLE jobs ADD COLUMN scope TEXT")
        if "target_file" not in columns:
            conn.execute("ALTER TABLE jobs ADD COLUMN target_file TEXT")


def issue_token():
    token = secrets.token_urlsafe(32)
    try:
        ttl = pin_session_ttl(load_settings())
    except Exception:
        ttl = TOKEN_TTL
    expires = time.time() + ttl
    with _db_lock, db() as conn:
        conn.execute("DELETE FROM tokens WHERE expires < ?", (time.time(),))
        conn.execute("INSERT INTO tokens(token, expires) VALUES(?, ?)", (token, expires))
    return token, expires


def token_valid(token):
    if not token:
        return False
    with _db_lock, db() as conn:
        row = conn.execute("SELECT expires FROM tokens WHERE token = ?", (token,)).fetchone()
    return bool(row and row["expires"] > time.time())


# --------------------------------------------------------------------------
# qBittorrent client
# --------------------------------------------------------------------------

class QbtError(RuntimeError):
    pass


class Qbt:
    def __init__(self):
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(__import__("http.cookiejar").cookiejar.CookieJar())
        )
        self.logged = False
        self.lock = threading.Lock()

    def _url(self, path):
        return QBT_BASE + path

    def _raw(self, path, data=None, headers=None, method=None):
        req = urllib.request.Request(
            self._url(path),
            data=data,
            headers=headers or {},
            method=method,
        )
        return self.opener.open(req, timeout=30).read()

    def login(self):
        body = urllib.parse.urlencode(
            {
                "username": load_settings().get("qbittorrent_user", "admin"),
                "password": load_settings().get("qbittorrent_password", ""),
            }
        ).encode()
        try:
            result = self._raw(
                "/api/v2/auth/login",
                body,
                {
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Referer": QBT_BASE,
                },
            )
        except urllib.error.HTTPError as exc:
            raise QbtError("qBittorrent login failed: HTTP %s" % exc.code) from exc
        if b"Fails." in result or (result.strip() and b"Ok." not in result):
            raise QbtError("qBittorrent login failed: bad credentials")
        self.logged = True

    def call(self, path, data=None, headers=None, method=None):
        with self.lock:
            for attempt in range(2):
                if not self.logged:
                    self.login()
                try:
                    return self._raw(path, data=data, headers=headers, method=method)
                except urllib.error.HTTPError as exc:
                    if exc.code == 403 and attempt == 0:
                        self.logged = False
                        continue
                    raise QbtError("qBittorrent API HTTP %s for %s" % (exc.code, path)) from exc
            raise QbtError("qBittorrent API unavailable")

    def info(self, tag=None):
        path = "/api/v2/torrents/info"
        if tag:
            path += "?" + urllib.parse.urlencode({"tag": tag})
        return json.loads(self.call(path).decode("utf-8"))

    def find(self, torrent_hash):
        for item in self.info():
            if item.get("hash", "").lower() == torrent_hash.lower():
                return item
        return None

    def files(self, torrent_hash):
        path = "/api/v2/torrents/files?" + urllib.parse.urlencode({"hash": torrent_hash})
        return json.loads(self.call(path).decode("utf-8"))

    def set_file_priorities(self, torrent_hash, file_ids, priority):
        """Set qBittorrent file priorities.

        priority 0 means "do not download", 1 is normal, 6 high and 7 maximum.
        qBittorrent expects the ids separated by a pipe.
        """
        ids = sorted({int(value) for value in (file_ids or [])})
        if not ids:
            return
        for start in range(0, len(ids), 500):
            chunk = ids[start:start + 500]
            body = urllib.parse.urlencode(
                {
                    "hash": torrent_hash,
                    "id": "|".join(str(value) for value in chunk),
                    "priority": str(int(priority)),
                }
            ).encode()
            self.call(
                "/api/v2/torrents/filePrio",
                body,
                {"Content-Type": "application/x-www-form-urlencoded", "Referer": QBT_BASE},
            )

    def delete(self, torrent_hash, delete_files=True):
        body = urllib.parse.urlencode(
            {"hashes": torrent_hash, "deleteFiles": "true" if delete_files else "false"}
        ).encode()
        self.call(
            "/api/v2/torrents/delete",
            body,
            {"Content-Type": "application/x-www-form-urlencoded", "Referer": QBT_BASE},
        )

    def add(self, source, savepath, category, tags):
        source = (source or "").strip()
        if not source:
            raise QbtError("empty torrent source")

        torrent_hash = extract_hash(source)

        # Re-downloading the same release must not fail: qBittorrent answers
        # 409/\"Fails.\" for a duplicate.  If the torrent is already there
        # (still downloading or kept for recovery) reuse it and let the job
        # reset in handle_download() reprocess it.
        existing = self.find(torrent_hash) if torrent_hash else None
        if existing:
            self.force_start(torrent_hash)
            return torrent_hash, existing.get("name", "")

        fields = {
            "savepath": savepath,
            "category": category,
            "tags": tags,
            "paused": "false",
            "root_folder": "true",
            "autoTMM": "false",
        }
        files = {}

        if source.lower().startswith("magnet:"):
            fields["urls"] = source
        else:
            url = source
            if url.startswith("/"):
                url = TORRSERVER_BASE + url
            # Jackett/TorrServer links produced inside the Docker network use
            # container hostnames.  This API runs on the LXC host, so rewrite
            # them to the published local ports before fetching.
            url = re.sub(r"^http://jackett:9117", JACKETT_BASE, url, flags=re.I)
            url = re.sub(r"^http://torrserver:8090", TORRSERVER_BASE, url, flags=re.I)
            torrent_bytes = fetch(url)
            torrent_hash = info_hash(torrent_bytes)
            files["torrents"] = ("download.torrent", torrent_bytes, "application/x-bittorrent")
            fields["urls"] = ""

        body, content_type = multipart(fields, files)
        try:
            result = self.call(
                "/api/v2/torrents/add",
                body,
                {"Content-Type": content_type, "Referer": QBT_BASE},
            ).decode("utf-8", "replace")
        except QbtError as exc:
            # A race can add the same hash between find() and add(); treat
            # that duplicate answer as success instead of a 500.
            existing = self.find(torrent_hash) if torrent_hash else None
            if existing and "HTTP 409" in str(exc):
                self.force_start(torrent_hash)
                return torrent_hash, existing.get("name", "")
            raise
        if "Fails." in result:
            existing = self.find(torrent_hash) if torrent_hash else None
            if existing:
                self.force_start(torrent_hash)
                return torrent_hash, existing.get("name", "")
            raise QbtError("qBittorrent rejected the torrent")

        for _ in range(24):
            found = self.find(torrent_hash)
            if found:
                self.force_start(torrent_hash)
                return torrent_hash, found.get("name", "")
            time.sleep(0.5)
        return torrent_hash, ""

    def force_start(self, torrent_hash):
        """Bypass the qBittorrent queue so a Lampa download starts at once."""
        if not torrent_hash:
            return
        body = urllib.parse.urlencode({"hashes": torrent_hash, "value": "true"}).encode()
        try:
            self.call(
                "/api/v2/torrents/setForceStart",
                body,
                {"Content-Type": "application/x-www-form-urlencoded", "Referer": QBT_BASE},
            )
        except Exception as exc:
            log.warning("could not force-start %s: %s", torrent_hash, exc)

    def set_paused(self, torrent_hash, paused):
        """Pause/resume one torrent.

        qBittorrent 5 renamed pause/resume to stop/start; the old endpoints
        still exist in many builds, so try the new names first and fall back.
        """
        if not torrent_hash:
            return
        body = urllib.parse.urlencode({"hashes": torrent_hash}).encode()
        headers = {
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": QBT_BASE,
        }
        paths = (
            ("/api/v2/torrents/stop", "/api/v2/torrents/pause")
            if paused
            else ("/api/v2/torrents/start", "/api/v2/torrents/resume")
        )
        last_error = None
        for path in paths:
            try:
                self.call(path, body, headers)
                return
            except Exception as exc:
                last_error = exc
        raise QbtError("cannot %s torrent: %s" % ("pause" if paused else "resume", last_error))


def multipart(fields, files):
    boundary = "----media" + uuid.uuid4().hex
    chunks = []
    for key, value in fields.items():
        chunks.append(("--" + boundary + "\r\n").encode())
        chunks.append(('Content-Disposition: form-data; name="%s"\r\n\r\n' % key).encode())
        chunks.append(str(value).encode("utf-8"))
        chunks.append(b"\r\n")
    for key, (filename, payload, ctype) in files.items():
        chunks.append(("--" + boundary + "\r\n").encode())
        chunks.append(
            ('Content-Disposition: form-data; name="%s"; filename="%s"\r\n' % (key, filename)).encode()
        )
        chunks.append(("Content-Type: %s\r\n\r\n" % ctype).encode())
        chunks.append(payload)
        chunks.append(b"\r\n")
    chunks.append(("--" + boundary + "--\r\n").encode())
    return b"".join(chunks), "multipart/form-data; boundary=" + boundary


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "media-api/1.0"})
    with urllib.request.urlopen(req, timeout=30) as response:
        data = response.read(8 * 1024 * 1024)
    if not data or data.lstrip()[:1] not in (b"d",):
        raise QbtError("link is not a .torrent file")
    return data


def extract_hash(source):
    match = re.search(r"(?i)btih:([a-z0-9]+)", source or "")
    if not match:
        return ""
    raw = match.group(1)
    if len(raw) == 40:
        return raw.lower()
    if len(raw) == 32:
        try:
            return base64.b32decode(raw.upper()).hex()
        except Exception:
            return ""
    return ""


def info_hash(data):
    def skip(value, pos):
        if pos >= len(value):
            raise ValueError("bad torrent")
        char = value[pos:pos + 1]
        if char == b"i":
            end = value.index(b"e", pos)
            return int(value[pos + 1:end]), end + 1
        if char == b"l":
            pos += 1
            while value[pos:pos + 1] != b"e":
                _, pos = skip(value, pos)
            return None, pos + 1
        if char == b"d":
            pos += 1
            while value[pos:pos + 1] != b"e":
                _, pos = skip(value, pos)
                _, pos = skip(value, pos)
            return None, pos + 1
        colon = value.index(b":", pos)
        length = int(value[pos:colon])
        start = colon + 1
        return value[start:start + length], start + length

    pos = 0
    if data[:1] != b"d":
        raise ValueError("not a dictionary")
    pos = 1
    while data[pos:pos + 1] != b"e":
        key, pos = skip(data, pos)
        if key == b"info":
            start = pos
            _, end = skip(data, pos)
            return hashlib.sha1(data[start:end]).hexdigest()
        _, pos = skip(data, pos)
    raise ValueError("no info dictionary")


# --------------------------------------------------------------------------
# media detection / naming
# --------------------------------------------------------------------------

SERIES_TITLE_RE = re.compile(
    r"(?i)("
    r"\bS\d{1,2}[\s._-]*E\d{1,3}\b|"
    r"\b\d{1,2}[xх]\d{1,3}\b|"
    r"\b(?:season|сезон)\s*\d{1,2}\b|"
    r"\b\d{1,2}\s*(?:season|сезон)\b|"
    r"\[\s*S\d{1,2}(?:[\s._-]*E\d{1,3})?\s*\]|"
    r"\bE(?:P|pisode)?[\s._-]*\d{1,3}\b|"
    r"\b(?:серия|эпизод|выпуск)\s*\d{1,3}\b|"
    r"\b\d{1,3}\s*(?:серия|серии|эпизод|выпуск)\b|"
    r"\b\d{1,3}\s*(?:of|из)\s*\d{1,3}\b"
    r")"
)
QUALITY_RE = re.compile(
    r"(?i)\b(?:UHD|BDRemux|BDRip|Blu[\s._-]?Ray|WEB[\s._-]?DL|WEB[\s._-]?Rip|"
    r"HDRip|DVDRip|HDTV|2160p|1080p|1080i|720p|576p|480p|4K|HDR|HDR10|"
    r"DolbyVision|HEVC|AVC|x264|x265|H\.264|H\.265|10bit|8bit|"
    r"DDP?[\s._-]?\d(?:\.\d)?|AC3|EAC3|AAC|FLAC|MP3|"
    r"ЛМ|Лицензия|Дубляж|Многоголосый|Одноголосый|Озвучка|"
    r"RUS|ENG|UKR|SUB|AVO|DVO|MVO|ПМ|ПД|ПДУ)\b"
)
JUNK_RE = re.compile(
    r"(?i)\b(?:sample|trailer|teaser|featurette|interview|bonus|extras?|"
    r"deleted|behind|making|обзор|реклама|трейлер)\b"
)
YEAR_RE = re.compile(r"(?<!\d)((?:19|20)\d{2})(?!\d)")

# Ordered from the most specific to the loosest.  Each entry captures
# (season, episode); the later helpers capture a lone season or episode.
EPISODE_PATTERNS = [
    re.compile(r"(?i)(?<![a-z0-9])s(?:eason)?\s*(\d{1,2})\s*[\s._-]*(?:e|ep|episode|серия|эпизод|выпуск)\s*(\d{1,3})(?!\d)"),
    re.compile(r"(?i)(?<![a-z0-9])(\d{1,2})\s*[xх]\s*(\d{1,3})(?!\d)"),
    re.compile(r"(?i)\b(?:season|сезон)\s*(\d{1,2})\s*[\s._-]*(?:episode|ep|e|серия|эпизод|выпуск)\s*(\d{1,3})(?!\d)"),
    re.compile(r"(?i)(?<![a-z0-9])s(\d{1,2})[\s._-]*(\d{2,3})(?!\d)"),
    re.compile(r"(?i)\b(\d{1,2})\s*(?:season|сезон)\s*(\d{1,3})\s*(?:episode|серия|эпизод|выпуск)\b"),
]
SEASON_ONLY_PATTERNS = [
    re.compile(r"(?i)\b(?:season|сезон)\s*(\d{1,2})\b"),
    re.compile(r"(?i)\b(\d{1,2})\s*(?:season|сезон)\b"),
    re.compile(r"(?i)(?<![a-z0-9])s(\d{1,2})(?!\d)"),
]
EPISODE_ONLY_PATTERNS = [
    re.compile(r"(?i)(?<![a-z0-9])(?:e|ep|episode)\s*[._-]?\s*(\d{1,3})(?!\d)"),
    re.compile(r"(?i)\b(?:серия|эпизод|выпуск)\s*[._-]?\s*(\d{1,3})(?!\d)"),
    re.compile(r"(?i)\b(\d{1,3})\s*(?:серия|серии|эпизод|выпуск)\b"),
    re.compile(r"(?i)\b(\d{1,3})\s*(?:of|из)\s*\d{1,3}\b"),
    re.compile(r"\[\s*(\d{1,3})\s*\]"),
    re.compile(r"(?<!\d)-\s*(\d{1,3})\s*$"),
]

# Backwards-compatible names used elsewhere in this module.
EPISODE_RE = EPISODE_PATTERNS[0]
EPISODE_ALT_RE = EPISODE_PATTERNS[1]
EPISODE_ONLY_RE = EPISODE_ONLY_PATTERNS[0]


def parse_episode_name(name):
    """Return (season, episode) from a release or file name.

    Handles S01E02, S01.E02, 1x02, "Season 1 Episode 2", "1 сезон 2 серия",
    S0102, E02, "Серия 2", "2 of 10", "[02]" and a leading "02." number.
    """
    text = " " + re.sub(r"[_\[\](){}]+", " ", str(name or "")) + " "
    for pattern in EPISODE_PATTERNS:
        match = pattern.search(text)
        if match:
            return int(match.group(1)), int(match.group(2))

    season = None
    episode = None
    for pattern in SEASON_ONLY_PATTERNS:
        match = pattern.search(text)
        if match:
            season = int(match.group(1))
            break
    for pattern in EPISODE_ONLY_PATTERNS:
        match = pattern.search(text)
        if match:
            episode = int(match.group(1))
            break
    if episode is None:
        match = re.match(r"^\s*(\d{1,3})\s*[.\-]", text)
        if match and not re.match(r"^\s*(?:19|20)\d{2}\b", text):
            episode = int(match.group(1))
    if episode is None:
        # Anime style "Show 02. Episode title"
        match = re.search(r"(?:^|\s)(\d{1,3})\.\s+\S", text)
        if match and not re.match(r"^\s*(?:19|20)\d{2}\b", text):
            episode = int(match.group(1))
    return season, episode


def parse_episode_path(name):
    """Parse a torrent file path, not just a bare file name.

    Season packs are often laid out as "Season 1/01.mkv", "Сезон 3/07.avi" or
    "1 сезон/5 серия.mkv": the season is in the folder while the episode is the
    file name.  Split the last segment from its folder so both are recovered.
    """
    text = str(name or "").replace("\\", "/").replace("_", " ")
    parts = [part for part in text.split("/") if part.strip()]
    file_name = parts[-1] if parts else text
    folder = parts[-2] if len(parts) > 1 else ""

    season, episode = parse_episode_name(file_name)
    if season is None and folder:
        folder_season, folder_episode = parse_episode_name(folder)
        if folder_season is not None:
            season = folder_season
        if episode is None and folder_episode is not None:
            episode = folder_episode
    return season, episode


def clean_title(raw):
    text = str(raw or "")
    text = re.sub(r"(?i)\.(?:mkv|mp4|avi|m4v|mov|ts|m2ts|wmv|webm|mpg|mpeg|flv)\b", " ", text)
    text = text.replace("\\", "/")
    text = re.split(r"\s+[|/]\s+", text, maxsplit=1)[0]
    text = re.sub(r"\[[^\]]*\]", " ", text)
    text = re.sub(r"\([^)]*\)", " ", text)
    text = re.sub(r"[._]+", " ", text)
    text = re.sub(r"(?i)\bS\d{1,2}(?:[\s._-]*E\d{1,3})?\b", " ", text)
    text = re.sub(r"(?i)\bS\d{2,4}\b", " ", text)
    text = re.sub(r"(?i)\b\d{1,2}[xх]\d{1,3}\b", " ", text)
    text = re.sub(r"(?i)\b\d{1,2}\s*(?:season|сезон)\b", " ", text)
    text = re.sub(r"(?i)\b(?:season|сезон)\s*\d{1,2}\b", " ", text)
    text = re.sub(r"(?i)\b\d{1,3}\s*(?:episode|серия|эпизод|выпуск)\b", " ", text)
    text = re.sub(r"(?i)\b(?:episode|серия|эпизод|выпуск)\s*\d{1,3}\b", " ", text)
    text = re.sub(r"(?i)\bE(?:P|pisode)?[\s._-]*\d{1,3}\b", " ", text)
    text = re.sub(r"(?i)\b\d{1,3}\s*(?:of|из)\s*\d{1,3}\b", " ", text)
    text = QUALITY_RE.sub(" ", text)
    text = JUNK_RE.sub(" ", text)
    text = YEAR_RE.sub(" ", text)
    text = re.sub(r"-[A-Za-z0-9]{2,}$", " ", text)
    text = re.sub(r"\s+", " ", text)
    return text.strip(" ._-")


def safe_name(text, limit=140):
    text = re.sub(r'[\\/:*?"<>|]', " ", text or "")
    text = re.sub(r"\s+", " ", text).strip(" .")
    return text[:limit].rstrip(" .") or "Unknown"


def _as_int(value):
    if value is None or str(value) == "":
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def detect_payload(payload):
    payload = payload or {}
    card = payload.get("card") or {}
    if not isinstance(card, dict):
        card = {}

    title_raw = str(payload.get("title") or "")
    file_raw = str(payload.get("file") or "")
    season = _as_int(payload.get("season"))
    episode = _as_int(payload.get("episode"))

    # Lampa sometimes sends 0 for movies instead of null.  Zero is not a
    # valid season/episode and must not turn a movie into a series.
    if season is not None and season <= 0:
        season = None
    if episode is not None and episode <= 0:
        episode = None

    scope = str(payload.get("scope") or "").lower()
    explicit_type = str(card.get("media_type") or card.get("type") or "").lower()

    # The plugin knows what the user chose ("Скачать фильм" vs "сериал").
    # Honour that before guessing from metadata.
    if scope == "movie":
        media_type = "movie"
    elif scope in ("series", "episode", "season"):
        media_type = "series"
    elif explicit_type in ("tv", "series"):
        media_type = "series"
    elif explicit_type in ("movie", "film"):
        # An explicit movie type always wins, even when the card also carries
        # name/original_name fields (some sources fill both for movies).
        media_type = "movie"
    else:
        # A card is a series only when it has real series metadata.  A title
        # marker alone is not enough (a movie can be called "Season of the
        # Witch"), and name/original_name are also present on some movie
        # cards.  When in doubt prefer "movie": a movie misfiled as a series
        # breaks the whole folder, while a series can be reclassified later
        # from the downloads screen.
        has_series_card = bool(
            card.get("first_air_date")
            or card.get("number_of_seasons")
            or (card.get("seasons") if isinstance(card.get("seasons"), list) else None)
        )
        series_marker = bool(
            SERIES_TITLE_RE.search(title_raw) or SERIES_TITLE_RE.search(file_raw)
        )
        media_type = "series" if (
            season is not None
            or episode is not None
            or has_series_card
            or (series_marker and not card.get("release_date"))
        ) else "movie"

    # A movie never carries episode semantics.
    if media_type == "movie":
        season = None
        episode = None

    if media_type == "series":
        title = card.get("name") or card.get("title") or ""
    else:
        title = card.get("title") or card.get("name") or ""
    if not title:
        title = clean_title(title_raw)
    if not title and file_raw:
        title = clean_title(str(file_raw).replace("\\", "/").split("/")[-1])
    if not title:
        title = "Unknown"

    year = ""
    for key in ("release_date", "first_air_date", "air_date"):
        value = str(card.get(key) or "")
        match = YEAR_RE.search(value)
        if match:
            year = match.group(1)
            break
    if not year:
        match = YEAR_RE.search(title_raw) or YEAR_RE.search(file_raw)
        if match:
            year = match.group(1)

    tmdb_id = ""
    imdb_id = str(card.get("imdb_id") or "").strip()
    source = str(card.get("source") or "").lower()
    card_id = str(card.get("id") or "")
    if source == "tmdb" and card_id.isdigit():
        tmdb_id = card_id

    # Fill missing season/episode from the file name first (it is the most
    # precise), then from the torrent title.
    if season is None or episode is None:
        parsed_season, parsed_episode = parse_episode_path(file_raw)
        if season is None:
            season = parsed_season
        if episode is None:
            episode = parsed_episode
    if season is None or episode is None:
        parsed_season, parsed_episode = parse_episode_name(title_raw)
        if season is None:
            season = parsed_season
        if episode is None:
            episode = parsed_episode

    return {
        "media_type": media_type,
        "title": safe_name(title, 160),
        "year": year,
        "season": season,
        "episode": episode,
        "tmdb_id": tmdb_id,
        "imdb_id": imdb_id,
        "source_title": title_raw[:500],
    }


# --------------------------------------------------------------------------
# download scope / file selection
# --------------------------------------------------------------------------

def _file_priority(item):
    value = item.get("priority")
    if value is None:
        return 1
    try:
        return int(value)
    except (TypeError, ValueError):
        return 1


def _normalized_file(value):
    text = urllib.parse.unquote(str(value or "")).replace("\\", "/")
    text = re.sub(r"/+", "/", text).strip().strip("/")
    text = re.sub(r"^\./", "", text)
    text = text.replace("_", " ")
    text = re.sub(r"\s+", " ", text)
    return text.casefold()


def _loose_file(value):
    return re.sub(r"[^0-9a-zа-яё]+", "", _normalized_file(value))


def _basename_file(value):
    return _normalized_file(value).rsplit("/", 1)[-1]


def match_episode_video_indices(files, target_file="", season=None, episode=None):
    """Return indexes of video files that belong to the requested episode.

    The player sends its exact file path; when qBittorrent stores a slightly
    different path we still match by basename, and finally by SxxExx parsed
    from the file name.  This keeps "current episode" downloads from pulling
    an entire season pack.
    """
    season = _as_int(season)
    episode = _as_int(episode)
    videos = []
    for index, item in enumerate(files):
        name = item.get("name") or ""
        if os.path.splitext(name)[1].lower() not in VIDEO_EXT:
            continue
        if is_sample(name):
            continue
        videos.append((index, name))

    target = _normalized_file(target_file)
    if target:
        target_base = _basename_file(target)
        target_loose = _loose_file(target)
        target_base_loose = _loose_file(target_base)
        exact = []
        for index, name in videos:
            name_norm = _normalized_file(name)
            name_base = _basename_file(name)
            name_loose = _loose_file(name)
            name_base_loose = _loose_file(name_base)
            if (
                name_norm == target
                or name_base == target_base
                or name_loose == target_loose
                or name_base_loose == target_base_loose
            ):
                exact.append(index)
        if exact:
            return exact

    parsed = [(index, name) + parse_episode_path(name) for index, name in videos]
    if season is not None and episode is not None:
        matched = [index for index, _name, s, e in parsed if s == season and e == episode]
        if matched:
            return matched
    if episode is not None:
        matched = [index for index, _name, _s, e in parsed if e == episode]
        if len(matched) == 1:
            return matched
    if season is not None:
        matched = [index for index, _name, s, _e in parsed if s == season]
        if matched:
            return matched
    return []


def _release_stem_key(name):
    text = os.path.splitext(os.path.basename(name))[0].casefold()
    text = text.replace("_", " ").replace(".", " ").replace("-", " ")
    text = re.sub(
        r"\b(?:2160p|1080p|1080i|720p|576p|480p|4k|uhd|webdl|webrip|web|"
        r"bluray|bdrip|hdtv|dvdrip|x264|x265|h264|h265|hevc|avc|aac|ac3|"
        r"eac3|dts|truehd|atmos|10bit|8bit|hdr|dv|rus|russian|eng|english|"
        r"ukr|ukrainian|sub|subs|mvo|dvo|avo)\b",
        " ", text,
    )
    return re.sub(r"\s+", " ", text).strip(" ._-")


def same_episode_name(video_name, subtitle_name):
    """Whether a subtitle belongs to a video file.

    Trackers commonly name the video "Show.S01E02.1080p.mkv" and the
    subtitle "Show.S01E02.rus.srt", so a simple stem comparison is not
    enough.  Episode numbers are the reliable signal.
    """
    video_stem = os.path.splitext(os.path.basename(video_name))[0].casefold()
    subtitle_stem = os.path.splitext(os.path.basename(subtitle_name))[0].casefold()
    if subtitle_stem == video_stem or subtitle_stem.startswith(video_stem + "."):
        return True

    video_season, video_episode = parse_episode_path(video_name)
    subtitle_season, subtitle_episode = parse_episode_path(subtitle_name)
    if video_episode is not None and video_episode == subtitle_episode:
        if video_season is None or subtitle_season is None or video_season == subtitle_season:
            return True
    if video_episode is None and subtitle_episode is None:
        return _release_stem_key(video_name) == _release_stem_key(subtitle_name)
    return False


def match_episode_keep_indices(files, target_file="", season=None, episode=None):
    """Video files for an episode plus subtitles that belong to them."""
    video_indices = match_episode_video_indices(files, target_file, season, episode)
    if not video_indices:
        return []

    keep = set(video_indices)
    videos = [files[index].get("name") or "" for index in video_indices]
    for index, item in enumerate(files):
        name = item.get("name") or ""
        if os.path.splitext(name)[1].lower() not in SUB_EXT:
            continue
        if any(same_episode_name(video, name) for video in videos):
            keep.add(index)
    return sorted(keep)


def _wait_for_torrent_files(qbt, torrent_hash, timeout=180):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            files = qbt.files(torrent_hash)
        except Exception as exc:
            log.warning("cannot read files for %s: %s", torrent_hash, exc)
            files = []
        if files:
            return files
        time.sleep(2)
    return []


def prioritize_all_files(torrent_hash):
    """Restore every file to normal priority.

    A pack that was previously added for a single episode has priority 0 on
    all other files.  Asking for the whole series later must undo that before
    the organizer can consider the torrent finished.
    """
    try:
        qbt = Qbt()
        files = _wait_for_torrent_files(qbt, torrent_hash)
        if not files:
            log.warning("no file list for %s; cannot restore priorities", torrent_hash)
            return False
        qbt.set_file_priorities(torrent_hash, range(len(files)), 1)
        log.info("restored all file priorities for %s", torrent_hash)
        return True
    except Exception:
        log.exception("failed to restore file priorities for %s", torrent_hash)
        return False


def prioritize_episode_files(torrent_hash, target_file, season, episode):
    """Download only the requested episode from a season/full-series pack."""
    try:
        qbt = Qbt()
        files = _wait_for_torrent_files(qbt, torrent_hash)
        if not files:
            log.warning("no file list for %s; cannot select episode", torrent_hash)
            return False
        keep = match_episode_keep_indices(files, target_file, season, episode)
        if not keep:
            log.warning(
                "could not identify episode %s%s in %s; leaving whole torrent",
                "S%02d" % season if season is not None else "",
                "E%02d" % episode if episode is not None else "",
                torrent_hash,
            )
            return False
        skip = [index for index in range(len(files)) if index not in keep]
        if skip:
            qbt.set_file_priorities(torrent_hash, skip, 0)
        qbt.set_file_priorities(torrent_hash, keep, 1)
        log.info(
            "episode scope for %s: keeping %d of %d files",
            torrent_hash, len(keep), len(files),
        )
        return True
    except Exception:
        log.exception("failed to select episode files for %s", torrent_hash)
        return False


# --------------------------------------------------------------------------
# organizer
# --------------------------------------------------------------------------

def host_path(container_path):
    text = str(container_path or "")
    if text.startswith("/downloads"):
        return str(INCOMING / text[len("/downloads"):].lstrip("/"))
    return text


def torrent_file_path(torrent, name):
    """Map a qBittorrent file name (relative to the torrent root) to the host.

    Files are stored at <save_path>/<name>; save_path is a path inside the
    qBittorrent container such as /downloads/movies, which host_path() maps
    back under .incoming.
    """
    save_path = str(torrent.get("save_path") or "").rstrip("/")
    if save_path:
        return Path(host_path(save_path + "/" + name))
    return Path(INCOMING / name)


def parse_episode(name, fallback_season=None, fallback_episode=None):
    season, episode = parse_episode_path(name)
    if season is None:
        season = fallback_season
    if episode is None:
        episode = fallback_episode
    return season, episode


def unique_path(path):
    path = Path(path)
    if not path.exists():
        return path
    for index in range(2, 1000):
        candidate = path.with_name(path.stem + " (%d)" % index + path.suffix)
        if not candidate.exists():
            return candidate
    raise RuntimeError("cannot find a free filename for %s" % path)


def ensure_dir(path):
    path = Path(path)
    path.mkdir(parents=True, exist_ok=True)
    try:
        os.chown(path, 1000, 1000)
    except OSError:
        pass
    os.chmod(path, 0o755)
    return path


def move_file(src, dst):
    src = Path(src)
    dst = Path(dst)

    # Re-downloading a release must not leave "S01E01 (2).mkv" duplicates.
    # A destination file with the same size is the same release, so keep it
    # and drop the incoming copy instead of creating another file.
    try:
        if src.resolve() == dst.resolve():
            return dst
    except OSError:
        pass
    try:
        if dst.is_file() and dst.stat().st_size == src.stat().st_size:
            try:
                src.unlink()
            except OSError:
                pass
            return dst
    except OSError:
        pass

    dst = unique_path(dst)
    ensure_dir(dst.parent)
    if src.stat().st_dev == dst.parent.stat().st_dev:
        os.replace(src, dst)
    else:
        shutil.move(str(src), str(dst))
    try:
        os.chown(dst, 1000, 1000)
    except OSError:
        pass
    os.chmod(dst, 0o644)
    return dst


def folder_name(job):
    title = safe_name(job.get("title") or "Unknown")
    year = str(job.get("year") or "").strip()
    name = title + (" (%s)" % year if year else "")
    if job.get("tmdb_id"):
        name += " [tmdbid-%s]" % job["tmdb_id"]
    elif job.get("imdb_id"):
        name += " [imdbid-%s]" % job["imdb_id"]
    return safe_name(name, 180)


def subtitle_language(name):
    lowered = name.lower()
    for token, lang in (("rus", "ru"), ("russian", "ru"), ("ru", "ru"),
                        ("ukr", "uk"), ("ukrainian", "uk"), ("uk", "uk"),
                        ("eng", "en"), ("english", "en"), ("en", "en")):
        if re.search(r"(?i)(^|[._ -])" + re.escape(token) + r"([._ -]|$)", lowered):
            return lang
    return ""


def organize_torrent(qbt, torrent):
    torrent_hash = torrent.get("hash", "")
    job = get_job(torrent_hash)
    if job and job["status"] == "done":
        return False
    if float(torrent.get("progress") or 0) < 0.999:
        return False
    if torrent.get("state") in ("checkingUP", "checkingDL", "checkingResumeData", "moving", "allocating"):
        return False

    files = qbt.files(torrent_hash)
    scope = str((job or {}).get("scope") or "").lower()

    if scope in ("movie", "series"):
        # A torrent reused from an earlier episode download still has
        # priority 0 on the other files while the background thread restores
        # them.  Organizing now would move one episode and delete the pack.
        waiting = [
            item for item in files
            if os.path.splitext(item.get("name") or "")[1].lower() in VIDEO_EXT
            and not is_sample(item.get("name") or "")
            and _file_priority(item) == 0
        ]
        if waiting:
            log.info("waiting for file priorities on %s", torrent_hash)
            return False

    allowed = None
    if scope in ("episode", "season") and job:
        allowed = set(match_episode_video_indices(
            files,
            job.get("target_file") or "",
            job.get("season"),
            job.get("episode"),
        ))
        if not allowed:
            # If the path did not match, the qBittorrent priorities are the
            # next best signal: they were set by prioritize_episode_files().
            allowed = {
                index for index, item in enumerate(files)
                if os.path.splitext(item.get("name") or "")[1].lower() in VIDEO_EXT
                and _file_priority(item) > 0
                and not is_sample(item.get("name") or "")
            }
        if not allowed:
            log.warning("episode/season files are not ready for %s (%s)", torrent.get("name"), torrent_hash)
            return False

    video_files = []
    missing = []
    for index, item in enumerate(files):
        if allowed is not None and index not in allowed:
            continue
        name = item.get("name") or ""
        ext = os.path.splitext(name)[1].lower()
        if ext not in VIDEO_EXT:
            continue
        if is_sample(name):
            continue
        if _file_priority(item) == 0:
            continue
        size = int(item.get("size") or 0)
        if size < 20 * 1024 * 1024:
            continue
        src = torrent_file_path(torrent, name)
        if not src.exists() and os.path.splitext(name)[1]:
            alt = host_path(torrent.get("content_path"))
            if os.path.isfile(alt):
                src = Path(alt)
        if src.exists():
            video_files.append({"name": name, "src": src, "size": size})
        else:
            # qBittorrent says the file is part of the finished torrent but it
            # is not where we expect it.  Moving the rest must not delete the
            # torrent, otherwise the missing episode is lost for good.
            missing.append(name)

    if not video_files:
        log.warning("no video files yet for %s (%s)", torrent.get("name"), torrent_hash)
        return False

    if job is None:
        detected = detect_payload({
            "title": torrent.get("name", ""),
            "file": video_files[0]["name"] if len(video_files) == 1 else "",
        })
        job = {
            "hash": torrent_hash,
            "title": detected["title"],
            "year": detected["year"],
            "media_type": detected["media_type"],
            "season": detected["season"],
            "episode": detected["episode"],
            "tmdb_id": "",
            "imdb_id": "",
            "category": torrent.get("category") or "",
            "savepath": torrent.get("save_path") or "",
            "qbt_name": torrent.get("name") or "",
            "status": "downloading",
            "dest": "",
            "scope": None,
            "target_file": "",
        }

    title = job["title"]
    year = job["year"]
    media_type = job["media_type"]
    folder = folder_name(job)
    moved = []
    expected = len(video_files)

    if media_type == "series":
        season_counters = {}
        assigned = []
        for item in video_files:
            season, episode = parse_episode_path(item["name"])
            if season is None and len(video_files) == 1:
                season = job.get("season")
            if episode is None and len(video_files) == 1:
                episode = job.get("episode")
            if season is None:
                season = 1
            season = int(season)
            if episode is None:
                # Unnumbered files inside "Season 1/01.mkv" style folders:
                # count per season instead of using the global file index.
                season_counters[season] = season_counters.get(season, 0) + 1
                episode = season_counters[season]
            else:
                episode = int(episode)
                season_counters[season] = max(season_counters.get(season, 0), episode)
            assigned.append(dict(item, season=season, episode=episode))

        # Some packs contain the same episode twice (different quality or a
        # duplicate folder).  Keep the largest copy and move it once.
        unique = {}
        for item in assigned:
            key = (item["season"], item["episode"])
            previous = unique.get(key)
            if previous is None or item["size"] > previous["size"]:
                if previous is not None:
                    log.info(
                        "keeping larger duplicate %s for S%02dE%02d",
                        item["name"], item["season"], item["episode"],
                    )
                unique[key] = item
            else:
                log.info(
                    "skipping smaller duplicate %s for S%02dE%02d",
                    item["name"], item["season"], item["episode"],
                )

        series_files = sorted(
            unique.values(),
            key=lambda item: (item["season"], item["episode"], item["name"].lower()),
        )
        expected = len(series_files)
        for item in series_files:
            season = item["season"]
            episode = item["episode"]
            season_dir = ensure_dir(SERIES / folder / ("Season %02d" % season))
            stem = "%s%s - S%02dE%02d" % (title, " (%s)" % year if year else "", season, episode)
            dst = move_file(item["src"], season_dir / (safe_name(stem, 180) + item["src"].suffix.lower()))
            moved.append((item["name"], dst))
            move_subtitles(files, item["name"], dst, torrent)
    else:
        item = max(video_files, key=lambda entry: entry["size"])
        movie_dir = ensure_dir(MOVIES / folder)
        stem = "%s%s" % (title, " (%s)" % year if year else "")
        dst = move_file(item["src"], movie_dir / (safe_name(stem, 180) + item["src"].suffix.lower()))
        moved.append((item["name"], dst))
        move_subtitles(files, item["name"], dst, torrent)
        expected = 1

    dest = str(moved[0][1].parent) if moved else ""
    update_job(torrent_hash, status="done", dest=dest)
    if missing or len(moved) < expected:
        log.warning(
            "moved %d of %d video files for %s (%d missing); keeping torrent for recovery",
            len(moved), expected, torrent.get("name"), len(missing),
        )
        return True
    try:
        qbt.delete(torrent_hash, delete_files=True)
    except Exception as exc:
        log.warning("could not remove finished torrent %s: %s", torrent_hash, exc)
    log.info("organized %s -> %s", torrent.get("name"), dest)
    return True


def move_subtitles(files, video_name, video_dest, torrent):
    for item in files:
        name = item.get("name") or ""
        ext = os.path.splitext(name)[1].lower()
        if ext not in SUB_EXT:
            continue
        if not same_episode_name(video_name, name):
            continue
        src = torrent_file_path(torrent, name)
        if not src.exists():
            continue
        lang = subtitle_language(os.path.basename(name))
        suffix = ("." + lang if lang else "") + ext
        dst = video_dest.with_name(video_dest.stem + suffix)
        move_file(src, dst)


def organize_once(force=False):
    if not _organize_lock.acquire(blocking=False):
        return False
    try:
        qbt = Qbt()
        try:
            torrents = qbt.info(tag="media-auto")
        except Exception as exc:
            log.warning("qBittorrent is not available: %s", exc)
            return False
        changed = False
        for torrent in torrents:
            try:
                if organize_torrent(qbt, torrent):
                    changed = True
            except Exception:
                log.exception("failed to organize %s", torrent.get("name"))
        return changed
    finally:
        _organize_lock.release()


def organizer_loop():
    while True:
        try:
            organize_once()
        except Exception:
            log.exception("organizer loop failed")
        time.sleep(60)


# --------------------------------------------------------------------------
# jobs
# --------------------------------------------------------------------------

def get_job(torrent_hash):
    with _db_lock, db() as conn:
        row = conn.execute("SELECT * FROM jobs WHERE hash = ?", (torrent_hash,)).fetchone()
    return dict(row) if row else None


def save_job(job):
    now = time.time()
    with _db_lock, db() as conn:
        conn.execute(
            """
            INSERT INTO jobs(hash, title, year, media_type, season, episode, tmdb_id,
                             imdb_id, category, savepath, qbt_name, status, dest,
                             scope, target_file, created_at, updated_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(hash) DO UPDATE SET
                title=excluded.title,
                year=excluded.year,
                media_type=excluded.media_type,
                season=excluded.season,
                episode=excluded.episode,
                tmdb_id=excluded.tmdb_id,
                imdb_id=excluded.imdb_id,
                category=excluded.category,
                savepath=excluded.savepath,
                qbt_name=excluded.qbt_name,
                status=excluded.status,
                dest=excluded.dest,
                scope=excluded.scope,
                target_file=excluded.target_file,
                updated_at=excluded.updated_at
            """,
            (
                job["hash"], job.get("title"), job.get("year"), job.get("media_type"),
                job.get("season"), job.get("episode"), job.get("tmdb_id"),
                job.get("imdb_id"), job.get("category"), job.get("savepath"),
                job.get("qbt_name"), job.get("status"), job.get("dest"),
                job.get("scope"), job.get("target_file"),
                job.get("created_at") or now, now,
            ),
        )


def update_job(torrent_hash, **fields):
    if not fields:
        return
    fields["updated_at"] = time.time()
    clauses = ", ".join("%s = ?" % key for key in fields)
    values = list(fields.values()) + [torrent_hash]
    with _db_lock, db() as conn:
        conn.execute("UPDATE jobs SET " + clauses + " WHERE hash = ?", values)


# qBittorrent is polled by the Lampa downloads tab every few seconds.  A short
# cache keeps that from piling up requests when the disk is busy.
_qbt_info_cache = {"at": 0.0, "data": []}
_qbt_info_lock = threading.Lock()


def qbt_info_cached(max_age=2.0):
    now = time.time()
    with _qbt_info_lock:
        if _qbt_info_cache["data"] and now - _qbt_info_cache["at"] < max_age:
            return _qbt_info_cache["data"]
    try:
        data = Qbt().info()
    except Exception:
        data = []
    with _qbt_info_lock:
        _qbt_info_cache["at"] = time.time()
        _qbt_info_cache["data"] = data
    return data


# --------------------------------------------------------------------------
# library folders / job control
# --------------------------------------------------------------------------

def library_root(kind):
    value = str(kind or "").strip().lower()
    if value in ("movie", "movies", "film", "films", "фильм", "фильмы"):
        return MOVIES, "movies"
    if value in ("series", "tv", "show", "shows", "сериал", "сериалы"):
        return SERIES, "series"
    raise ValueError("unknown library type")


def _rel_parts(name):
    text = str(name or "").replace("\\", "/").strip("/")
    parts = [part for part in text.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ValueError("bad library path")
    return parts


def resolve_library_item(kind, name):
    root, canonical = library_root(kind)
    path = root.joinpath(*_rel_parts(name))
    try:
        resolved = path.resolve()
        root_resolved = root.resolve()
        if resolved != root_resolved and root_resolved not in resolved.parents:
            raise ValueError("path outside library")
    except OSError:
        pass
    if path == root or not path.exists():
        raise ValueError("not found")
    return path, canonical


def _path_stats(path):
    path = Path(path)
    size = 0
    videos = 0
    if path.is_file():
        try:
            size = path.stat().st_size
        except OSError:
            pass
        if path.suffix.lower() in VIDEO_EXT:
            videos = 1
        return size, videos
    try:
        for item in path.rglob("*"):
            if not item.is_file():
                continue
            try:
                size += item.stat().st_size
            except OSError:
                pass
            if item.suffix.lower() in VIDEO_EXT:
                videos += 1
    except OSError:
        pass
    return size, videos


def _video_files(path):
    path = Path(path)
    if path.is_file():
        return [path] if path.suffix.lower() in VIDEO_EXT else []
    try:
        return sorted(
            item for item in path.rglob("*")
            if item.is_file() and item.suffix.lower() in VIDEO_EXT
        )
    except OSError:
        return []


def _is_media_dir(path):
    """A movie folder has a video directly inside; a series folder has a
    Season NN subfolder.  Everything else is treated as a collection and
    scanned recursively so nested libraries stay manageable."""
    try:
        for child in path.iterdir():
            if child.is_file() and child.suffix.lower() in VIDEO_EXT:
                return True
            if child.is_dir() and SEASON_DIR_RE.match(child.name):
                return True
    except OSError:
        pass
    return False


FOLDER_MARKER = ".media-folder"


def _is_named_folder(path):
    """A folder created from the library UI stays visible even when empty."""
    try:
        return (Path(path) / FOLDER_MARKER).is_file()
    except OSError:
        return False


def _is_collection_folder(path):
    """A marked folder is a title-less container; season folders are not."""
    path = Path(path)
    if SEASON_DIR_RE.match(path.name):
        return False
    return (not _is_media_dir(path)) and _is_named_folder(path)


def scan_library(kind, include_nested=False):
    root, canonical = library_root(kind)
    ensure_dir(root)
    items = []

    def walk(directory, prefix, depth):
        if depth > 8:
            return
        try:
            children = sorted(directory.iterdir(), key=lambda item: item.name.lower())
        except OSError:
            return
        for child in children:
            if child.name.startswith("."):
                continue
            rel = (prefix + "/" + child.name).strip("/")
            if child.is_file():
                if child.suffix.lower() in VIDEO_EXT:
                    size, videos = _path_stats(child)
                    meta = _browse_file_meta(child)
                    season, episode = parse_episode_path(rel)
                    items.append({
                        "name": child.name,
                        "rel": rel,
                        "parent": prefix,
                        "is_dir": False,
                        "kind": "video",
                        "type": canonical,
                        "videos": videos,
                        "size": size,
                        "mtime": int(child.stat().st_mtime),
                        "title": meta["title"],
                        "year": meta["year"],
                        "tmdbid": meta["tmdbid"],
                        "imdbid": meta["imdbid"],
                        "title_rel": _title_rel_for(rel),
                        "play_rel": rel,
                        "season": season,
                        "episode": episode,
                        "subtitles": [],
                    })
                continue
            if not child.is_dir():
                continue
            media_dir = _is_media_dir(child)
            named_folder = (not media_dir) and _is_named_folder(child)
            if media_dir or named_folder:
                size, videos = _path_stats(child)
                video_paths = _video_files(child)
                meta = _media_meta(child, canonical, video_paths[:8])
                try:
                    mtime = int(child.stat().st_mtime)
                except OSError:
                    mtime = 0
                items.append({
                    "name": child.name,
                    "rel": rel,
                    "parent": prefix,
                    "is_dir": True,
                    "kind": "folder",
                    "type": canonical,
                    "collection": bool(named_folder and not SEASON_DIR_RE.match(child.name)),
                    "videos": videos,
                    "size": size,
                    "mtime": mtime,
                    "title": meta["title"],
                    "year": meta["year"],
                    "tmdbid": meta["tmdbid"],
                    "imdbid": meta["imdbid"],
                    "title_rel": rel,
                    "play_rel": _rel_to_root(video_paths[0], root) if len(video_paths) == 1 else "",
                    "subtitles": [],
                })
                if named_folder and include_nested:
                    walk(child, rel, depth + 1)
            else:
                walk(child, rel, depth + 1)

    walk(root, "", 0)
    return items


def library_disk_usage(sections):
    """Disk totals plus the space occupied by the scanned library."""
    probe = MOVIES.parent if MOVIES.parent.exists() else BASE
    try:
        total, used, free = shutil.disk_usage(str(probe))
    except OSError:
        total = used = free = 0
    usage = {}
    for key, items in (sections or {}).items():
        usage[key] = sum(int(item.get("size") or 0) for item in (items or []))
    return {
        "total": int(total),
        "used": int(used),
        "free": int(free),
        "library": int(sum(usage.values())),
    }, usage


_find_cache = {}
_find_lock = threading.Lock()


def _invalidate_find_cache():
    """Drop cached scan results after a move/rename/delete."""
    with _find_lock:
        _find_cache.clear()


def _match_norm(text):
    value = str(text or "").lower().replace("ё", "е")
    value = re.sub(r"[^0-9a-zа-я]+", " ", value)
    return re.sub(r"\s+", " ", value).strip()


def find_library_match(kind, title, original_title="", year="", tmdbid=""):
    """Find a local library item for an online card.

    Titles are compared in both the localized and the original language, and
    the year is used to break ties, so an online card can offer a local copy
    without the user having to browse the library first.
    """
    _root, canonical = library_root(kind)
    now = time.time()
    with _find_lock:
        cached = _find_cache.get(canonical)
    if cached and now - cached[0] < 20:
        items = cached[1]
    else:
        items = scan_library(canonical, include_nested=True)
        with _find_lock:
            _find_cache[canonical] = (now, items)

    wanted = []
    for value in (title, original_title):
        normalized = _match_norm(value)
        if normalized and normalized not in wanted:
            wanted.append(normalized)
    year = str(year or "").strip()[:4]
    tmdbid = str(tmdbid or "").strip()

    best = None
    best_score = -999
    for item in items:
        if item.get("collection"):
            continue
        score = 0
        item_tmdb = str(item.get("tmdbid") or "").strip()
        tmdb_hit = bool(tmdbid and item_tmdb and tmdbid == item_tmdb)
        if tmdb_hit:
            score += 12
        matched = tmdb_hit
        for name in (item.get("title"), item.get("name"), item.get("title_rel")):
            candidate = _match_norm(name)
            if not candidate:
                continue
            for want in wanted:
                if candidate == want:
                    score = max(score, 6)
                    matched = True
                elif want in candidate or candidate in want:
                    score = max(score, 4)
                    matched = True
        if not matched:
            continue
        item_year = str(item.get("year") or "").strip()
        if year and item_year:
            try:
                delta = abs(int(item_year) - int(year))
            except ValueError:
                delta = 99
            if delta == 0:
                score += 2
            elif delta <= 1:
                score += 1
            else:
                score -= 3
        if score > best_score:
            best_score = score
            best = item
    if best is not None and best_score >= 3:
        return {"match": best, "score": best_score, "type": canonical}
    return {"match": None, "score": best_score, "type": canonical}


def _cleanup_empty(path, stop):
    path = Path(path)
    stop = Path(stop)
    while path != stop and path.is_dir():
        try:
            if any(path.iterdir()):
                break
        except OSError:
            break
        try:
            path.rmdir()
        except OSError:
            break
        path = path.parent


def _library_root_for(path):
    path = Path(path).resolve()
    for root in (MOVIES, SERIES):
        root = root.resolve()
        if path == root or root in path.parents:
            return root
    return None


def _update_dest_prefix(old, new):
    old_text = str(old)
    new_text = str(new)
    with _db_lock, db() as conn:
        rows = conn.execute("SELECT hash, dest FROM jobs WHERE dest IS NOT NULL AND dest != ''").fetchall()
        for row in rows:
            dest = str(row["dest"])
            if dest == old_text or dest.startswith(old_text.rstrip("/") + "/"):
                updated = new_text + dest[len(old_text):]
                conn.execute("UPDATE jobs SET dest = ?, updated_at = ? WHERE hash = ?", (updated, time.time(), row["hash"]))


def _set_dest_under(old, new):
    """Point every job whose dest lived under *old* at *new*.

    Used when the folder layout changes completely (a series becomes a movie
    and its Season folder disappears), so a plain prefix rewrite would leave
    a path that no longer exists.
    """
    old_text = str(old)
    new_text = str(new)
    with _db_lock, db() as conn:
        rows = conn.execute("SELECT hash, dest FROM jobs WHERE dest IS NOT NULL AND dest != ''").fetchall()
        for row in rows:
            dest = str(row["dest"])
            if dest == old_text or dest.startswith(old_text.rstrip("/") + "/"):
                conn.execute(
                    "UPDATE jobs SET dest = ?, updated_at = ? WHERE hash = ?",
                    (new_text, time.time(), row["hash"]),
                )


def _forget_jobs_under(path):
    old_text = str(path)
    with _db_lock, db() as conn:
        rows = conn.execute("SELECT hash, dest FROM jobs WHERE dest IS NOT NULL AND dest != ''").fetchall()
        for row in rows:
            dest = str(row["dest"])
            if dest == old_text or dest.startswith(old_text.rstrip("/") + "/"):
                conn.execute(
                    "UPDATE jobs SET status = 'removed', dest = '', updated_at = ? WHERE hash = ?",
                    (time.time(), row["hash"]),
                )


def _job_title_dir(job):
    dest = Path(job.get("dest") or "")
    if not job.get("dest"):
        return None
    if dest.is_dir() and re.match(r"(?i)^(season|сезон)\s*\d+", dest.name):
        return dest.parent
    if dest.is_file():
        return dest.parent
    return dest


def _move_title_to_type(job, media_type):
    title_dir = _job_title_dir(job)
    if not title_dir or not title_dir.exists():
        return job.get("dest") or ""

    root = _library_root_for(title_dir)
    if root is None:
        return job.get("dest") or ""

    folder = folder_name(job)
    title = safe_name(job.get("title") or "Unknown", 160)
    year = str(job.get("year") or "").strip()
    stem = safe_name(title + (" (%s)" % year if year else ""), 180)
    videos = _video_files(title_dir)

    if media_type == "movie":
        if len(videos) != 1:
            raise ValueError(
                "В папке %d видеофайлов — фильмом можно сделать только одиночный файл"
                % len(videos)
            )
        video = videos[0]
        dst_dir = ensure_dir(MOVIES / folder)
        dst = move_file(video, dst_dir / (stem + video.suffix.lower()))
        _cleanup_empty(video.parent, root)
        _cleanup_empty(title_dir, root)
        _set_dest_under(title_dir, dst_dir)
        return str(dst_dir)

    if len(videos) == 1:
        video = videos[0]
        dst_dir = ensure_dir(SERIES / folder / "Season 01")
        dst = move_file(video, dst_dir / (stem + " - S01E01" + video.suffix.lower()))
        _cleanup_empty(video.parent, root)
        _cleanup_empty(title_dir, root)
        _set_dest_under(title_dir, dst_dir)
        return str(dst_dir)

    dst_dir = SERIES / folder
    if title_dir != dst_dir:
        if dst_dir.exists():
            raise ValueError("Папка «%s» уже существует" % dst_dir.name)
        ensure_dir(dst_dir.parent)
        shutil.move(str(title_dir), str(dst_dir))
        _update_dest_prefix(title_dir, dst_dir)
    return str(dst_dir)


def reclassify_job(torrent_hash, media_type):
    job = get_job(torrent_hash)
    if not job:
        raise ValueError("job not found")
    value = str(media_type or "").strip().lower()
    if value not in ("movie", "series"):
        raise ValueError("bad media type")
    candidate = dict(job)
    candidate["media_type"] = value
    candidate["scope"] = "movie" if value == "movie" else "series"
    if value == "movie":
        candidate["season"] = None
        candidate["episode"] = None
    new_dest = _move_title_to_type(candidate, value)
    update_job(
        torrent_hash,
        media_type=value,
        scope=candidate["scope"],
        season=candidate.get("season"),
        episode=candidate.get("episode"),
        dest=new_dest,
    )
    return get_job(torrent_hash)


def control_job(torrent_hash, action):
    job = get_job(torrent_hash)
    if not job:
        raise ValueError("job not found")
    action = str(action or "").strip().lower()
    status = str(job.get("status") or "")

    if action == "pause":
        if status in ("done", "canceled", "removed"):
            raise ValueError("задание уже завершено")
        Qbt().set_paused(torrent_hash, True)
        update_job(torrent_hash, status="paused")
    elif action == "resume":
        if status in ("done", "canceled", "removed"):
            raise ValueError("задание уже завершено")
        Qbt().set_paused(torrent_hash, False)
        update_job(torrent_hash, status="downloading")
    elif action == "cancel":
        if status == "done":
            # Never delete an organized movie/series by accident.
            update_job(torrent_hash, status="removed")
        else:
            try:
                Qbt().delete(torrent_hash, delete_files=True)
            except Exception as exc:
                log.warning("could not delete canceled torrent %s: %s", torrent_hash, exc)
            update_job(torrent_hash, status="canceled")
    elif action in ("remove", "forget", "hide"):
        update_job(torrent_hash, status="removed")
    else:
        raise ValueError("unknown action")
    return get_job(torrent_hash)


def library_move(kind, name, target_kind, target_folder="", new_name=""):
    src, canonical = resolve_library_item(kind, name)
    target_root, target_canonical = library_root(target_kind)
    folder_parts = _rel_parts(target_folder) if target_folder else []
    dest_parent = target_root.joinpath(*folder_parts)
    ensure_dir(dest_parent)
    final_name = safe_name(new_name or src.name, 180)
    if not final_name:
        raise ValueError("bad name")

    if canonical == target_canonical:
        dst = dest_parent / final_name
        if dst == src:
            return {"path": str(dst)}
        if dst.exists() and src.is_dir():
            raise ValueError("«%s» уже существует" % final_name)
        ensure_dir(dst.parent)
        if src.is_dir():
            shutil.move(str(src), str(dst))
        else:
            # A file drop must never overwrite: identical files are dropped as
            # duplicates, other name clashes get a "(2)" suffix.
            dst = move_file(src, dst)
        _update_dest_prefix(src, dst)
        try:
            watch_progress_rekey(
                canonical,
                str(name).strip("/"),
                _rel_to_root(dst, target_root),
            )
        except Exception:
            pass
        _invalidate_find_cache()
        return {"path": str(dst)}

    videos = _video_files(src)
    if not videos:
        raise ValueError("в папке нет видеофайлов")
    if canonical == "series" and len(videos) > 1:
        raise ValueError(
            "В папке %d серий — переключить в фильм можно только одиночный файл"
            % len(videos)
        )

    base = src.name if src.is_dir() else src.stem
    title = clean_title(base) or safe_name(base, 120)
    match = YEAR_RE.search(base)
    year = match.group(1) if match else ""
    stem = safe_name(title + (" (%s)" % year if year else ""), 180)
    folder = safe_name(stem, 180)
    source_root = library_root(kind)[0]

    if target_canonical == "movies":
        dst_dir = ensure_dir(dest_parent / folder)
        dst = move_file(videos[0], dst_dir / (stem + videos[0].suffix.lower()))
        _cleanup_empty(videos[0].parent, source_root)
        if src.is_dir():
            _cleanup_empty(src, source_root)
        _set_dest_under(src, dst_dir)
        try:
            watch_progress_rekey(
                canonical,
                _rel_to_root(videos[0], source_root),
                _rel_to_root(dst, target_root),
                target_canonical,
            )
        except Exception:
            pass
        _invalidate_find_cache()
        return {"path": str(dst_dir)}

    dst_dir = ensure_dir(dest_parent / folder / "Season 01")
    dst = move_file(
        videos[0],
        dst_dir / (stem + " - S01E01" + videos[0].suffix.lower()),
    )
    _cleanup_empty(videos[0].parent, source_root)
    if src.is_dir():
        _cleanup_empty(src, source_root)
    _set_dest_under(src, dst_dir)
    try:
        watch_progress_rekey(
            canonical,
            _rel_to_root(videos[0], source_root),
            _rel_to_root(dst, target_root),
            target_canonical,
        )
    except Exception:
        pass
    _invalidate_find_cache()
    return {"path": str(dest_parent / folder)}


def library_rename(kind, name, new_name):
    src, _canonical = resolve_library_item(kind, name)
    final_name = safe_name(new_name, 180)
    if not final_name:
        raise ValueError("bad name")
    dst = src.parent / final_name
    if dst == src:
        return {"path": str(dst)}
    if dst.exists():
        raise ValueError("«%s» уже существует" % final_name)
    shutil.move(str(src), str(dst))
    _update_dest_prefix(src, dst)
    try:
        root, _root_canonical = library_root(kind)
        watch_progress_rekey(
            _canonical,
            str(name).strip("/"),
            _rel_to_root(dst, root),
        )
    except Exception:
        pass
    _invalidate_find_cache()
    return {"path": str(dst)}


def library_mkdir(kind, name, parent=""):
    root, _canonical = library_root(kind)
    parts = _rel_parts(parent) if parent else []
    final_name = safe_name(name, 180)
    if not final_name:
        raise ValueError("bad name")
    path = root.joinpath(*parts) / final_name
    if path.exists():
        raise ValueError("«%s» уже существует" % final_name)
    ensure_dir(path)
    try:
        (path / FOLDER_MARKER).write_text("", encoding="utf-8")
    except OSError:
        pass
    _invalidate_find_cache()
    return {"path": str(path)}


def library_delete(kind, name):
    src, _canonical = resolve_library_item(kind, name)
    _forget_jobs_under(src)
    if src.is_dir():
        shutil.rmtree(src)
    else:
        src.unlink()
    _invalidate_find_cache()
    return {"deleted": True}


def library_gather(kind, target_folder, sources):
    """Move the contents of several folders/files directly into one folder.

    Unlike library_move (which nests a folder as a subfolder), this flattens:
    every file from the selected folders lands in the target folder itself.
    Empty source folders are removed.  Name collisions are resolved by
    move_file (same-size duplicates are dropped, otherwise a numbered suffix).
    """
    root, canonical = library_root(kind)
    target = root.joinpath(*_rel_parts(target_folder)) if target_folder else root
    try:
        target_resolved = target.resolve()
        root_resolved = root.resolve()
        if target_resolved != root_resolved and root_resolved not in target_resolved.parents:
            raise ValueError("path outside library")
    except OSError:
        target_resolved = target

    moved = 0
    skipped = 0
    sources = [str(name) for name in (sources or []) if str(name or "").strip("/")]
    # Parents first: if both a folder and its child are selected, the parent
    # absorbs the child and the child path then no longer exists.
    sources.sort(key=lambda name: len(name.split("/")))

    for name in sources:
        try:
            src, _source_canonical = resolve_library_item(kind, name)
            src_resolved = src.resolve()
        except (OSError, ValueError):
            skipped += 1
            continue

        # Never gather a folder into itself or into its own descendant.
        if src_resolved == target_resolved or src_resolved in target_resolved.parents:
            skipped += 1
            continue

        if src.is_file():
            if src.parent.resolve() == target_resolved:
                continue
            old_rel = _rel_to_root(src, root)
            dst = move_file(src, target / src.name)
            moved += 1
            if src.suffix.lower() in VIDEO_EXT:
                try:
                    watch_progress_rekey(canonical, old_rel, _rel_to_root(dst, root))
                except Exception:
                    pass
            continue

        if not src.is_dir():
            skipped += 1
            continue

        files = []
        try:
            files = [
                path for path in src.rglob("*")
                if path.is_file() and not path.name.startswith(".")
            ]
        except OSError:
            files = []
        files.sort(key=lambda path: len(path.parts), reverse=True)
        for path in files:
            if not path.exists():
                continue
            old_rel = _rel_to_root(path, root)
            dst = move_file(path, target / path.name)
            moved += 1
            if path.suffix.lower() in VIDEO_EXT:
                try:
                    watch_progress_rekey(canonical, old_rel, _rel_to_root(dst, root))
                except Exception:
                    pass
        try:
            marker = src / FOLDER_MARKER
            if marker.is_file():
                marker.unlink()
        except OSError:
            pass
        _cleanup_empty(src, root)

    _invalidate_find_cache()
    return {
        "path": str(target),
        "target": _rel_to_root(target, root),
        "moved": moved,
        "skipped": skipped,
    }


# --------------------------------------------------------------------------
# watch progress
#
# Lampa keeps its own timeline in the browser, but local playback is also
# opened from several cards/devices.  A tiny server-side map makes "continue"
# survive a cleared cache, a second browser and the local library screen.
# --------------------------------------------------------------------------

WATCH_PROGRESS_PATH = BASE / "api" / "watch-progress.json"
_watch_progress = {}
_watch_progress_loaded = False
_watch_progress_lock = threading.Lock()


def _watch_progress_load():
    global _watch_progress_loaded
    if _watch_progress_loaded:
        return
    with _watch_progress_lock:
        if _watch_progress_loaded:
            return
        _watch_progress_loaded = True
        try:
            raw = json.loads(WATCH_PROGRESS_PATH.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return
        if isinstance(raw, dict):
            for key, entry in raw.items():
                if isinstance(entry, dict) and entry.get("rel"):
                    _watch_progress[key] = entry


def _watch_progress_save_locked():
    try:
        WATCH_PROGRESS_PATH.parent.mkdir(parents=True, exist_ok=True)
        tmp = WATCH_PROGRESS_PATH.parent / (WATCH_PROGRESS_PATH.name + ".tmp")
        tmp.write_text(json.dumps(_watch_progress, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, WATCH_PROGRESS_PATH)
    except OSError as exc:
        log.debug("watch progress save failed: %s", exc)


def _watch_progress_key(kind, rel):
    return "%s|%s" % (kind, str(rel or "").strip("/"))


def _watch_progress_entry(kind, rel):
    entry = dict(_watch_progress.get(_watch_progress_key(kind, rel)) or {})
    if not entry:
        return {}
    entry["resume"] = bool(
        float(entry.get("time") or 0) > 5
        and float(entry.get("percent") or 0) < 90
    )
    return entry


def watch_progress_get(kind, rel):
    _watch_progress_load()
    rel = str(rel or "").strip("/")
    if not rel:
        return {}
    with _watch_progress_lock:
        exact = _watch_progress_entry(kind, rel)
        if exact:
            return exact
        # A series folder is not a file: return the most recently watched
        # episode below it.  The same prefix rule covers a movie folder.
        best = None
        for entry in _watch_progress.values():
            if str(entry.get("kind") or "") != kind:
                continue
            candidate = str(entry.get("series_rel") or "")
            file_rel = str(entry.get("rel") or "")
            if not (
                candidate == rel
                or file_rel == rel
                or file_rel.startswith(rel + "/")
            ):
                continue
            if best is None or float(entry.get("updated") or 0) > float(best.get("updated") or 0):
                best = entry
        if not best:
            return {}
        result = dict(best)
        result["resume"] = bool(
            float(result.get("time") or 0) > 5
            and float(result.get("percent") or 0) < 90
        )
        return result


def watch_progress_set(kind, rel, series="", season=0, episode=0, position=0.0, duration=0.0):
    _watch_progress_load()
    kind = "series" if kind == "series" else "movies"
    rel = str(rel or "").strip("/")
    if not rel:
        raise ValueError("name is required")
    try:
        position = max(0.0, float(position or 0))
        duration = max(0.0, float(duration or 0))
    except (TypeError, ValueError):
        position = duration = 0.0
    if duration > 0 and position > duration:
        position = duration
    percent = round(position / duration * 100, 1) if duration > 0 else 0.0
    entry = {
        "kind": kind,
        "rel": rel,
        "series_rel": str(series or "").strip("/"),
        "season": int(season or 0),
        "episode": int(episode or 0),
        "time": round(position, 2),
        "duration": round(duration, 2),
        "percent": percent,
        "updated": time.time(),
    }
    with _watch_progress_lock:
        _watch_progress[_watch_progress_key(kind, rel)] = entry
        if len(_watch_progress) > 4000:
            stale = sorted(
                _watch_progress,
                key=lambda key: float((_watch_progress.get(key) or {}).get("updated") or 0),
            )[: len(_watch_progress) - 3000]
            for key in stale:
                _watch_progress.pop(key, None)
        _watch_progress_save_locked()
    return entry


def watch_progress_rekey(kind, old_rel, new_rel, new_kind=""):
    """Keep resume points attached to a file/folder after a move or rename."""
    _watch_progress_load()
    old_rel = str(old_rel or "").strip("/")
    new_rel = str(new_rel or "").strip("/")
    if not old_rel or not new_rel or old_rel == new_rel:
        return
    new_kind = str(new_kind or "").strip()
    changed = False
    with _watch_progress_lock:
        for entry in _watch_progress.values():
            if str(entry.get("kind") or "") != kind:
                continue
            for field in ("rel", "series_rel"):
                value = str(entry.get(field) or "")
                if value == old_rel or value.startswith(old_rel + "/"):
                    entry[field] = new_rel + value[len(old_rel):]
                    changed = True
            if new_kind and new_kind != kind:
                entry["kind"] = new_kind
                changed = True
        if changed:
            _watch_progress_save_locked()


def watch_progress_for_item(kind, rel):
    _watch_progress_load()
    rel = str(rel or "").strip("/")
    if not rel:
        return {}
    with _watch_progress_lock:
        best = None
        for entry in _watch_progress.values():
            if str(entry.get("kind") or "") != kind:
                continue
            series_rel = str(entry.get("series_rel") or "")
            file_rel = str(entry.get("rel") or "")
            if not (
                series_rel == rel
                or file_rel == rel
                or file_rel.startswith(rel + "/")
            ):
                continue
            if best is None or float(entry.get("updated") or 0) > float(best.get("updated") or 0):
                best = entry
        return dict(best or {})


def watch_progress_sections(sections):
    _watch_progress_load()
    result = {}
    for kind, items in (sections or {}).items():
        bucket = {}
        for item in items or []:
            entry = watch_progress_for_item(kind, item.get("rel") or "")
            if entry:
                bucket[item.get("rel") or ""] = entry
        result[kind] = bucket
    return result


def library_organize_seasons(kind, name):
    """Move episode files into ``Season NN`` folders inside a series folder."""
    src, canonical = resolve_library_item(kind, name)
    if canonical != "series":
        raise ValueError("это не сериал")
    if not src.is_dir():
        raise ValueError("выберите папку сериала")
    if SEASON_DIR_RE.match(src.name):
        raise ValueError("выберите папку сериала, а не сезон")
    root, _canonical = library_root("series")
    videos = [video for video in _video_files(src) if not _is_junk_video(video)]
    moved = 0
    skipped = 0
    for video in videos:
        rel = _rel_to_root(video, root)
        season, episode = parse_episode_path(rel)
        if not season or season <= 0:
            parent_match = re.search(
                r"(?i)^(?:season|сезон|s)\s*(\d{1,2})\b", video.parent.name
            )
            season = int(parent_match.group(1)) if parent_match else 1
        season_dir = ensure_dir(src / ("Season %02d" % season))
        target = season_dir / video.name
        try:
            same = target.resolve() == video.resolve()
        except OSError:
            same = False
        if same:
            skipped += 1
            continue
        if target.exists():
            skipped += 1
            continue
        old_rel = rel
        move_file(video, target)
        _move_sidecars(video, target)
        try:
            watch_progress_rekey(
                "series",
                old_rel,
                _rel_to_root(target, root),
            )
        except Exception:
            pass
        moved += 1
    _cleanup_empty(src, root)
    if moved:
        _invalidate_find_cache()
    return {"moved": moved, "skipped": skipped, "path": _rel_to_root(src, root)}



# --------------------------------------------------------------------------
# Radarr/Sonarr-style renaming
# --------------------------------------------------------------------------

NAMING_PRESETS = {
    "movies": [
        {
            "id": "jellyfin",
            "title": "Jellyfin: Фильм (Год)",
            "template": "{title} ({year})/{title} ({year}){ext}",
        },
        {
            "id": "tmdb",
            "title": "Jellyfin + TMDB ID",
            "template": "{title} ({year}) [tmdbid-{tmdbid}]/{title} ({year}) [tmdbid-{tmdbid}]{ext}",
        },
        {
            "id": "quality",
            "title": "С качеством",
            "template": "{title} ({year})/{title} ({year}) - {quality}{ext}",
        },
        {
            "id": "year_first",
            "title": "Год перед названием",
            "template": "{title} ({year})/{year} - {title}{ext}",
        },
    ],
    "series": [
        {
            "id": "jellyfin",
            "title": "Jellyfin: S01E01",
            "template": "{title} ({year})/Season {season:02}/{title} ({year}) - S{season:02}E{episode:02}{ext}",
        },
        {
            "id": "episode_title",
            "title": "Jellyfin + название серии",
            "template": "{title} ({year})/Season {season:02}/{title} ({year}) - S{season:02}E{episode:02} - {episode_title}{ext}",
        },
        {
            "id": "compact",
            "title": "Компактно: S01E01",
            "template": "{title} ({year})/Season {season:02}/S{season:02}E{episode:02}{ext}",
        },
        {
            "id": "multi_season",
            "title": "Мультисезон: только сезон в папке",
            "template": "{title} ({year})/Season {season:02}/{title} - S{season:02}E{episode:02}{ext}",
        },
    ],
}

SIDECAR_EXT = {".srt", ".ass", ".ssa", ".sub", ".idx", ".vtt", ".sup"}
JUNK_DIR_RE = re.compile(
    r"(?i)^(?:extras?|featurettes?|behind[\s._-]*the[\s._-]*scenes|"
    r"deleted[\s._-]*scenes?|interviews?|samples?|trailers?|bonus)$"
)
SEASON_DIR_RE = re.compile(
    # Accept "Season 1", "S01", and real-world variants such as
    # "Season 1 (BluRay)" or "Season 2 (AMZN WEB-DL)".
    r"(?i)^(?:(?:season|сезон|s)\s*\d{1,2}\b|\d{1,2}\s*(?:season|сезон)\b)"
)


def naming_presets(kind):
    _root, canonical = library_root(kind)
    return NAMING_PRESETS.get(canonical, [])


def _quality_tag(name):
    text = str(name or "")
    found = []
    patterns = (
        r"(?i)\b(2160p|1080p|1080i|720p|576p|480p|4K|UHD)\b",
        r"(?i)\b(BDRemux|BDRip|Blu[\s._-]?Ray|WEB[\s._-]?DL|WEB[\s._-]?Rip|HDRip|DVDRip|HDTV)\b",
        r"(?i)\b(HEVC|x265|x264|H\.265|H\.264|AV1)\b",
    )
    for pattern in patterns:
        match = re.search(pattern, text)
        if match:
            value = re.sub(r"[\s._]+", "-", match.group(1))
            found.append(value)
    unique = []
    for value in found:
        if value.lower() not in [item.lower() for item in unique]:
            unique.append(value)
    return safe_name(" ".join(unique), 60) if unique else ""


def _episode_title(name):
    """Only trust a real " - Episode title" suffix; release tags are junk."""
    text = str(name or "")
    match = re.search(
        r"(?i)(?:s\d{1,2}[\s._-]*e\d{1,3}|\d{1,2}[xх]\d{1,3})\s*[-–—]\s*(.+)$",
        text,
    )
    if not match:
        return ""
    rest = re.sub(r"(?i)\.(?:mkv|mp4|avi|m4v|mov|ts|m2ts|wmv|webm|mpg|mpeg|flv)$", " ", match.group(1))
    rest = QUALITY_RE.sub(" ", rest)
    rest = re.sub(r"[._]+", " ", rest)
    rest = re.sub(r"\s+", " ", rest).strip(" .-_")
    if len(rest) < 2:
        return ""
    return safe_name(rest, 80)


def _path_job_meta(path):
    path_text = str(path).rstrip("/")
    with _db_lock, db() as conn:
        rows = conn.execute(
            "SELECT * FROM jobs WHERE dest IS NOT NULL AND dest != '' "
            "ORDER BY updated_at DESC"
        ).fetchall()
    for row in rows:
        dest = str(row["dest"]).rstrip("/")
        if dest == path_text or dest.startswith(path_text + "/"):
            return dict(row)
    return {}


def _media_meta(src, kind, videos):
    base = src.name if src.is_dir() else src.stem
    job = _path_job_meta(src)
    title = ""
    year = ""
    if job:
        title = safe_name(str(job.get("title") or ""), 160)
        year = str(job.get("year") or "").strip()
    if not title:
        title = clean_title(base)
    if not title:
        title = safe_name(base, 160)
    if not year:
        match = YEAR_RE.search(base)
        if match:
            year = match.group(1)
    if not year and videos:
        match = YEAR_RE.search(videos[0].name)
        if match:
            year = match.group(1)

    tmdb_match = re.search(r"\[tmdbid-(\d+)\]", base, re.I)
    imdb_match = re.search(r"\[imdbid-(tt\d+)\]", base, re.I)
    tmdb_id = tmdb_match.group(1) if tmdb_match else str((job or {}).get("tmdb_id") or "")
    imdb_id = imdb_match.group(1) if imdb_match else str((job or {}).get("imdb_id") or "")

    quality = _quality_tag(base)
    if not quality and videos:
        quality = _quality_tag(videos[0].name)

    return {
        "title": title,
        "year": year,
        "tmdbid": tmdb_id,
        "imdbid": imdb_id,
        "quality": quality,
    }


def _render_template(template, values):
    def replace(match):
        key = match.group(1)
        width = match.group(2)
        value = values.get(key, "")
        if value is None:
            value = ""
        if isinstance(value, int):
            text = str(value)
            return text.zfill(int(width)) if width else text
        text = str(value)
        return text

    return re.sub(r"\{(\w+)(?::(\d+))?\}", replace, template)


def _template_parts(template, values, original_suffix):
    if not str(template or "").strip():
        raise ValueError("пустой шаблон")
    values = dict(values)
    values["ext"] = original_suffix
    rendered = _render_template(template, values)
    if "{ext}" not in template:
        rendered += original_suffix
    rendered = rendered.replace("\\", "/")
    parts = [part for part in rendered.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ValueError("некорректный шаблон")
    cleaned = []
    for part in parts:
        part = re.sub(r"\(\s*\)", "", part)
        part = re.sub(r"\[\s*\]", "", part)
        part = re.sub(r"(?i)\[\s*(?:tmdb|imdb)id-\s*\]", "", part)
        part = re.sub(r"\s*-\s*-\s*", " - ", part)
        part = re.sub(r"\s*[-–—]\s*(?=\.\w+$)", "", part)
        part = re.sub(r"\s+\.", ".", part)
        part = re.sub(r"\s*[-–—]\s*$", "", part)
        part = re.sub(r'[\\/:*?"<>|]', " ", part)
        part = re.sub(r"\s+", " ", part).strip(" .")
        if not part:
            raise ValueError("шаблон даёт пустое имя файла")
        cleaned.append(part[:180])
    return cleaned


def _is_junk_video(path):
    path = Path(path)
    if JUNK_RE.search(path.name):
        return True
    return any(JUNK_DIR_RE.match(part) for part in path.parts[:-1])


def plan_rename_media(kind, name, template):
    src, _canonical = resolve_library_item(kind, name)
    root, _canonical = library_root(kind)
    videos = [video for video in _video_files(src) if not _is_junk_video(video)]
    if not videos:
        videos = _video_files(src)
    if not videos:
        raise ValueError("в папке нет видеофайлов для переименования")

    meta = _media_meta(src, kind, videos)
    dest_base = src.parent

    items = []
    used_episodes = set()
    for video in sorted(videos):
        rel = video.relative_to(src).as_posix() if src.is_dir() else video.name
        season, episode = parse_episode_path(rel)
        if kind == "movies":
            season = None
            episode = None
        else:
            if season is None or season <= 0:
                season = 1
            if episode is not None and episode > 0:
                used_episodes.add((season, episode))
        items.append([video, season, episode, rel])

    if kind == "series":
        sequence = {}
        for item in items:
            if item[2] is not None and item[2] > 0:
                continue
            season = item[1]
            number = sequence.get(season, 0) + 1
            while (season, number) in used_episodes:
                number += 1
            sequence[season] = number
            item[2] = number
            used_episodes.add((season, number))

    multiple_movies = kind == "movies" and len(items) > 1
    if multiple_movies and "{part}" not in template:
        raise ValueError(
            "в папке %d видеофайла; добавьте {part} в шаблон" % len(items)
        )

    plans = []
    seen_targets = {}
    for index, (video, season, episode, rel) in enumerate(items):
        values = dict(meta)
        values["season"] = season
        values["episode"] = episode
        values["part"] = index + 1 if multiple_movies else ""
        values["episode_title"] = _episode_title(video.name)
        parts = _template_parts(template, values, video.suffix.lower())
        target = dest_base.joinpath(*parts)
        key = str(target)
        if key in seen_targets:
            raise ValueError(
                "шаблон даёт одинаковый путь для «%s» и «%s»"
                % (seen_targets[key].name, video.name)
            )
        seen_targets[key] = video
        conflict = target.exists() and target.resolve() != video.resolve()
        plans.append(
            {
                "source": video,
                "target": target,
                "season": season,
                "episode": episode,
                "episode_title": values["episode_title"],
                "conflict": conflict,
                "rel": rel,
            }
        )

    folder_names = set()
    for plan in plans:
        parts = plan["target"].relative_to(dest_base).parts
        if len(parts) > 1:
            folder_names.add(parts[0])
    if len(folder_names) > 1:
        raise ValueError(
            "первый сегмент шаблона должен быть одинаковым для всех файлов"
        )

    return src, meta, plans


def _move_sidecars(source, target):
    source = Path(source)
    target = Path(target)
    try:
        siblings = list(source.parent.iterdir())
    except OSError:
        return
    for item in siblings:
        if item == source or not item.is_file():
            continue
        if item.suffix.lower() not in SIDECAR_EXT:
            continue
        if not item.name.startswith(source.stem):
            continue
        rest = item.name[len(source.stem):]
        dst = target.with_name(target.stem + rest)
        if dst == item or dst.exists():
            continue
        try:
            move_file(item, dst)
        except OSError:
            pass


def _update_dest_exact(old, new):
    with _db_lock, db() as conn:
        conn.execute(
            "UPDATE jobs SET dest = ?, updated_at = ? WHERE dest = ?",
            (str(new), time.time(), str(old)),
        )


def _remap_jobs_after_rename(src, plans, new_title_dir):
    """Rewrite job destinations to the files that actually exist now."""
    mapping = {str(plan["source"]): plan["target"] for plan in plans}
    season_parents = {}
    for plan in plans:
        if plan["season"] is not None:
            season_parents.setdefault(plan["season"], plan["target"].parent)

    old_prefix = str(src)
    with _db_lock, db() as conn:
        rows = conn.execute(
            "SELECT hash, dest, target_file FROM jobs WHERE dest IS NOT NULL AND dest != ''"
        ).fetchall()
        for row in rows:
            dest = str(row["dest"])
            if dest != old_prefix and not dest.startswith(old_prefix + "/"):
                continue
            new_dest = None
            if dest in mapping:
                new_dest = mapping[dest].parent
            else:
                target_file = str(row["target_file"] or "").replace("\\", "/")
                base = target_file.split("/")[-1] if target_file else ""
                if base:
                    for plan in plans:
                        if plan["source"].name == base:
                            new_dest = plan["target"].parent
                            break
                if new_dest is None:
                    season, _episode = parse_episode_name(Path(dest).name)
                    if season in season_parents:
                        new_dest = season_parents[season]
                if new_dest is None:
                    new_dest = new_title_dir
            conn.execute(
                "UPDATE jobs SET dest = ?, updated_at = ? WHERE hash = ?",
                (str(new_dest), time.time(), row["hash"]),
            )


def rename_media(kind, name, template, dry_run=True):
    src, meta, plans = plan_rename_media(kind, name, template)
    conflicts = [plan for plan in plans if plan["conflict"]]
    payload = {
        "dry_run": bool(dry_run),
        "template": template,
        "title": meta["title"],
        "year": meta["year"],
        "conflicts": len(conflicts),
        "files": [
            {
                "from": plan["rel"],
                "to": plan["target"].relative_to(src.parent).as_posix(),
                "season": plan["season"],
                "episode": plan["episode"],
                "conflict": plan["conflict"],
            }
            for plan in plans
        ],
    }
    if dry_run:
        return payload
    if conflicts:
        raise ValueError(
            "некоторые файлы уже существуют: "
            + ", ".join(plan["target"].name for plan in conflicts[:3])
        )

    old_parents = set()
    moved = 0
    was_dir = src.is_dir()
    for plan in plans:
        source = plan["source"]
        target = plan["target"]
        old_parents.add(source.parent)
        if source.resolve() == target.resolve():
            continue
        ensure_dir(target.parent)
        move_file(source, target)
        _move_sidecars(source, target)
        moved += 1

    for parent in sorted(old_parents, key=lambda item: len(item.parts), reverse=True):
        _cleanup_empty(parent, src.parent)
    if was_dir:
        _cleanup_empty(src, src.parent)

    first_parts = plans[0]["target"].relative_to(src.parent).parts
    new_title_dir = src.parent.joinpath(first_parts[0]) if len(first_parts) > 1 else src.parent
    _remap_jobs_after_rename(src, plans, new_title_dir)

    if moved:
        _invalidate_find_cache()
    payload["moved"] = moved
    payload["new_path"] = str(new_title_dir)
    return payload


# --------------------------------------------------------------------------
# library browser / manual re-identification
# --------------------------------------------------------------------------

def _rel_to_root(path, root):
    try:
        return Path(path).relative_to(Path(root)).as_posix()
    except (ValueError, TypeError):
        return ""


def _title_rel_for(rel):
    """For a file inside Show/Season 01/, return Show, not the season folder."""
    parts = str(rel or "").split("/")
    if len(parts) <= 1:
        return str(rel or "")
    parent = parts[-2]
    if re.match(r"(?i)^(season|сезон)\s*\d+", parent) and len(parts) >= 3:
        return "/".join(parts[:-2])
    return "/".join(parts[:-1])


def _browse_file_meta(path):
    base = path.stem
    title = clean_title(base) or safe_name(base, 160)
    year = ""
    match = YEAR_RE.search(base)
    if match:
        year = match.group(1)
    tmdb_match = re.search(r"\[tmdbid-(\d+)\]", base, re.I)
    imdb_match = re.search(r"\[imdbid-(tt\d+)\]", base, re.I)
    return {
        "title": title,
        "year": year,
        "tmdbid": tmdb_match.group(1) if tmdb_match else "",
        "imdbid": imdb_match.group(1) if imdb_match else "",
    }


def library_browse(kind, rel=""):
    root, canonical = library_root(kind)
    rel = str(rel or "").strip("/")
    if rel:
        parts = _rel_parts(rel)
        path = root.joinpath(*parts)
        try:
            resolved = path.resolve()
            root_resolved = root.resolve()
            if resolved != root_resolved and root_resolved not in resolved.parents:
                raise ValueError("path outside library")
        except OSError:
            pass
        if not path.is_dir():
            raise ValueError("not a directory")
    else:
        parts = []
        path = root

    parent = "/".join(parts[:-1]) if parts else None
    breadcrumbs = []
    current = []
    for part in parts:
        current.append(part)
        breadcrumbs.append({"name": part, "path": "/".join(current)})

    try:
        children = sorted(
            path.iterdir(),
            key=lambda item: (0 if item.is_dir() else 1, item.name.lower()),
        )
    except OSError:
        children = []

    items = []
    for child in children:
        if child.name.startswith("."):
            continue
        child_rel = (rel + "/" + child.name).strip("/") if rel else child.name
        try:
            stat = child.stat()
            mtime = int(stat.st_mtime)
        except OSError:
            mtime = 0

        if child.is_dir():
            videos = _video_files(child)
            size, video_count = _path_stats(child)
            meta = _media_meta(child, canonical, videos[:8])
            is_media = _is_media_dir(child)
            items.append({
                "name": child.name,
                "rel": child_rel,
                "parent": rel,
                "is_dir": True,
                "kind": "folder",
                "is_media": is_media,
                "collection": _is_collection_folder(child),
                "videos": video_count,
                "size": size,
                "mtime": mtime,
                "title": meta["title"],
                "year": meta["year"],
                "tmdbid": meta["tmdbid"],
                "imdbid": meta["imdbid"],
                "title_rel": child_rel,
                "play_rel": _rel_to_root(videos[0], root) if len(videos) == 1 else "",
                "subtitles": [],
            })
            continue

        suffix = child.suffix.lower()
        if suffix in VIDEO_EXT:
            meta = _browse_file_meta(child)
            subtitles = []
            try:
                siblings = list(child.parent.iterdir())
            except OSError:
                siblings = []
            for sibling in siblings:
                if sibling == child or not sibling.is_file():
                    continue
                if sibling.suffix.lower() not in SUB_EXT:
                    continue
                if not same_episode_name(child.name, sibling.name):
                    continue
                lang = subtitle_language(sibling.name)
                subtitles.append({
                    "name": sibling.name,
                    "rel": (child_rel.rsplit("/", 1)[0] + "/" + sibling.name).strip("/"),
                    "label": (lang.upper() + " · " if lang else "") + sibling.name,
                    "lang": lang,
                })
            subtitles.sort(key=lambda item: (item.get("lang") or "zz", item["name"].lower()))
            season, episode = parse_episode_path(child_rel)
            items.append({
                "name": child.name,
                "rel": child_rel,
                "parent": rel,
                "is_dir": False,
                "kind": "video",
                "is_media": False,
                "videos": 1,
                "size": int(stat.st_size),
                "mtime": mtime,
                "title": meta["title"],
                "year": meta["year"],
                "tmdbid": meta["tmdbid"],
                "imdbid": meta["imdbid"],
                "title_rel": _title_rel_for(child_rel),
                "play_rel": child_rel,
                "season": season,
                "episode": episode,
                "subtitles": subtitles,
            })
        elif suffix in SUB_EXT:
            lang = subtitle_language(child.name)
            items.append({
                "name": child.name,
                "rel": child_rel,
                "parent": rel,
                "is_dir": False,
                "kind": "subtitle",
                "is_media": False,
                "videos": 0,
                "size": int(stat.st_size),
                "mtime": mtime,
                "title": child.stem,
                "year": "",
                "tmdbid": "",
                "imdbid": "",
                "title_rel": _title_rel_for(child_rel),
                "play_rel": "",
                "subtitles": [],
                "lang": lang,
            })

    return {
        "type": canonical,
        "path": rel,
        "parent": parent,
        "breadcrumbs": breadcrumbs,
        "collection": bool(parts) and _is_collection_folder(path),
        "items": items,
    }


def library_folders(kind, rel="", max_depth=8, limit=1200):
    """List every real directory under the library root.

    The move picker used to derive its targets from the media sections, which
    hides plain nested folders.  Walking the tree (without stat-ing videos for
    speed) gives the picker the actual folder structure the user sees.
    """
    root, canonical = library_root(kind)
    rel = str(rel or "").strip("/")
    base = root
    if rel:
        base = root.joinpath(*_rel_parts(rel))
        try:
            resolved = base.resolve()
            root_resolved = root.resolve()
            if resolved != root_resolved and root_resolved not in resolved.parents:
                raise ValueError("path outside library")
        except OSError:
            pass
        if not base.is_dir():
            raise ValueError("not a directory")

    folders = []
    queue = [(base, rel, 0)]
    while queue and len(folders) < limit:
        path, prefix, depth = queue.pop(0)
        if depth >= max_depth:
            continue
        try:
            children = sorted(
                (
                    child for child in path.iterdir()
                    if child.is_dir()
                    and not child.is_symlink()
                    and not child.name.startswith(".")
                ),
                key=lambda item: item.name.lower(),
            )
        except OSError:
            children = []
        for child in children:
            child_rel = ((prefix + "/" + child.name).strip("/")) if prefix else child.name
            folders.append({"name": child.name, "rel": child_rel, "parent": prefix})
            queue.append((child, child_rel, depth + 1))

    folders.sort(key=lambda item: item["rel"].lower())
    return {
        "type": canonical,
        "path": rel,
        "folders": folders,
        "truncated": len(folders) >= limit,
    }


def _identify_target_name(title, year, tmdb_id="", imdb_id=""):
    title = str(title or "").strip()
    title = re.sub(r"(?i)\s*\[(?:tmdb|imdb)id-[^\]]*\]", " ", title)
    title = re.sub(r"(?i)\s*\(\s*(?:19|20)\d{2}\s*\)\s*$", " ", title)
    title = safe_name(title, 160)
    if not title or title == "Unknown":
        raise ValueError("title is required")

    year = re.sub(r"\D", "", str(year or ""))[:4]
    if year and not re.match(r"^(?:19|20)\d{2}$", year):
        year = ""

    name = title + ((" (%s)" % year) if year else "")
    tmdb = re.sub(r"\D", "", str(tmdb_id or ""))
    imdb = re.sub(r"[^A-Za-z0-9]", "", str(imdb_id or ""))
    if tmdb:
        name += " [tmdbid-%s]" % tmdb
    elif imdb:
        name += " [imdbid-%s]" % imdb
    return safe_name(name, 180)


def _update_jobs_metadata(path, target_type, title, year, tmdb_id, imdb_id):
    prefix = str(path)
    media_type = "movie" if target_type == "movies" else "series"
    scope = "movie" if media_type == "movie" else "series"
    with _db_lock, db() as conn:
        rows = conn.execute(
            "SELECT hash, dest FROM jobs WHERE dest IS NOT NULL AND dest != ''"
        ).fetchall()
        for row in rows:
            dest = str(row["dest"])
            if dest != prefix and not dest.startswith(prefix.rstrip("/") + "/"):
                continue
            conn.execute(
                "UPDATE jobs SET title = ?, year = ?, media_type = ?, scope = ?, "
                "tmdb_id = ?, imdb_id = ?, updated_at = ? WHERE hash = ?",
                (
                    title, year, media_type, scope,
                    str(tmdb_id or ""), str(imdb_id or ""),
                    time.time(), row["hash"],
                ),
            )


def _reconcile_title_dir(current, desired):
    """Keep the identified folder name (with [tmdbid-...]) after rename_media.

    rename_media renders its template from title/year only, so it would drop
    the id suffix that _identify_target_name adds.  Move the renamed folder
    back to the requested name and remap job destinations with it.
    """
    current = Path(current)
    desired = Path(desired)
    try:
        if current.resolve() == desired.resolve():
            return current
    except OSError:
        pass
    if not current.exists() or desired.exists():
        return current
    ensure_dir(desired.parent)
    shutil.move(str(current), str(desired))
    _update_dest_prefix(current, desired)
    return desired


def library_identify(kind, name, target_type, title, year, tmdb_id="", imdb_id=""):
    src, _canonical = resolve_library_item(kind, name)
    target_root, target_canonical = library_root(target_type)
    target_name = _identify_target_name(title, year, tmdb_id, imdb_id)
    title_dir = target_root / target_name
    renamed = False
    warning = ""

    if src.is_dir():
        if src.resolve() != title_dir.resolve():
            if title_dir.exists():
                raise ValueError("«%s» уже существует" % title_dir.name)
            ensure_dir(title_dir.parent)
            shutil.move(str(src), str(title_dir))
            _update_dest_prefix(src, title_dir)
    else:
        if target_canonical == "movies":
            ensure_dir(title_dir)
            target = title_dir / (target_name + src.suffix.lower())
            final_dir = title_dir
        else:
            season, episode = parse_episode_path(src.name)
            if not season or season <= 0:
                season = 1
            if not episode or episode <= 0:
                episode = 1
            ensure_dir(title_dir)
            season_dir = ensure_dir(title_dir / ("Season %02d" % season))
            target = season_dir / (
                target_name + (" - S%02dE%02d" % (season, episode)) + src.suffix.lower()
            )
            final_dir = title_dir
        if target.exists():
            try:
                same = target.resolve() == src.resolve()
            except OSError:
                same = False
            if not same:
                raise ValueError("«%s» уже существует" % target.name)
        if not target.exists():
            ensure_dir(target.parent)
            move_file(src, target)
            _move_sidecars(src, target)
            _update_dest_exact(src, target.parent)
        title_dir = final_dir
        renamed = True

    # Metadata must be updated before rename_media: it reads the job title
    # and year to render the template, and the download job still carries the
    # old identification until now.
    _update_jobs_metadata(title_dir, target_canonical, title, year, tmdb_id, imdb_id)

    videos = [video for video in _video_files(title_dir) if not _is_junk_video(video)]
    if not videos:
        # If a folder contains only sample/trailer-looking names, still
        # identify and rename it rather than reporting "video not found".
        videos = _video_files(title_dir)
    if videos:
        rel_name = _rel_to_root(title_dir, target_root)
        try:
            if target_canonical == "movies":
                if len(videos) == 1:
                    video = videos[0]
                    target = title_dir / (target_name + video.suffix.lower())
                    try:
                        same = target.resolve() == video.resolve()
                    except OSError:
                        same = False
                    if not same:
                        if target.exists():
                            raise ValueError("«%s» уже существует" % target.name)
                        ensure_dir(target.parent)
                        move_file(video, target)
                        _move_sidecars(video, target)
                        _cleanup_empty(video.parent, title_dir)
                        renamed = True
                else:
                    result = rename_media(
                        "movies",
                        rel_name,
                        "{title} ({year})/{title} ({year}) - part {part}{ext}",
                        False,
                    )
                    renamed = renamed or bool(result.get("moved"))
                    title_dir = _reconcile_title_dir(
                        result.get("new_path") or title_dir, title_dir
                    )
            else:
                result = rename_media(
                    "series",
                    rel_name,
                    "{title} ({year})/Season {season:02}/"
                    "{title} ({year}) - S{season:02}E{episode:02}{ext}",
                    False,
                )
                renamed = renamed or bool(result.get("moved"))
                title_dir = _reconcile_title_dir(
                    result.get("new_path") or title_dir, title_dir
                )
        except ValueError as exc:
            warning = str(exc)

    _update_jobs_metadata(title_dir, target_canonical, title, year, tmdb_id, imdb_id)
    _invalidate_find_cache()
    return {
        "type": target_canonical,
        "name": _rel_to_root(title_dir, target_root),
        "path": str(title_dir),
        "renamed": renamed,
        "warning": warning,
        "title": title,
        "year": year,
    }


# --------------------------------------------------------------------------
# direct local playback
# --------------------------------------------------------------------------

def _season_episodes_for(path, root):
    """Group the video files under *path* into local seasons.

    Used by the native Lampa episode screen: it needs the same season and
    episode numbers Lampa derives from a torrent, plus the real file that
    belongs to each of them.  Episode titles come from a " - Title" suffix in
    the file name; otherwise the client merges TMDB metadata by number.
    """
    videos = []
    for video in _video_files(path):
        try:
            stat = video.stat()
        except OSError:
            continue
        rel = _rel_to_root(video, root)
        season, episode = parse_episode_path(rel)
        if season is None:
            for parent in video.parents:
                if parent == root or root not in parent.parents:
                    break
                match = re.search(r"(?i)^(?:season|сезон|s)\s*(\d{1,2})\b", parent.name)
                if match:
                    season = int(match.group(1))
                    break
        if season is None:
            season = 1
        videos.append({
            "video": video,
            "rel": rel,
            "season": int(season),
            "episode": int(episode) if episode is not None else None,
            "size": stat.st_size,
            "mtime": int(stat.st_mtime),
        })

    by_season = {}
    for item in videos:
        by_season.setdefault(item["season"], []).append(item)

    seasons = {}
    total = 0
    for number in sorted(by_season):
        entries = sorted(
            by_season[number],
            key=lambda item: (item["episode"] is None, item["episode"] or 0, item["rel"]),
        )
        # One file per episode: keep the largest when a folder has duplicates
        # (for example an old AVI next to a new MKV).
        chosen = {}
        for item in entries:
            episode = item["episode"]
            if episode is None:
                episode = 1
                while episode in chosen:
                    episode += 1
                item["episode"] = episode
            current = chosen.get(episode)
            if current is None or item["size"] > current["size"]:
                chosen[episode] = item
        episodes = []
        folder_children = None
        for episode in sorted(chosen):
            item = chosen[episode]
            video = item["video"]
            try:
                if folder_children is None:
                    folder_children = sorted(
                        video.parent.iterdir(), key=lambda child: child.name.lower()
                    )
                sidecars = []
                for child in folder_children:
                    if not child.is_file() or child.suffix.lower() not in SUB_EXT:
                        continue
                    if not same_episode_name(video.name, child.name):
                        continue
                    lang = subtitle_language(child.name)
                    sidecars.append({
                        "name": child.name,
                        "rel": _rel_to_root(child, root),
                        "lang": lang,
                        "label": ((lang.upper() + " · ") if lang else "") + child.name,
                    })
            except OSError:
                sidecars = []
            name = _episode_title(video.name)
            if not name:
                name = clean_title(video.stem)
            if not name or re.fullmatch(r"(?i)(?:episode|серия|эпизод)\s*\d*", name):
                name = "Серия %d" % episode
            episodes.append({
                "season_number": number,
                "episode_number": episode,
                "name": name,
                "overview": "",
                "still_path": "",
                "air_date": "",
                "runtime": 0,
                "episode_type": "",
                "_local": {
                    "rel": item["rel"],
                    "play_rel": item["rel"],
                    "subtitles": sidecars,
                    "size": item["size"],
                    "mtime": item["mtime"],
                },
            })
        total += len(episodes)
        seasons[str(number)] = {
            "season_number": number,
            "name": "Сезон %d" % number,
            "overview": "",
            "air_date": "",
            "poster_path": "",
            "episode_count": len(episodes),
            "episodes": episodes,
            "episodes_original": episodes,
        }
    return seasons, total


def library_seasons(kind, rel=""):
    root, canonical = library_root(kind)
    rel = str(rel or "").strip("/")
    if rel:
        path = root.joinpath(*_rel_parts(rel))
        try:
            resolved = path.resolve()
            root_resolved = root.resolve()
            if resolved != root_resolved and root_resolved not in resolved.parents:
                raise ValueError("path outside library")
        except OSError:
            pass
        if not path.exists():
            raise ValueError("not found")
        if path.is_file():
            path = path.parent
    else:
        path = root
    if not path.is_dir():
        raise ValueError("not a directory")
    seasons, total = _season_episodes_for(path, root)
    title = _media_meta(path, canonical, _video_files(path)[:1]).get("title") or path.name
    return {
        "ok": True,
        "type": canonical,
        "title": title,
        "seasons": seasons,
        "number_of_seasons": max([int(key) for key in seasons] or [0]),
        "number_of_episodes": total,
    }


def library_subtitles(kind, name):
    root, _canonical = library_root(kind)
    path, _canonical = resolve_library_item(kind, name)
    folder = path if path.is_dir() else path.parent
    try:
        children = sorted(folder.iterdir(), key=lambda item: item.name.lower())
    except OSError:
        children = []
    if path.is_file():
        # A season folder contains every episode's sidecar subtitles.  Keep
        # only the ones that belong to the requested episode; fall back to the
        # whole folder when the names do not carry an episode marker.
        matching = [
            child for child in children
            if child.is_file() and child.suffix.lower() in SUB_EXT
            and same_episode_name(path.name, child.name)
        ]
        if matching:
            children = matching
    items = []
    for child in children:
        if not child.is_file() or child.suffix.lower() not in SUB_EXT:
            continue
        lang = subtitle_language(child.name)
        items.append({
            "name": child.name,
            "rel": _rel_to_root(child, root),
            "lang": lang,
            "label": ((lang.upper() + " · ") if lang else "") + child.name,
        })
    return {"items": items}


def library_attach_subtitle(kind, name, subtitle, lang=""):
    root, canonical = library_root(kind)
    video, _canonical = resolve_library_item(kind, name)
    subtitle_path, _canonical = resolve_library_item(kind, subtitle)
    if not video.is_file() or video.suffix.lower() not in VIDEO_EXT:
        raise ValueError("video is required")
    if not subtitle_path.is_file() or subtitle_path.suffix.lower() not in SUB_EXT:
        raise ValueError("subtitle is required")

    lang = re.sub(r"[^a-z]", "", str(lang or "").lower())[:8]
    if not lang:
        lang = subtitle_language(subtitle_path.name)
    target = video.with_name(
        video.stem + (("." + lang) if lang else "") + subtitle_path.suffix.lower()
    )
    try:
        same = target.resolve() == subtitle_path.resolve()
    except OSError:
        same = False
    if not same:
        if target.exists():
            target = unique_path(target)
        ensure_dir(target.parent)
        target = move_file(subtitle_path, target)
    return {
        "type": canonical,
        "name": _rel_to_root(target, root),
        "path": str(target),
        "lang": lang,
    }


STREAM_TYPES = {
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".mkv": "video/x-matroska",
    ".webm": "video/webm",
    ".avi": "video/x-msvideo",
    ".mov": "video/quicktime",
    ".ts": "video/mp2t",
    ".m2ts": "video/mp2t",
    ".wmv": "video/x-ms-wmv",
    ".mpg": "video/mpeg",
    ".mpeg": "video/mpeg",
    ".flv": "video/x-flv",
    ".srt": "application/x-subrip; charset=utf-8",
    ".vtt": "text/vtt; charset=utf-8",
    ".ass": "text/plain; charset=utf-8",
    ".ssa": "text/plain; charset=utf-8",
    ".sub": "text/plain; charset=utf-8",
    ".idx": "text/plain; charset=utf-8",
    ".sup": "application/octet-stream",
}


# --------------------------------------------------------------------------
# compatible playback (HLS transcoding for 4K HEVC/HDR files)
#
# Browsers cannot decode most 4K HEVC/HDR files.  The box has no GPU, so a
# full real-time software transcode is not always possible either.  We write
# an EVENT HLS playlist while ffmpeg transcodes the file, which lets the
# player start after the first few segments and keeps the already transcoded
# segments on disk for instant replays.
# --------------------------------------------------------------------------

TRANSCODE_DIR = Path(os.environ.get("MEDIA_TRANSCODE_DIR", str(BASE / "cache" / "transcode")))
# Extracted subtitle tracks are tiny, but producing one means scanning the
# whole source file.  Keep them outside the HLS cache: the transcode GC must
# not throw away a track that took minutes to extract together with an old
# playback session.
SUBTITLE_DIR = Path(os.environ.get("MEDIA_SUBTITLE_DIR", str(BASE / "cache" / "subtitles")))
TRANSCODE_WIDTH = int(os.environ.get("MEDIA_TRANSCODE_WIDTH", "1920"))
TRANSCODE_CRF = int(os.environ.get("MEDIA_TRANSCODE_CRF", "24"))
TRANSCODE_SEGMENT = int(os.environ.get("MEDIA_TRANSCODE_SEGMENT", "4"))
TRANSCODE_CACHE_GB = float(os.environ.get("MEDIA_TRANSCODE_CACHE_GB", "12"))
TRANSCODE_MIN_FREE_GB = float(os.environ.get("MEDIA_TRANSCODE_MIN_FREE_GB", "1.5"))
# A copy-mode window can be tens of megabytes per second, so it is kept short
# and restarted seamlessly by the player when it reaches the end.
HLS_COPY_WINDOW = float(os.environ.get("MEDIA_HLS_COPY_WINDOW", "600"))
HLS_ENCODE_WINDOW = float(os.environ.get("MEDIA_HLS_ENCODE_WINDOW", "1800"))
# The native Lampa player uses a full-duration VOD playlist.  Fragments are
# produced on demand in short jobs: a seek can start a fresh job at the target
# instead of waiting for a single sequential transcode to reach it.
VOD_JOB_SEGMENTS = int(os.environ.get("MEDIA_HLS_VOD_JOB_SEGMENTS", "30"))
VOD_JOB_AHEAD = int(os.environ.get("MEDIA_HLS_VOD_JOB_AHEAD", "8"))
FFMPEG = os.environ.get("MEDIA_FFMPEG", "/usr/bin/ffmpeg")
FFPROBE = os.environ.get("MEDIA_FFPROBE", "/usr/bin/ffprobe")
# Optional: mkvmerge/mkvextract read Matroska subtitle tracks about twice as
# fast as a full ffmpeg demux.  They are used only when present; ffmpeg stays
# the fallback for every other container.
MKVEXTRACT = shutil.which("mkvextract")
MKVMERGE = shutil.which("mkvmerge")
PLAYER_HTML = Path(
    os.environ.get("MEDIA_PLAYER_HTML", str(Path(__file__).resolve().parent / "player.html"))
)
HLSJS_PATH = Path(
    os.environ.get(
        "MEDIA_HLSJS",
        str(BASE / "lampa" / "html" / "vender" / "hls" / "hls.js"),
    )
)
DIRECT_CONTAINERS = {".mp4", ".m4v", ".webm"}
DIRECT_VIDEO_CODECS = {"h264", "vp8", "vp9", "av1"}
DIRECT_AUDIO_CODECS = {"aac", "mp3", "opus", "vorbis"}
HDR_TRANSFERS = {"smpte2084", "arib-std-b67"}

_probe_cache = {}
_probe_lock = threading.Lock()
_probe_cache_path = BASE / "api" / "probe-cache.json"
_probe_cache_loaded = False
_warm_running = False
_warm_lock = threading.Lock()
_hls_jobs = {}
_hls_stopped = set()
_hls_lock = threading.Lock()


def _file_stamp(path):
    try:
        stat = Path(path).stat()
    except OSError:
        return (0, 0)
    return (stat.st_size, int(stat.st_mtime))


def _load_probe_cache():
    global _probe_cache_loaded
    if _probe_cache_loaded:
        return
    with _probe_lock:
        if _probe_cache_loaded:
            return
        _probe_cache_loaded = True
        try:
            raw = json.loads(_probe_cache_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return
        if not isinstance(raw, dict):
            return
        for key, info in raw.items():
            if isinstance(info, dict) and info.get("ok"):
                _probe_cache[key] = info


def _remember_probe(cache_key, info):
    with _probe_lock:
        _probe_cache[cache_key] = info
        if len(_probe_cache) > 5000:
            for stale in list(_probe_cache)[: len(_probe_cache) - 4000]:
                _probe_cache.pop(stale, None)
        snapshot = dict(_probe_cache)
    try:
        _probe_cache_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = _probe_cache_path.parent / (_probe_cache_path.name + ".tmp")
        tmp.write_text(json.dumps(snapshot, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, _probe_cache_path)
    except OSError as exc:
        log.debug("probe cache save failed: %s", exc)


def warm_probes(paths, limit=16):
    """Probe a few files in the background so the next play is instant.

    Opening a series means the user is about to play one of its episodes.
    Probing a bounded slice of them while they browse turns a cold, slow
    ffprobe into a cache hit at playback time.
    """
    _load_probe_cache()
    targets = []
    seen = set()
    for path in paths:
        try:
            path = Path(path)
            size, mtime = _file_stamp(path)
        except Exception:
            continue
        key = "%s|%d|%d" % (str(path), size, mtime)
        if key in seen:
            continue
        seen.add(key)
        with _probe_lock:
            if key in _probe_cache:
                continue
        targets.append(path)
        if len(targets) >= limit:
            break
    if not targets:
        return
    global _warm_running
    with _warm_lock:
        if _warm_running:
            return
        _warm_running = True

    def run():
        global _warm_running
        try:
            for target in targets:
                try:
                    probe_media(target)
                except Exception:
                    pass
                time.sleep(0.2)
        finally:
            with _warm_lock:
                _warm_running = False

    threading.Thread(target=run, name="probe-warm", daemon=True).start()


def _clock_seconds(value):
    """Parse ffmpeg's ``HH:MM:SS.fraction`` clock strings into seconds."""
    text = str(value or "").strip()
    if not text:
        return 0.0
    try:
        return float(text)
    except ValueError:
        pass
    parts = text.split(":")
    if len(parts) < 2:
        return 0.0
    try:
        seconds = 0.0
        for part in parts:
            seconds = seconds * 60.0 + float(part)
        return seconds
    except ValueError:
        return 0.0


def _stream_duration(stream):
    """Best-effort duration for one stream.

    Matroska writers often omit the numeric ``duration`` field and store the
    length only in the ``DURATION`` tag (``00:00:10.334000000``).  Without
    this fallback a muxed file looked audio-length even when its video track
    ended much earlier, and the VOD playlist advertised fragments that did
    not exist.
    """
    try:
        value = float(stream.get("duration") or 0.0)
    except (TypeError, ValueError):
        value = 0.0
    if value > 0:
        return value
    tags = stream.get("tags") or {}
    for name in ("DURATION", "duration", "DURATION-ENG"):
        parsed = _clock_seconds(tags.get(name))
        if parsed > 0:
            return parsed
    return 0.0


def _last_video_end(path, hint):
    """Return the end timestamp of the last video packet near *hint*.

    Some containers carry no usable per-stream duration.  The container length
    can then include an audio or subtitle tail with no video, and the final
    VOD fragment would start after the last frame.  Reading packets does not
    decode video, so even the wide fallback stays cheap.
    """
    if not os.path.exists(FFPROBE):
        return 0.0
    try:
        hint = float(hint or 0.0)
    except (TypeError, ValueError):
        hint = 0.0
    if hint <= 0:
        return 0.0
    spans = [30.0, 300.0]
    if hint > 300.0:
        # A container can carry a very long audio tail.  As a last resort scan
        # from the start of the file; this only runs when no per-stream
        # duration exists, and reading packets does not decode video.
        spans.append(None)
    for span in spans:
        start = 0.0 if span is None else max(0.0, hint - span)
        end = hint + 1.0
        try:
            proc = subprocess.run(
                [FFPROBE, "-v", "error", "-select_streams", "v:0",
                 "-read_intervals", "%.3f%%%.3f" % (start, end),
                 "-show_entries", "packet=pts_time,duration_time",
                 "-of", "csv=p=0", str(path)],
                capture_output=True, text=True, timeout=15,
            )
        except Exception:
            continue
        latest = 0.0
        for line in (proc.stdout or "").splitlines():
            parts = line.strip().split(",")
            try:
                pts = float(parts[0])
            except (ValueError, IndexError):
                continue
            duration = 0.0
            if len(parts) > 1:
                try:
                    duration = float(parts[1])
                except ValueError:
                    duration = 0.0
            latest = max(latest, pts + max(0.0, duration))
        if latest > 0:
            return latest
    return 0.0


def probe_media(path):
    """Return the streams that matter for browser playback."""
    path = Path(path)
    size, mtime = _file_stamp(path)
    # ``p5`` also lists forced tracks.  They are kept out of automatic
    # selection (a forced track only translates signs/foreign dialogue), but
    # a file that has nothing else must still offer them in the menu.
    cache_key = "%s|%d|%d|p6" % (str(path), size, mtime)
    _load_probe_cache()
    with _probe_lock:
        cached = _probe_cache.get(cache_key)
    if cached is not None:
        return cached

    info = {"ok": False, "video": None, "audio": [], "subtitles": [], "duration": 0.0}
    if not os.path.exists(FFPROBE):
        info["error"] = "ffprobe missing"
        return info

    try:
        # -analyzeduration 0 keeps ffprobe to the container header.  The
        # default (5 s of content) makes it read megabytes from a cold,
        # heavily loaded disk, which used to exceed the client timeout and
        # abort local playback with a misleading "HTTP 0".
        proc = subprocess.run(
            [FFPROBE, "-v", "error", "-analyzeduration", "0",
             "-print_format", "json", "-show_streams", "-show_format",
             str(path)],
            capture_output=True, text=True, timeout=55,
        )
        data = json.loads(proc.stdout or "{}")
    except Exception as exc:
        info["error"] = str(exc)[:200]
        return info

    streams = data.get("streams") or []
    videos = [
        stream for stream in streams
        if stream.get("codec_type") == "video"
        and not (stream.get("disposition") or {}).get("attached_pic")
    ]
    audios = [stream for stream in streams if stream.get("codec_type") == "audio"]
    if videos:
        video = videos[0]
        pix_fmt = str(video.get("pix_fmt") or "").lower()
        try:
            bit_depth = int(video.get("bits_per_raw_sample") or 0)
        except (TypeError, ValueError):
            bit_depth = 0
        if not bit_depth:
            bit_depth = 10 if "10" in pix_fmt else (12 if "12" in pix_fmt else 8)
        try:
            video_duration = _stream_duration(video)
        except (TypeError, ValueError):
            video_duration = 0.0
        info["video"] = {
            "index": video.get("index"),
            "codec": str(video.get("codec_name") or "").lower(),
            "width": int(video.get("width") or 0),
            "height": int(video.get("height") or 0),
            "pix_fmt": pix_fmt,
            "color_transfer": str(video.get("color_transfer") or "").lower(),
            "color_primaries": str(video.get("color_primaries") or "").lower(),
            "bit_depth": bit_depth,
            "duration": video_duration,
        }
    info["audio"] = [
        {
            "index": audio.get("index"),
            "codec": str(audio.get("codec_name") or "").lower(),
            "channels": int(audio.get("channels") or 0),
            "language": str((audio.get("tags") or {}).get("language") or "").lower(),
            "title": (
                (audio.get("tags") or {}).get("title")
                or (audio.get("tags") or {}).get("handler_name")
                or (audio.get("tags") or {}).get("name")
                or ""
            ),
        }
        for audio in audios
    ]
    info["subtitles"] = []
    for subtitle in streams:
        if subtitle.get("codec_type") != "subtitle":
            continue
        title = (subtitle.get("tags") or {}).get("title") or ""
        forced = bool((subtitle.get("disposition") or {}).get("forced"))
        # Many remuxes describe a signs-only track only in its title and
        # leave the Matroska forced flag unset.  Treat it as forced so the
        # auto-picker does not choose it for a Russian dub.
        if not forced and re.search(r"(?i)\b(?:forced|signs?|надпис\w*)\b", title):
            forced = True
        info["subtitles"].append({
            "index": subtitle.get("index"),
            "codec": str(subtitle.get("codec_name") or "").lower(),
            "language": str((subtitle.get("tags") or {}).get("language") or "").lower(),
            "title": title,
            "forced": forced,
        })
    try:
        info["duration"] = float((data.get("format") or {}).get("duration") or 0)
    except (TypeError, ValueError):
        info["duration"] = 0.0
    video = info.get("video")
    if video and float(video.get("duration") or 0) <= 0 and info["duration"] > 0:
        # Cache the real video end so switching audio or quality does not run
        # the tail probe again for the same file.
        video["duration"] = _last_video_end(path, info["duration"])
    info["ok"] = bool(info["video"])
    if info["ok"]:
        # Only remember successful probes.  Caching a transient failure used
        # to make the file look like "direct play" for the rest of the
        # process lifetime, so a slow disk permanently broke playback.
        _remember_probe(cache_key, info)
    return info


def media_compatibility(path):
    """Say whether a browser can play the file as-is, and why not."""
    info = probe_media(path)
    result = {
        "ok": True,
        "compatible": True,
        "transcode_available": bool(os.path.exists(FFMPEG) and os.path.exists(FFPROBE)),
        "transcode_width": TRANSCODE_WIDTH,
        "reasons": [],
        "video": info.get("video"),
        "audio": info.get("audio") or [],
        "subtitles": info.get("subtitles") or [],
        "duration": info.get("duration") or 0.0,
    }
    if not info.get("ok"):
        # Without a probe we cannot confirm direct play.  MKV/HEVC would fail
        # in the browser, so ask for the HLS encode instead of guessing.
        result["reasons"].append("probe-failed")
        result["compatible"] = False
        return result

    video = info["video"]
    suffix = Path(path).suffix.lower()
    reasons = result["reasons"]
    if suffix not in DIRECT_CONTAINERS:
        reasons.append("container")
    if video["codec"] not in DIRECT_VIDEO_CODECS:
        reasons.append("video-codec")
    if video["pix_fmt"] not in ("yuv420p", "yuvj420p"):
        reasons.append("pixel-format")
    # Large 4K/8K files are not rejected here on purpose.  If the container,
    # codec and pixel format are browser-friendly, the client can decode the
    # original file and the TV/monitor gets the full resolution.  Forcing a
    # transcode only because width > 1920 used to cap every 4K film at 720p.
    if video["color_transfer"] in HDR_TRANSFERS or video["color_primaries"] == "bt2020":
        reasons.append("hdr")
    for audio in info.get("audio") or []:
        if audio["codec"] not in DIRECT_AUDIO_CODECS:
            reasons.append("audio-codec")
            break
    result["compatible"] = not reasons
    return result


def _pick_audio_index(info):
    """Prefer the Russian dub, then an untagged track, then the first one."""
    audio = info.get("audio") or []
    if not audio:
        return None
    for track in audio:
        if track.get("language") in ("rus", "ru"):
            return track.get("index")
    for track in audio:
        if track.get("language") in ("", "und"):
            return track.get("index")
    return audio[0].get("index")


def _encode_settings(width):
    """Pick x264 settings for an output width.

    Low-resolution sources are cheap to encode, so use a slower preset and a
    lower CRF: re-encoding a 400p AVI with ultrafast CRF 24 visibly softens it.
    Big frames keep the fast preset because the host has no GPU.
    """
    width = int(width or TRANSCODE_WIDTH)
    if width <= 900:
        return "veryfast", min(TRANSCODE_CRF, 20)
    if width <= 1280:
        return "veryfast", min(TRANSCODE_CRF, 22)
    return "ultrafast", TRANSCODE_CRF


def _hls_profile(width=None):
    width = int(width or TRANSCODE_WIDTH)
    preset, crf = _encode_settings(width)
    return "h264-%d-%s-crf%d-aac" % (width, preset, crf)


def _copy_profile():
    return "copy-aac"


def _mode_profile(mode):
    return _copy_profile() if mode == "copy" else _hls_profile()


COPY_VIDEO_CODECS = {"h264", "hevc", "av1", "vp9"}


def _copy_possible(info):
    video = info.get("video") or {}
    return bool(info.get("ok")) and video.get("codec") in COPY_VIDEO_CODECS


def _query_int(query, name):
    value = (query.get(name) or [""])[0]
    if value in ("", None):
        return None
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return None


def _query_float(query, name, default=0.0):
    value = (query.get(name) or [""])[0]
    if value in ("", None):
        return default
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def _query_mode(query):
    value = (query.get("copy") or ["0"])[0]
    return "copy" if str(value).lower() in ("1", "true", "yes", "on") else "encode"


def hls_key(path, audio_index=None, mode="encode", start=0.0, vod=False, width=None):
    size, mtime = _file_stamp(path)
    profile = _copy_profile() if mode == "copy" else _hls_profile(width)
    raw = "%s|%d|%d|%s|%s|%s|%.3f|%s|v3" % (
        Path(path).resolve(),
        size,
        mtime,
        profile,
        audio_index,
        TRANSCODE_SEGMENT,
        float(start or 0.0),
        "vod" if vod else "window",
    )
    return hashlib.sha1(raw.encode("utf-8", "replace")).hexdigest()[:20]


def _hls_dir(key):
    return TRANSCODE_DIR / key


def _playlist_done(text):
    return "#EXT-X-ENDLIST" in (text or "")


def _transcode_gc(keep_key=None):
    """Drop the oldest cached transcodes when the cache or disk is full."""
    try:
        TRANSCODE_DIR.mkdir(parents=True, exist_ok=True)
    except OSError:
        return
    entries = []
    try:
        for directory in TRANSCODE_DIR.iterdir():
            if not directory.is_dir():
                continue
            size = 0
            latest = 0.0
            try:
                for item in directory.iterdir():
                    if not item.is_file():
                        continue
                    stat = item.stat()
                    size += stat.st_size
                    latest = max(latest, stat.st_mtime)
            except OSError:
                pass
            entries.append((latest, size, directory))
    except OSError:
        return

    total = sum(size for _latest, size, _dir in entries)
    cap = TRANSCODE_CACHE_GB * (1024 ** 3)
    try:
        free = shutil.disk_usage(TRANSCODE_DIR).free
    except OSError:
        free = 0
    min_free = TRANSCODE_MIN_FREE_GB * (1024 ** 3)
    for _latest, size, directory in sorted(entries, key=lambda entry: entry[0]):
        if total <= cap and free >= min_free:
            break
        if keep_key and directory.name == keep_key:
            continue
        job = _hls_jobs.get(directory.name)
        if job and job.get("proc") and job["proc"].poll() is None:
            continue
        try:
            shutil.rmtree(directory)
            total -= size
            free += size
            log.info("transcode cache: removed %s (%.1f MB)", directory.name, size / (1024 ** 2))
        except OSError:
            pass


_keyframe_cache = {}
_keyframe_lock = threading.Lock()


def _keyframe_before(path, moment):
    """Return the last video keyframe at or before *moment* (seconds).

    Copy mode can only start on a keyframe.  Without this adjustment the
    player's virtual timeline would be off by one GOP (up to ~10 s on some
    remuxes), so every seek would land on the wrong frame.
    """
    path = Path(path)
    try:
        moment = max(0.0, float(moment))
    except (TypeError, ValueError):
        moment = 0.0
    if moment <= 0.05:
        return 0.0
    size, mtime = _file_stamp(path)
    bucket = int(moment // 30)
    cache_key = (str(path), size, mtime, bucket)
    with _keyframe_lock:
        cached = _keyframe_cache.get(cache_key)
    if cached is not None:
        before = [value for value in cached if value <= moment + 0.001]
        if before:
            return max(before)
    window = 32.0
    start = max(0.0, moment - window)
    command = [
        FFPROBE, "-v", "error", "-select_streams", "v:0",
        "-read_intervals", "%f%%+%f" % (start, window),
        "-show_entries", "packet=pts_time,flags", "-of", "csv=p=0", str(path),
    ]
    values = []
    try:
        proc = subprocess.run(command, capture_output=True, text=True, timeout=25)
        for line in (proc.stdout or "").splitlines():
            parts = line.split(",")
            if len(parts) < 2 or "K" not in parts[1]:
                continue
            try:
                value = float(parts[0])
            except ValueError:
                continue
            if value >= 0:
                values.append(value)
    except Exception as exc:
        log.debug("keyframe probe failed for %s: %s", path, exc)
    with _keyframe_lock:
        if len(_keyframe_cache) > 512:
            _keyframe_cache.clear()
        _keyframe_cache[cache_key] = sorted(set(values))
    before = [value for value in values if value <= moment + 0.001]
    return max(before) if before else 0.0


def _hls_meta(path, info=None, audio_index=None, mode="encode", start=0.0, width=None):
    """Build (but do not start) the description of one transcode session."""
    path = _absolute_path(path, path)
    info = info or probe_media(path)
    try:
        duration = float(info.get("duration") or 0.0)
    except (TypeError, ValueError):
        duration = 0.0
    if audio_index is None:
        audio_index = _pick_audio_index(info)
    try:
        start = float(start or 0.0)
    except (TypeError, ValueError):
        start = 0.0
    if start < 0:
        start = 0.0
    if duration > 0:
        start = min(start, max(0.0, duration - 1.0))
    if mode == "copy" and not _copy_possible(info):
        mode = "encode"
    segment = max(1, int(TRANSCODE_SEGMENT))
    if mode == "copy":
        base = _keyframe_before(path, start)
    else:
        base = math.floor(start / segment) * segment
    base = max(0.0, float(base))
    video = info.get("video") or {}
    source_width = int(video.get("width") or 0)
    target = int(width or TRANSCODE_WIDTH)
    width = min(target, source_width) if source_width else target
    width -= width % 2
    width = max(160, width)
    window = HLS_COPY_WINDOW if mode == "copy" else HLS_ENCODE_WINDOW
    if duration > 0:
        window = min(window, max(10.0, duration - base))
    window = max(10.0, float(window))
    preset, crf = _encode_settings(width)
    meta = {
        "key": "",
        "source": str(path),
        "width": width,
        "preset": preset,
        "crf": crf,
        "duration": duration,
        "segment": segment,
        "audio_index": audio_index,
        "mode": mode,
        "start": round(base, 3),
        "window": round(window, 3),
        "started": time.time(),
        "video": video,
        "audio": info.get("audio") or [],
    }
    meta["key"] = hls_key(path, audio_index, mode, base, width=width)
    return meta


def _mark_ready_segments(directory, playlist):
    """Create .ready markers for fragments ffmpeg has finished writing.

    ffmpeg appends a fragment to its playlist only after the last byte is
    written, so the playlist is the readiness signal.  Markers survive the
    next job, which lets cached fragments be reused after a seek.
    """
    directory = Path(directory)
    try:
        text = Path(playlist).read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return
    for line in text.splitlines():
        value = line.strip()
        if not value or value.startswith("#"):
            continue
        name = os.path.basename(value)
        segment = directory / name
        try:
            if segment.is_file() and segment.stat().st_size > 1024:
                marker = directory / (name + ".ready")
                if not marker.is_file():
                    marker.write_text("1", encoding="utf-8")
        except OSError:
            pass


def _watch_hls_job(key, proc, directory, playlist=None):
    """Write a completion marker only when ffmpeg exits cleanly.

    A killed job can still leave an ENDLIST and a half-written last fragment,
    so the playlist alone is not proof that the cached window is usable.
    VOD jobs produce several short windows in one session directory, so they
    mark every finished fragment instead of a whole-session done marker.
    """
    vod = bool(playlist)
    while True:
        try:
            code = proc.poll()
        except Exception:
            code = -1
        if vod:
            _mark_ready_segments(directory, playlist)
        if code is not None:
            break
        time.sleep(0.4)
    stopped = False
    try:
        stopped = proc.pid in _hls_stopped
        _hls_stopped.discard(proc.pid)
    except Exception:
        pass
    if vod:
        _mark_ready_segments(directory, playlist)
        if stopped:
            log.info("transcode: %s window stopped", key)
        else:
            log.info("transcode: %s window finished with code %s", key, code)
        return
    try:
        if code == 0:
            (Path(directory) / "done").write_text("%.3f" % time.time(), encoding="utf-8")
    except OSError:
        pass
    if stopped:
        log.info("transcode: %s stopped", key)
    else:
        log.info("transcode: %s finished with code %s", key, code)


def _hls_complete(key, text=None, produced=None):
    directory = _hls_dir(key)
    if not (directory / "done").is_file():
        return False
    if text is None or produced is None:
        text, produced = _hls_produced(key)
    if not _playlist_done(text) or not produced:
        return False
    try:
        return (directory / produced[-1][1]).stat().st_size > 1024
    except OSError:
        return False


def _start_hls_job(path, key, meta):
    path = _absolute_path(path, path)
    directory = _hls_dir(key)
    directory.mkdir(parents=True, exist_ok=True)
    for pattern in ("seg_*.m4s", "seg_*.ts"):
        for old in directory.glob(pattern):
            try:
                old.unlink()
            except OSError:
                pass
    for name in ("index.m3u8", "ffmpeg.log", "init.mp4", "done"):
        try:
            (directory / name).unlink()
        except OSError:
            pass

    mode = meta.get("mode") or "encode"
    audio_index = meta.get("audio_index")
    start = float(meta.get("start") or 0.0)
    segment = int(meta.get("segment") or TRANSCODE_SEGMENT)
    video = meta.get("video") or {}

    command = [FFMPEG, "-hide_banner", "-loglevel", "warning", "-y"]
    if start > 0.01:
        command += ["-ss", "%.3f" % start]
        if mode == "copy":
            # Copy mode can only begin on a keyframe.  The start position was
            # already snapped to one, so no accurate seek is needed.
            command += ["-noaccurate_seek"]
    if mode != "copy":
        heavy = bool(video) and (
            int(video.get("width") or 0) >= 2000
            or int(video.get("bit_depth") or 8) > 8
        )
        if heavy:
            # Skipping the HEVC deblocking filter buys roughly 10% on this CPU.
            # The output is downscaled, so the artefacts are not noticeable.
            command += ["-skip_loop_filter", "all", "-flags2", "+fast"]
    command += ["-i", str(path), "-map", "0:v:0"]
    if audio_index is not None:
        command += ["-map", "0:%d" % int(audio_index)]

    if mode == "copy":
        command += ["-c:v", "copy"]
        if (video.get("codec") or "") == "hevc":
            # Chrome's HEVC decoder wants the Apple-style tag.
            command += ["-tag:v", "hvc1"]
        command += ["-c:a", "aac", "-ac", "2", "-b:a", "160k"]
    else:
        keyframe = max(24, segment * 24)
        command += [
            "-vf", "scale=%d:-2:flags=fast_bilinear,format=yuv420p"
            % int(meta.get("width") or TRANSCODE_WIDTH),
            "-c:v", "libx264",
            "-preset", str(meta.get("preset") or "ultrafast"),
            "-crf", str(meta.get("crf") or TRANSCODE_CRF),
            "-g", str(keyframe), "-keyint_min", str(keyframe),
            "-sc_threshold", "0",
            "-force_key_frames", "expr:gte(t,n_forced*%d)" % segment,
            "-c:a", "aac", "-ac", "2", "-b:a", "160k",
        ]

    window = float(meta.get("window") or 0)
    if window > 0:
        command += ["-t", "%.3f" % window]

    command += [
        "-avoid_negative_ts", "make_zero",
        "-f", "hls", "-hls_time", str(segment), "-hls_list_size", "0",
        "-hls_playlist_type", "event",
        "-hls_segment_type", "fmp4",
        "-hls_fmp4_init_filename", "init.mp4",
        "-hls_segment_filename", str(directory / "seg_%05d.m4s"),
        str(directory / "index.m3u8"),
    ]

    try:
        _write_hls_meta(directory, meta)
    except OSError:
        pass

    log_file = open(directory / "ffmpeg.log", "ab")
    log.info(
        "transcode: starting %s -> %s (%s, start=%.2f, audio=%s)",
        path.name, key, mode, start, audio_index,
    )
    proc = subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=log_file,
        stderr=log_file,
        start_new_session=True,
        cwd=str(directory),
    )
    _hls_jobs[key] = {
        "proc": proc,
        "log": log_file,
        "started": time.time(),
        "path": str(path),
        "meta": meta,
    }
    threading.Thread(
        target=_watch_hls_job,
        args=(key, proc, directory),
        daemon=True,
        name="hls-watch",
    ).start()
    return key


def _hls_vod_meta(path, info=None, audio_index=None, width=None):
    """Describe a full-duration on-demand session for Lampa's own player."""
    path = _absolute_path(path, path)
    info = info or probe_media(path)
    try:
        duration = float(info.get("duration") or 0.0)
    except (TypeError, ValueError):
        duration = 0.0
    video = info.get("video") or {}
    # Container duration is the longest stream.  A few remuxes carry an audio
    # or subtitle track that runs past the video; using the container length
    # then made the playlist advertise a fragment after the last video frame,
    # so the final fragment 404'd and hls.js raised fragLoadError at the end.
    # Prefer the video duration even for a small difference: a 0.4 s overshoot
    # is enough to put the last segment boundary exactly at EOF.
    try:
        video_duration = float(video.get("duration") or 0.0)
    except (TypeError, ValueError):
        video_duration = 0.0
    if video_duration <= 0:
        # No usable per-stream duration: read the last video packets instead
        # of trusting a container length that may include a long audio tail.
        video_duration = _last_video_end(path, duration)
        if video_duration > 0:
            video["duration"] = video_duration
    if video_duration > 0 and (duration <= 0 or duration - video_duration > 0.05):
        duration = video_duration
    if audio_index is None:
        audio_index = _pick_audio_index(info)
    segment = max(1, int(TRANSCODE_SEGMENT))
    source_width = int(video.get("width") or 0)
    target = int(width or TRANSCODE_WIDTH)
    width = min(target, source_width) if source_width else target
    width -= width % 2
    width = max(160, width)
    preset, crf = _encode_settings(width)
    meta = {
        "key": "",
        "source": str(path),
        "width": width,
        "preset": preset,
        "crf": crf,
        "duration": duration,
        "segment": segment,
        "audio_index": audio_index,
        "mode": "encode",
        "start": 0.0,
        "window": duration,
        "started": time.time(),
        "video": video,
        "audio": info.get("audio") or [],
        "subtitles": info.get("subtitles") or [],
        "vod": True,
    }
    meta["key"] = hls_key(path, audio_index, "encode", 0.0, vod=True, width=width)
    return meta


def _vod_segment_name(index):
    return "seg_%05d.m4s" % int(index)


def _vod_ready(key, index):
    directory = _hls_dir(key)
    name = _vod_segment_name(index)
    marker = directory / (name + ".ready")
    segment = directory / name
    try:
        return marker.is_file() and segment.is_file() and segment.stat().st_size > 1024
    except OSError:
        return False


def _refresh_vod_markers(key):
    """Mark fragments from a finished VOD job before judging it failed.

    ffmpeg can exit between the watcher's ticks.  Without this, a request
    arriving just after the process exits sees no .ready marker and either
    starts the same window again or returns 404 for the final fragment.
    """
    job = _hls_jobs.get(key)
    if not job:
        return
    proc = job.get("proc")
    try:
        if proc and proc.poll() is None:
            return
    except Exception:
        pass
    playlist = job.get("playlist")
    if playlist:
        _mark_ready_segments(_hls_dir(key), playlist)


# A fragment shorter than a full segment is the one ffmpeg is most likely to
# drop when the container runs slightly past the last video frame.  Fold the
# final partial segment into the previous one instead of advertising a tiny
# fragment that may never be produced.
def _vod_index_count(meta):
    duration = float(meta.get("duration") or 0.0)
    segment = max(1, int(meta.get("segment") or TRANSCODE_SEGMENT))
    if duration <= 0:
        return 0
    return max(1, int(duration // segment))


def _vod_segment_duration(meta, index):
    """Return the playlist duration for one absolute VOD fragment."""
    duration = float(meta.get("duration") or 0.0)
    segment = max(1, int(meta.get("segment") or TRANSCODE_SEGMENT))
    count = _vod_index_count(meta)
    if index < 0 or index >= count:
        return 0.0
    if index == count - 1:
        return max(0.0, duration - index * segment)
    return float(segment)


def _start_vod_job(path, key, meta, start_index):
    """Run ffmpeg for a short window starting at an absolute segment index.

    The output is numbered with -start_number, so fragments from previous
    windows stay in place and remain usable after the user seeks back.
    """
    path = _absolute_path(path, path)
    directory = _hls_dir(key)
    directory.mkdir(parents=True, exist_ok=True)
    segment = max(1, int(meta.get("segment") or TRANSCODE_SEGMENT))
    duration = float(meta.get("duration") or 0.0)
    count = _vod_index_count(meta)
    start_index = max(0, min(int(start_index), max(0, count - 1)))
    start = start_index * segment
    remaining = max(0.0, duration - start) if duration > 0 else 0.0
    is_last = start_index >= count - 1
    if is_last:
        # Consume the whole tail in this job.  Splitting it on the normal
        # four-second grid made ffmpeg drop a sub-second final fragment.
        window = remaining
    else:
        window = min(float(VOD_JOB_SEGMENTS * segment), remaining)
    if window <= 0:
        return None
    audio_index = meta.get("audio_index")
    video = meta.get("video") or {}

    playlist = directory / ("job_%05d.m3u8" % start_index)
    # Segments inside this window are about to be rewritten; hide any old
    # marker until the new bytes are complete.
    for offset in range(int(math.ceil(window / segment)) + 1):
        marker = directory / (_vod_segment_name(start_index + offset) + ".ready")
        try:
            marker.unlink()
        except OSError:
            pass

    command = [FFMPEG, "-hide_banner", "-loglevel", "warning", "-y"]
    if start > 0.01:
        # Re-encoding makes an input seek frame-accurate.  The forced keyframes
        # below keep the output on the fixed segment grid.
        command += ["-ss", "%.3f" % start]
    heavy = bool(video) and (
        int(video.get("width") or 0) >= 2000
        or int(video.get("bit_depth") or 8) > 8
    )
    if heavy:
        command += ["-skip_loop_filter", "all", "-flags2", "+fast"]
    command += ["-i", str(path), "-map", "0:v:0"]
    if audio_index is not None:
        command += ["-map", "0:%d" % int(audio_index)]
    if is_last:
        # One fragment for the tail: a keyframe interval longer than the
        # window prevents the HLS muxer from splitting it again.
        keyframe = max(24, int(math.ceil(window * 120)) + 24)
        hls_time = max(1.0, window)
        keyframes = [
            "-g", str(keyframe), "-keyint_min", str(keyframe),
            "-sc_threshold", "0",
        ]
    else:
        keyframe = max(24, segment * 24)
        hls_time = float(segment)
        keyframes = [
            "-g", str(keyframe), "-keyint_min", str(keyframe),
            "-sc_threshold", "0",
            "-force_key_frames", "expr:gte(t,n_forced*%d)" % segment,
        ]
    command += [
        "-vf", "scale=%d:-2:flags=fast_bilinear,format=yuv420p"
        % int(meta.get("width") or TRANSCODE_WIDTH),
        "-c:v", "libx264",
        "-preset", str(meta.get("preset") or "ultrafast"),
        "-crf", str(meta.get("crf") or TRANSCODE_CRF),
    ] + keyframes + [
        "-c:a", "aac", "-ac", "2", "-b:a", "160k",
        "-t", "%.3f" % window,
        "-avoid_negative_ts", "make_zero",
        "-f", "hls", "-hls_time", "%.3f" % hls_time, "-hls_list_size", "0",
        "-hls_playlist_type", "event",
        "-hls_segment_type", "fmp4",
        "-hls_fmp4_init_filename", "init.mp4",
        "-start_number", str(start_index),
        "-hls_segment_filename", str(directory / "seg_%05d.m4s"),
        str(playlist),
    ]

    log_file = open(directory / "ffmpeg.log", "ab")
    log.info(
        "transcode: vod %s window %s (%s, start=%.2f, audio=%s)",
        key, start_index, meta.get("source"), start, audio_index,
    )
    proc = subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=log_file,
        stderr=log_file,
        start_new_session=True,
        cwd=str(directory),
    )
    job_meta = dict(meta)
    job_meta.update({
        "start": round(start, 3),
        "start_index": start_index,
        "window": round(window, 3),
        "vod_job": True,
    })
    _hls_jobs[key] = {
        "proc": proc,
        "log": log_file,
        "started": time.time(),
        "path": str(path),
        "meta": job_meta,
        "playlist": str(playlist),
    }
    threading.Thread(
        target=_watch_hls_job,
        args=(key, proc, directory, str(playlist)),
        daemon=True,
        name="hls-watch-vod",
    ).start()
    return key


def _vod_job_last_index(key):
    job = _hls_jobs.get(key)
    if not job:
        return -1
    _refresh_vod_markers(key)
    directory = _hls_dir(key)
    start_index = int((job.get("meta") or {}).get("start_index", 0))
    window = float((job.get("meta") or {}).get("window", 0))
    segment = max(1, int((job.get("meta") or {}).get("segment") or TRANSCODE_SEGMENT))
    count = int(math.ceil(window / segment)) if window > 0 else 0
    last = start_index - 1
    for index in range(start_index, start_index + count):
        if _vod_ready(key, index):
            last = index
    return last


def ensure_vod_segment(key, index):
    """Return a fragment for *index*, starting a new window when needed."""
    meta = _read_hls_meta(key)
    if not meta.get("vod"):
        return None
    count = _vod_index_count(meta)
    if index < 0 or index >= count:
        return None
    if _vod_ready(key, index):
        return _hls_dir(key) / _vod_segment_name(index)

    with _hls_lock:
        if _vod_ready(key, index):
            return _hls_dir(key) / _vod_segment_name(index)
        _refresh_vod_markers(key)
        if _vod_ready(key, index):
            return _hls_dir(key) / _vod_segment_name(index)
        job = _hls_jobs.get(key)
        running = bool(job and job.get("proc") and job["proc"].poll() is None)
        if running:
            job_meta = job.get("meta") or {}
            start_index = int(job_meta.get("start_index", 0))
            window = float(job_meta.get("window", 0))
            segment = max(1, int(job_meta.get("segment") or TRANSCODE_SEGMENT))
            end_index = start_index + int(math.ceil(window / segment))
            last = _vod_job_last_index(key)
            # Keep the running window for sequential playback, but jump when
            # the request is a real seek far ahead or behind it.
            if (
                start_index <= index < end_index
                and index <= last + VOD_JOB_AHEAD
            ):
                pass
            else:
                _stop_hls_job(key)
                _start_vod_job(meta.get("source"), key, meta, index)
        else:
            for other_key, other_job in list(_hls_jobs.items()):
                if other_key == key:
                    continue
                proc = other_job.get("proc")
                if proc and proc.poll() is None:
                    log.info(
                        "transcode: stopping %s to free CPU for %s",
                        other_key, key,
                    )
                    _stop_hls_job(other_key)
            _transcode_gc(keep_key=key)
            _start_vod_job(meta.get("source"), key, meta, index)

    deadline = time.time() + 60.0
    while time.time() < deadline:
        if _vod_ready(key, index):
            return _hls_dir(key) / _vod_segment_name(index)
        _refresh_vod_markers(key)
        if _vod_ready(key, index):
            return _hls_dir(key) / _vod_segment_name(index)
        job = _hls_jobs.get(key)
        if job:
            job_meta = job.get("meta") or {}
            start_index = int(job_meta.get("start_index", 0))
            window = float(job_meta.get("window", 0))
            segment = max(1, int(job_meta.get("segment") or TRANSCODE_SEGMENT))
            end_index = start_index + int(math.ceil(window / segment))
            if not (start_index <= index < end_index):
                # Another request moved the window to a different position.
                # This fragment will not appear here; let the client retry
                # instead of holding the request for the full timeout.
                break
        if job and job.get("proc") and job["proc"].poll() is not None:
            # The window ended without this fragment.  One retry is enough;
            # a second request will start a fresh window.
            break
        time.sleep(0.25)
    if _vod_ready(key, index):
        return _hls_dir(key) / _vod_segment_name(index)
    log.warning(
        "transcode: vod %s segment %d unavailable (count=%d, duration=%.3f)",
        key, index, _vod_index_count(meta), float(meta.get("duration") or 0.0),
    )
    return None


def ensure_hls_vod_job(path, audio_index=None, width=None):
    """Return (key, meta) for the full-duration VOD session."""
    path = _absolute_path(path, path)
    meta = _hls_vod_meta(path, None, audio_index, width)
    if not meta.get("video") or float(meta.get("duration") or 0) <= 0:
        raise ValueError("не удалось прочитать видеофайл")
    key = meta["key"]
    directory = _hls_dir(key)
    directory.mkdir(parents=True, exist_ok=True)
    try:
        if not (directory / "meta.json").is_file():
            _write_hls_meta(directory, meta)
    except OSError:
        pass
    with _hls_lock:
        job = _hls_jobs.get(key)
        running = bool(job and job.get("proc") and job["proc"].poll() is None)
        if not running:
            for other_key, other_job in list(_hls_jobs.items()):
                if other_key == key:
                    continue
                proc = other_job.get("proc")
                if proc and proc.poll() is None:
                    log.info(
                        "transcode: stopping %s to free CPU for %s",
                        other_key, key,
                    )
                    _stop_hls_job(other_key)
            _transcode_gc(keep_key=key)
            if not _vod_ready(key, 0):
                _start_vod_job(path, key, meta, 0)
    # The init segment appears as soon as the first window starts.  Waiting
    # here means hls.js never sees an empty #EXT-X-MAP.
    deadline = time.time() + 20.0
    while time.time() < deadline:
        init = directory / "init.mp4"
        try:
            if init.is_file() and init.stat().st_size > 0:
                break
        except OSError:
            pass
        time.sleep(0.2)
    return key, meta


def _stop_hls_job(key):
    job = _hls_jobs.pop(key, None)
    if not job:
        return
    proc = job.get("proc")
    if proc:
        try:
            _hls_stopped.add(proc.pid)
        except Exception:
            pass
    if proc and proc.poll() is None:
        try:
            proc.terminate()
        except Exception:
            pass
        try:
            proc.wait(timeout=3)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
    try:
        if job.get("log"):
            job["log"].close()
    except Exception:
        pass


def ensure_hls_job(path, audio_index=None, mode="encode", start=0.0, width=None):
    """Return (key, meta) and make sure a job for that seek window runs."""
    path = _absolute_path(path, path)
    meta = _hls_meta(path, None, audio_index, mode, start, width)
    key = meta["key"]
    with _hls_lock:
        directory = _hls_dir(key)
        playlist = directory / "index.m3u8"
        try:
            text = playlist.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            text = ""
        if _hls_complete(key, text):
            return key, meta
        job = _hls_jobs.get(key)
        if job and job.get("proc") and job["proc"].poll() is None:
            return key, meta
        # The box has no GPU and one 4K HEVC transcode already uses most of
        # the CPU.  Running two jobs at once makes both of them unusably slow,
        # so the newest request wins and the previous job is stopped.
        for other_key, other_job in list(_hls_jobs.items()):
            if other_key == key:
                continue
            proc = other_job.get("proc")
            if proc and proc.poll() is None:
                log.info(
                    "transcode: stopping %s to free CPU for %s", other_key, key
                )
                _stop_hls_job(other_key)
        _transcode_gc(keep_key=key)
        _start_hls_job(path, key, meta)
    return key, meta


def _read_hls_meta(key):
    try:
        return json.loads((_hls_dir(key) / "meta.json").read_text(encoding="utf-8"))
    except Exception:
        return {}


def _write_hls_meta(directory, meta):
    """Write meta.json atomically.

    A segment request can arrive while a new window is being started.  Writing
    in place truncates the file first, so a concurrent reader could parse an
    empty document, treat the session as unknown and return 404.  os.replace
    makes readers see either the old or the new complete document.
    """
    directory = Path(directory)
    path = directory / "meta.json"
    tmp = directory / "meta.json.tmp"
    try:
        tmp.write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")
        os.replace(str(tmp), str(path))
    except OSError:
        try:
            tmp.unlink()
        except OSError:
            pass


def _hls_produced(key):
    """Parse ffmpeg's own playlist: [(duration, name), ...]."""
    try:
        text = (_hls_dir(key) / "index.m3u8").read_text(
            encoding="utf-8", errors="ignore"
        )
    except OSError:
        text = ""
    produced = []
    pending = None
    for line in text.splitlines():
        value = line.strip()
        if value.startswith("#EXTINF:"):
            try:
                pending = float(value.split(":", 1)[1].split(",", 1)[0])
            except (ValueError, IndexError):
                pending = None
        elif value and not value.startswith("#"):
            if pending is None:
                pending = float(TRANSCODE_SEGMENT)
            produced.append((pending, os.path.basename(value)))
            pending = None
    return text, produced


def _valid_produced(key, produced):
    """Keep only fragments that exist on disk and are plausibly complete."""
    valid = []
    for duration, name in produced:
        try:
            if (_hls_dir(key) / name).stat().st_size > 1024:
                valid.append((duration, name))
        except OSError:
            continue
    return valid


def _segment_is_listed(key, name):
    _text, produced = _hls_produced(key)
    return any(item_name == name for _duration, item_name in produced)


def _wait_for_segment(key, index, timeout=22.0):
    """Wait until ffmpeg has finished a fragment.

    The file appears before it is complete.  ffmpeg adds it to its own
    playlist only after the last byte is written, so that is the readiness
    signal; serving a half-written fMP4 fragment makes hls.js fail with
    fragParsingError.
    """
    name = "seg_%05d.m4s" % int(index)
    segment = _hls_dir(key) / name
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if (
                segment.is_file()
                and segment.stat().st_size > 1024
                and _segment_is_listed(key, name)
            ):
                return segment
        except OSError:
            pass
        job = _hls_jobs.get(key)
        if job and job.get("proc") and job["proc"].poll() is not None:
            break
        time.sleep(0.25)
    try:
        if (
            segment.is_file()
            and segment.stat().st_size > 1024
            and _segment_is_listed(key, name)
        ):
            return segment
    except OSError:
        pass
    return None


def hls_playlist_text(key, token, meta=None):
    """Return the playlist for a session.

    Window sessions (the standalone player) grow an EVENT playlist.  Native
    Lampa sessions (``vod``) get a full-duration VOD playlist, so the player's
    timeline is the whole file and any seek is a fragment request.
    """
    meta = meta or _read_hls_meta(key)
    if meta.get("vod"):
        return hls_vod_playlist_text(key, token, meta)
    text, produced = _hls_produced(key)
    done = _hls_complete(key, text, produced)
    produced = _valid_produced(key, produced)
    durations = [value for value, _name in produced if value > 0]
    fallback = float(meta.get("segment") or TRANSCODE_SEGMENT)
    target = int(math.ceil(max(durations) if durations else fallback))
    target = max(1, target)

    def segment_url(index, name):
        return (
            "segment?key=%s&index=%d&name=%s&token=%s"
            % (
                urllib.parse.quote(key), index,
                urllib.parse.quote(name), urllib.parse.quote(token),
            )
        )

    out = [
        "#EXTM3U",
        "#EXT-X-VERSION:7",
        "#EXT-X-TARGETDURATION:%d" % target,
        "#EXT-X-MEDIA-SEQUENCE:0",
        "#EXT-X-PLAYLIST-TYPE:EVENT",
        '#EXT-X-MAP:URI="init?key=%s&token=%s"'
        % (urllib.parse.quote(key), urllib.parse.quote(token)),
    ]
    for index, (duration, name) in enumerate(produced):
        out.append("#EXTINF:%.6f," % duration)
        out.append(segment_url(index, name))
    if done:
        out.append("#EXT-X-ENDLIST")
    return "\n".join(out) + "\n"


def hls_vod_playlist_text(key, token, meta=None):
    """Full-duration VOD playlist for the native player.

    Every fragment is listed up front, so hls.js knows the real duration and
    seeking is just a request for another fragment.  Fragments are produced
    on demand by ensure_vod_segment().
    """
    meta = meta or _read_hls_meta(key)
    segment = max(1, int(meta.get("segment") or TRANSCODE_SEGMENT))
    duration = float(meta.get("duration") or 0.0)
    count = _vod_index_count(meta)
    last_duration = duration - max(0, count - 1) * segment if count else segment
    target = max(1, int(math.ceil(max(float(segment), last_duration))))
    out = [
        "#EXTM3U",
        "#EXT-X-VERSION:7",
        "#EXT-X-TARGETDURATION:%d" % target,
        "#EXT-X-MEDIA-SEQUENCE:0",
        "#EXT-X-PLAYLIST-TYPE:VOD",
        '#EXT-X-MAP:URI="init?key=%s&token=%s"'
        % (urllib.parse.quote(key), urllib.parse.quote(token)),
    ]
    for index in range(count):
        value = _vod_segment_duration(meta, index)
        name = _vod_segment_name(index)
        out.append("#EXTINF:%.6f," % value)
        out.append(
            "segment?key=%s&index=%d&name=%s&token=%s"
            % (
                urllib.parse.quote(key), index,
                urllib.parse.quote(name), urllib.parse.quote(token),
            )
        )
    out.append("#EXT-X-ENDLIST")
    return "\n".join(out) + "\n"


def hls_status(key, meta=None):
    meta = meta or _read_hls_meta(key)
    if meta.get("vod"):
        count = _vod_index_count(meta)
        ready = sum(1 for index in range(count) if _vod_ready(key, index))
        job = _hls_jobs.get(key)
        running = bool(job and job.get("proc") and job["proc"].poll() is None)
        total = float(meta.get("duration") or 0.0)
        covered = sum(_vod_segment_duration(meta, i) for i in range(ready))
        return {
            "key": key,
            "state": "preparing" if ready < count else "ready",
            "segments": ready,
            "duration": round(min(total, covered), 1),
            "total": round(total, 1),
            "start": 0.0,
            "percent": round(ready / count * 100.0, 1) if count else 0.0,
            "error": "",
            "running": running,
            "mode": "encode",
            "audio_index": meta.get("audio_index"),
            "vod": True,
        }
    text, produced = _hls_produced(key)
    done = _hls_complete(key, text, produced)
    produced = _valid_produced(key, produced)
    durations = [value for value, _name in produced if value > 0]
    played = sum(durations)
    job = _hls_jobs.get(key)
    running = bool(job and job.get("proc") and job["proc"].poll() is None)
    error = ""
    if job and not running:
        returncode = job["proc"].returncode
        if returncode not in (0, None):
            error = "ffmpeg exited with code %s" % returncode
            try:
                tail = (_hls_dir(key) / "ffmpeg.log").read_text(
                    encoding="utf-8", errors="ignore"
                )[-800:]
                if tail.strip():
                    error += ": " + tail.strip().splitlines()[-1][:300]
            except OSError:
                pass
        try:
            if job.get("log"):
                job["log"].close()
        except Exception:
            pass
    total = float(meta.get("duration") or 0.0)
    start = float(meta.get("start") or 0.0)
    remaining = max(0.0, total - start) if total > 0 else 0.0
    window = float(meta.get("window") or 0.0)
    if window > 0 and remaining > 0:
        remaining = min(remaining, window)
    if done:
        percent = 100.0
    elif remaining > 0:
        percent = min(99.0, played / remaining * 100.0)
    else:
        percent = 0.0
    if done:
        state = "ready"
    elif error:
        state = "error"
    elif running:
        state = "preparing" if produced else "starting"
    else:
        # No job is running and there is no completion marker: the previous
        # job was killed, crashed, or the API restarted.  The cached window is
        # not trustworthy, so the player must start a fresh one.
        state = "stopped"
    return {
        "key": key,
        "state": state,
        "segments": len(produced),
        "duration": round(played, 1),
        "total": round(total, 1),
        "start": round(start, 3),
        "percent": round(percent, 1),
        "error": error,
        "running": running,
        "mode": meta.get("mode"),
        "audio_index": meta.get("audio_index"),
    }


# --------------------------------------------------------------------------
# HTTP API
# --------------------------------------------------------------------------

def jackett_api_key():
    try:
        with open(JACKETT_CONFIG, "r", encoding="utf-8") as fh:
            return str(json.load(fh).get("APIKey") or "")
    except Exception as exc:
        log.warning("cannot read Jackett API key: %s", exc)
        return ""


def enabled_indexers():
    try:
        names = []
        for entry in sorted(JACKETT_INDEXERS.glob("*.json")):
            if entry.name.endswith(".bak") or entry.name.endswith(".disabled"):
                continue
            name = entry.stem
            if INDEXER_ALLOWLIST and name not in INDEXER_ALLOWLIST:
                continue
            names.append(name)
        return names
    except Exception as exc:
        log.warning("cannot list Jackett indexers: %s", exc)
        return []


def _indexer_priority(name):
    try:
        return INDEXER_PRIORITY.index(name)
    except ValueError:
        return len(INDEXER_PRIORITY)


def _indexer_allowed(name, now):
    with _indexer_lock:
        failure = _indexer_failures.get(name)
    if not failure:
        return True
    last_seen, count = failure
    return count < INDEXER_FAIL_THRESHOLD or (now - last_seen) >= INDEXER_FAIL_COOLDOWN


def _indexer_failed(name):
    with _indexer_lock:
        last_seen, count = _indexer_failures.get(name, (0.0, 0))
        _indexer_failures[name] = (time.time(), count + 1)


def _is_timeout(exc):
    return isinstance(exc, (TimeoutError,)) or "timed out" in str(exc).lower()


def _indexer_ok(name):
    with _indexer_lock:
        _indexer_failures.pop(name, None)


def _indexer_cache_get(name, query):
    key = (name, query.lower())
    with _indexer_lock:
        entry = _indexer_cache.get(key)
    if entry and time.time() - entry[0] < INDEXER_CACHE_TTL:
        return entry[1]
    return None


def _indexer_cache_put(name, query, items):
    key = (name, query.lower())
    with _indexer_lock:
        if len(_indexer_cache) > 2000:
            oldest = sorted(_indexer_cache.items(), key=lambda item: item[1][0])[:500]
            for old_key, _ in oldest:
                _indexer_cache.pop(old_key, None)
        _indexer_cache[key] = (time.time(), items)


def _xml_escape(value):
    return xml.sax.saxutils.escape(str(value or ""), {'"': "&quot;"})


def _cdata(value):
    return "<![CDATA[%s]]>" % str(value or "").replace("]]>", "]]]]><![CDATA[>")


def _parse_size_bytes(text):
    match = re.search(r"([\d.,]+)\s*([KMGT]?)(?:i?B)?", str(text or ""), re.I)
    if not match:
        return 0
    try:
        number = float(match.group(1).replace(",", "."))
    except ValueError:
        return 0
    unit = (match.group(2) or "").upper()
    power = {"": 0, "K": 1, "M": 2, "G": 3, "T": 4}.get(unit, 0)
    return int(number * (1024 ** power))


def _meta_cache_get(query):
    with _meta_lock:
        entry = _meta_cache.get(query.lower())
    if entry and time.time() - entry[0] < META_SEARCH_CACHE_TTL:
        return entry[1]
    return None


def _meta_cache_put(query, items):
    with _meta_lock:
        if len(_meta_cache) > 500:
            oldest = sorted(_meta_cache.items(), key=lambda item: item[1][0])[:200]
            for old_key, _ in oldest:
                _meta_cache.pop(old_key, None)
        _meta_cache[query.lower()] = (time.time(), items)


def _meta_strip_tags(value):
    value = re.sub(r"<[^>]+>", " ", value)
    return html.unescape(re.sub(r"\s+", " ", value)).strip()


def _meta_item(row, now):
    cells = re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)
    if len(cells) < 5:
        return None
    title_cell = cells[1]
    match = re.search(r'<a[^>]*title="([^"]*)"[^>]*href="(magnet:[^"]+)"', title_cell, re.I)
    if not match:
        match = re.search(r'<a[^>]*href="(magnet:[^"]+)"[^>]*>(.*?)</a>', title_cell, re.I | re.S)
        if not match:
            return None
        magnet = html.unescape(match.group(1))
        title = _meta_strip_tags(match.group(2))
    else:
        title = html.unescape(match.group(1))
        magnet = html.unescape(match.group(2))

    # The visible title may be truncated, but the magnet's dn= parameter
    # carries the complete release name.
    try:
        parsed = urllib.parse.urlparse(magnet)
        params = urllib.parse.parse_qs(parsed.query)
        dn = (params.get("dn") or [""])[0]
        if dn:
            title = dn
    except Exception:
        pass
    title = re.sub(r"\s+", " ", title).strip().rstrip(" .")
    if not title or not magnet.lower().startswith("magnet:"):
        return None

    size = _parse_size_bytes(_meta_strip_tags(cells[2])) if len(cells) > 2 else 0
    date_text = _meta_strip_tags(cells[3]) if len(cells) > 3 else ""
    seeders = _meta_strip_tags(cells[4]) if len(cells) > 4 else "0"
    leechers = _meta_strip_tags(cells[5]) if len(cells) > 5 else "0"
    source = _meta_strip_tags(cells[6]) if len(cells) > 6 else META_SEARCH_NAME
    category_text = _meta_strip_tags(cells[0])
    category = "5000" if re.search(r"\bTV\b", category_text, re.I) else "2000"

    timestamp = now
    date_match = re.match(r"(\d{4})-(\d{2})-(\d{2})", date_text)
    if date_match:
        try:
            timestamp = time.mktime((
                int(date_match.group(1)), int(date_match.group(2)), int(date_match.group(3)),
                0, 0, 0, 0, 0, -1,
            ))
        except (ValueError, OverflowError):
            timestamp = now
    pub_date = time.strftime("%a, %d %b %Y %H:%M:%S +0000", time.gmtime(timestamp))

    info_hash = ""
    hash_match = re.search(r"urn:btih:([A-Za-z0-9]+)", magnet)
    if hash_match:
        info_hash = hash_match.group(1).lower()

    seeders = int(seeders) if seeders.isdigit() else 0
    leechers = int(leechers) if leechers.isdigit() else 0
    escaped_magnet = _xml_escape(magnet)
    return (
        "<item>"
        "<title>%s</title>"
        '<guid isPermaLink="false">meta-%s</guid>'
        "<link>%s</link>"
        '<enclosure url="%s" length="%d" type="application/x-bittorrent" />'
        "<pubDate>%s</pubDate>"
        "<size>%d</size>"
        '<torznab:attr name="seeders" value="%d" />'
        '<torznab:attr name="peers" value="%d" />'
        '<torznab:attr name="category" value="%s" />'
        '<torznab:attr name="magneturl" value="%s" />'
        '<jackettindexer id="meta">%s (%s)</jackettindexer>'
        "</item>"
    ) % (
        _cdata(title), _xml_escape(info_hash or title), escaped_magnet, escaped_magnet,
        size, pub_date, size, seeders, leechers, category, escaped_magnet,
        _xml_escape(META_SEARCH_NAME), _xml_escape(source or META_SEARCH_NAME),
    )


def meta_search(query, timeout):
    if not META_SEARCH_BASE:
        return []
    url = META_SEARCH_BASE + "/search/index.php?" + urllib.parse.urlencode({"q": query})
    request = urllib.request.Request(url, headers={
        "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/124.0 Safari/537.36",
        "Accept-Language": "en-US,en;q=0.8,ru;q=0.6",
    })
    with urllib.request.urlopen(request, timeout=timeout) as response:
        if response.status != 200:
            return []
        page = response.read().decode("utf-8", "replace")
    now = time.time()
    blocks = []
    for row in META_SEARCH_ROW_RE.findall(page):
        item = _meta_item(row, now)
        if item:
            blocks.append(item)
    return blocks


def torznab_fetch(indexer, query, key, timeout):
    url = "%s/api/v2.0/indexers/%s/results/torznab/api?" % (JACKETT_BASE, urllib.parse.quote(indexer)) + urllib.parse.urlencode({
        "apikey": key,
        "t": "search",
        "q": query,
    })
    req = urllib.request.Request(url, headers={"User-Agent": "media-aggregate/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as response:
        if response.status != 200:
            return indexer, []
        text = response.read().decode("utf-8", "replace")
    # TorrServer follows <link> to download the .torrent, so it must be an
    # address that resolves from inside the TorrServer container.
    for internal in (JACKETT_BASE, "http://127.0.0.1:9117", "http://localhost:9117"):
        if internal in text:
            text = text.replace(internal, JACKETT_PUBLIC)
    blocks = TORZNAB_ITEM_RE.findall(text)
    if blocks:
        tagged = []
        for block in blocks:
            if "<jackettindexer" not in block:
                block = block.replace(
                    "</item>", "<jackettindexer>%s</jackettindexer></item>" % indexer
                )
            tagged.append(block)
        blocks = tagged
    return indexer, blocks


def _cache_late_result(future, kind, name, query):
    if future.cancelled():
        return
    try:
        result = future.result(timeout=0)
    except Exception:
        return
    if kind == "jackett":
        _, items = result
        if items:
            _indexer_cache_put(name, query, items)
            _indexer_ok(name)
    else:
        items = result or []
        if items:
            _meta_cache_put(query, items)


def aggregate_torznab(query):
    """Return a merged Torznab RSS feed for *query*.

    Every enabled Jackett indexer and the optional meta-search are queried
    concurrently.  Cached answers are reused, indexers that keep failing are
    skipped for a while, and slow indexers are dropped when the deadline
    expires, so the caller always gets a usable answer instead of waiting for
    the slowest one.
    """
    query = str(query or "").strip()
    now = time.time()

    with _torznab_lock:
        cached = _torznab_cache.get(query)
        if cached and now - cached[0] < TORZNAB_CACHE_TTL:
            return cached[1]

    key = jackett_api_key()
    indexers = [name for name in enabled_indexers() if _indexer_allowed(name, now)]
    blocks = []
    jobs = {}

    # Serve what we already have from the per-indexer cache.
    pending = []
    completed = set()
    for indexer in indexers:
        cached_items = _indexer_cache_get(indexer, query)
        if cached_items is not None:
            blocks.extend(cached_items)
            completed.add(indexer)
        else:
            pending.append(indexer)
    pending.sort(key=_indexer_priority)

    meta_items = _meta_cache_get(query) if (query and META_SEARCH_BASE) else []
    if meta_items is not None:
        blocks.extend(meta_items)
        completed.add("meta")

    meta_pending = bool(META_SEARCH_BASE) and meta_items is None
    if query and (pending or meta_pending):
        workers = min(TORZNAB_WORKERS, max(1, len(pending) + (1 if meta_pending else 0)))
        pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
        if key:
            for indexer in pending:
                jobs[pool.submit(torznab_fetch, indexer, query, key, _indexer_timeout(indexer))] = ("jackett", indexer)
        if meta_pending:
            jobs[pool.submit(meta_search, query, META_SEARCH_TIMEOUT)] = ("meta", "meta")

        started = time.time()
        target_done = min(
            len(indexers) + (1 if META_SEARCH_BASE else 0),
            max(1, TORZNAB_EARLY_INDEXERS),
        )
        deadline = started + TORZNAB_TIMEOUT + 0.5
        early_ready_at = None
        wait_pending = set(jobs)
        try:
            while wait_pending:
                now_ts = time.time()
                if now_ts >= deadline:
                    log.info("torznab deadline reached for %r", query)
                    break
                wait_for = deadline - now_ts
                if early_ready_at is not None:
                    # Enough indexers answered: give the stragglers a short
                    # grace period instead of cancelling them immediately.
                    wait_for = min(
                        wait_for,
                        max(0.0, TORZNAB_EARLY_GRACE - (now_ts - early_ready_at)),
                    )
                    if wait_for <= 0:
                        break
                done, _ = concurrent.futures.wait(
                    wait_pending,
                    timeout=wait_for,
                    return_when=concurrent.futures.FIRST_COMPLETED,
                )
                if not done:
                    continue
                for future in done:
                    wait_pending.discard(future)
                    kind, name = jobs[future]
                    completed.add(name)
                    try:
                        result = future.result()
                    except Exception as exc:
                        log.info("torznab %s failed: %s", name, str(exc)[:160])
                        # A cold indexer can be slow for a moment; do not throw
                        # it out of the rotation just because it missed one
                        # deadline.
                        if kind == "jackett" and not _is_timeout(exc):
                            _indexer_failed(name)
                        continue
                    if kind == "jackett":
                        _, items = result
                        _indexer_ok(name)
                        if items:
                            _indexer_cache_put(name, query, items)
                            blocks.extend(items)
                    else:
                        items = result or []
                        if items:
                            _meta_cache_put(query, items)
                            blocks.extend(items)
                    if time.time() - started > 2.0:
                        log.info("torznab %s answered after %.1fs (%d items)",
                                 name, time.time() - started, len(blocks))
                    # Start the grace period once enough indexers and
                    # releases are in hand; the loop above returns when it
                    # expires so one slow indexer cannot add seconds to
                    # every first search.
                    if (len(completed) >= target_done and len(blocks) >= 40
                            and early_ready_at is None):
                        early_ready_at = time.time()
        except concurrent.futures.TimeoutError:
            log.info("torznab deadline reached for %r", query)
        finally:
            for future, (kind, name) in jobs.items():
                if not future.done():
                    future.add_done_callback(
                        lambda done, k=kind, n=name, q=query: _cache_late_result(done, k, n, q)
                    )
                future.cancel()
            pool.shutdown(wait=False)

    body = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<rss version="2.0" '
        'xmlns:torznab="http://torznab.com/schemas/2015/feed" '
        'xmlns:newznab="http://www.newznab.com/DTD/2010/feeds/attributes/">\n'
        "<channel>\n"
        "<title>media-aggregate</title>\n"
        + "\n".join(blocks)
        + "\n</channel>\n</rss>\n"
    ).encode("utf-8")

    with _torznab_lock:
        if len(_torznab_cache) > 300:
            oldest = sorted(_torznab_cache.items(), key=lambda item: item[1][0])[:100]
            for old_key, _ in oldest:
                _torznab_cache.pop(old_key, None)
        _torznab_cache[query] = (now, body)
    return body


# --------------------------------------------------------------------------
# Offline XML release index
# --------------------------------------------------------------------------
OFFLINE_DIR = BASE / "api" / "offline"
OFFLINE_DB = OFFLINE_DIR / "index.db"
OFFLINE_CONFIG_PATH = OFFLINE_DIR / "config.json"
OFFLINE_DUMP_PATH = OFFLINE_DIR / "dump.xml"
OFFLINE_QUERY_CACHE = OFFLINE_DIR / "queries.json"
OFFLINE_QUERY_CACHE_TTL = int(os.environ.get("OFFLINE_QUERY_CACHE_TTL", str(24 * 3600)))
TMDB_BASE = (os.environ.get("TMDB_BASE") or "https://api.themoviedb.org/3").rstrip("/")
OFFLINE_UPLOAD_LIMIT = int(os.environ.get("OFFLINE_UPLOAD_LIMIT", str(8 * 1024 ** 3)))
OFFLINE_LOCK = threading.Lock()
OFFLINE_CONFIG_LOCK = threading.Lock()
OFFLINE_JOBS = {
    "running": False,
    "phase": "",
    "source": "",
    "processed": 0,
    "imported": 0,
    "skipped": 0,
    "started": 0.0,
    "finished": 0.0,
    "error": "",
    "result": "",
}
OFFLINE_DEFAULT_CONFIG = {
    "enabled": False,
    "interval_hours": 24,
    # "harvest" searches a rotating pool of real titles (curated + library),
    # "category" sweeps the latest releases of the movie/series categories.
    "mode": "harvest",
    "queries": "",
    "queries_per_run": 12,
    "auto_dump": True,
    "query_index": 0,
    "pages": 1,
    "limit": 200,
    "last_run": 0.0,
    "last_attempt": 0.0,
    "last_result": "",
    "last_dump": 0.0,
}
_offline_schema_ready = False
_offline_schema_lock = threading.Lock()


def _offline_category(forum_name="", category_code="", title=""):
    """Map a forum name or a Torznab category to movies/series.

    Anything else (games, programs, music, books, ...) returns an empty string
    and is deliberately dropped: the offline index is only for video.

    Jackett adds its own six-digit category ids (``100467``) next to the
    standard Newznab ones (``2000``).  Those internal ids must be ignored:
    otherwise they look like the ``1xxx`` console category and a perfectly
    valid movie can be thrown away depending on attribute order.
    """
    code = str(category_code or "").strip()
    numeric = []
    for part in re.split(r"[,/\s]+", code):
        if not part.isdigit():
            continue
        if len(part) == 6 and part.startswith("100"):
            continue  # Jackett-internal id, not a Newznab category
        numeric.append(part)
    if numeric:
        has_movie = any(part.startswith("2") for part in numeric)
        has_series = any(part.startswith("5") for part in numeric)
        if has_movie and has_series:
            # A single release is sometimes tagged with both categories.
            # Decide by the title: a season/episode marker means series,
            # otherwise a movie (series packs normally carry only 5xxx).
            text = _offline_norm(title)
            if re.search(
                r"\bs\d{1,2}(?:e\d{1,3})?\b|\bseason\b|\bсезон\b|"
                r"\bstagion[ei]\b|\btemporada\b|\bsaison\b|\bstaffel\b|"
                r"\bseizoen\b|\bepisode|\bсери[яий]\b|\bсерии\b",
                text,
            ):
                return "series"
            return "movies"
        if has_movie:
            return "movies"
        if has_series:
            return "series"
        return ""

    forum = _offline_norm(forum_name)
    # A dedicated games/software/music/book forum is never video, even when
    # the release title happens to contain a word such as "movie".
    if re.match(
        r"^(игр|игров|софт|програм|музык|книг|литератур|"
        r"game|games|software|music|book|books|ebook)",
        forum,
    ):
        return ""

    text = "%s %s" % (forum_name or "", title or "")
    text = text.lower().replace("ё", "е")
    if re.search(r"сериал|series|телесериал|tv[ -]?show|мультсериал", text):
        return "series"
    if re.search(r"фильм|кино|movie|movies|film|мультфильм|документальн|спектакл", text):
        return "movies"
    return ""


def _offline_norm(text):
    text = str(text or "").lower().replace("ё", "е")
    text = re.sub(r"[^0-9a-zа-я]+", " ", text)
    return re.sub(r"\s+", " ", text).strip()


def _offline_magnet(info_hash, title=""):
    value = re.sub(r"[^0-9a-fA-F]", "", str(info_hash or ""))
    if len(value) != 40:
        return ""
    magnet = "magnet:?xt=urn:btih:" + value.lower()
    if title:
        magnet += "&dn=" + urllib.parse.quote(str(title)[:300])
    return magnet


def _offline_parse_date(value):
    text = str(value or "").strip()
    if not text:
        return 0
    try:
        parsed = email.utils.parsedate_to_datetime(text)
        if parsed is not None:
            return int(parsed.timestamp())
    except Exception:
        pass
    for fmt in (
        "%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M", "%Y-%m-%d",
        "%d-%m-%Y %H:%M:%S", "%d-%m-%Y %H:%M", "%d-%m-%Y",
        "%d.%m.%Y %H:%M:%S", "%d.%m.%Y %H:%M", "%d.%m.%Y",
    ):
        try:
            return int(time.mktime(time.strptime(text, fmt)))
        except (ValueError, OverflowError):
            continue
    return 0


def _offline_conn():
    global _offline_schema_ready
    OFFLINE_DIR.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(OFFLINE_DB), timeout=60)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    with _offline_schema_lock:
        if not _offline_schema_ready:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS releases (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    title_norm TEXT NOT NULL,
                    info_hash TEXT,
                    magnet TEXT,
                    forum_id TEXT,
                    forum_name TEXT,
                    category TEXT NOT NULL,
                    size INTEGER DEFAULT 0,
                    seeders INTEGER DEFAULT 0,
                    leechers INTEGER DEFAULT 0,
                    downloads INTEGER DEFAULT 0,
                    registered INTEGER DEFAULT 0,
                    popularity REAL DEFAULT 0,
                    source TEXT,
                    updated INTEGER
                )
                """
            )
            # Older databases predate the popularity column.  Migration runs
            # once per process, next to the table creation.
            try:
                columns = {
                    row["name"]
                    for row in conn.execute("PRAGMA table_info(releases)")
                }
            except Exception:
                columns = set()
            if "popularity" not in columns:
                conn.execute(
                    "ALTER TABLE releases ADD COLUMN popularity REAL DEFAULT 0"
                )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS releases_norm ON releases(title_norm)"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS releases_popular "
                "ON releases(category, seeders DESC, downloads DESC)"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS releases_rank "
                "ON releases(category, popularity DESC, seeders DESC)"
            )
            conn.commit()
            _offline_schema_ready = True
    return conn


def offline_load_config():
    try:
        data = json.loads(OFFLINE_CONFIG_PATH.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            data = {}
    except Exception:
        data = {}
    config = dict(OFFLINE_DEFAULT_CONFIG)
    for key in config:
        if key in data:
            config[key] = data[key]
    return config


def offline_save_config(updates):
    with OFFLINE_CONFIG_LOCK:
        config = offline_load_config()
        for key, value in (updates or {}).items():
            if key in OFFLINE_DEFAULT_CONFIG:
                config[key] = value
        OFFLINE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = OFFLINE_CONFIG_PATH.with_suffix(".tmp")
        tmp.write_text(json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, OFFLINE_CONFIG_PATH)
    return config


def _offline_job_state():
    with OFFLINE_LOCK:
        return dict(OFFLINE_JOBS)


def _offline_job_update(**values):
    with OFFLINE_LOCK:
        OFFLINE_JOBS.update(values)


def _offline_upsert(conn, entries):
    if not entries:
        return 0
    now = int(time.time())
    rows = []
    for entry in entries:
        title = str(entry.get("title") or "").strip()
        magnet = str(entry.get("magnet") or "").strip()
        info_hash = str(entry.get("info_hash") or "").strip().lower()
        if not title:
            continue
        if not magnet and info_hash:
            magnet = _offline_magnet(info_hash, title)
        if not magnet:
            continue
        ident = str(entry.get("id") or "").strip()
        if not ident:
            ident = ("h:" + info_hash) if info_hash else ("t:" + _offline_norm(title))
        category = str(entry.get("category") or "")
        if category not in ("movies", "series"):
            continue
        rows.append((
            ident,
            title,
            _offline_norm(title),
            info_hash,
            magnet,
            str(entry.get("forum_id") or ""),
            str(entry.get("forum_name") or ""),
            category,
            int(entry.get("size") or 0),
            int(entry.get("seeders") or 0),
            int(entry.get("leechers") or 0),
            int(entry.get("downloads") or 0),
            int(entry.get("registered") or 0),
            float(entry.get("popularity") or 0),
            str(entry.get("source") or ""),
            now,
        ))
    if not rows:
        return 0
    conn.executemany(
        """
        INSERT INTO releases (
            id, title, title_norm, info_hash, magnet, forum_id, forum_name,
            category, size, seeders, leechers, downloads, registered,
            popularity, source, updated
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title=excluded.title,
            title_norm=excluded.title_norm,
            info_hash=COALESCE(NULLIF(excluded.info_hash, ''), releases.info_hash),
            magnet=excluded.magnet,
            forum_id=COALESCE(NULLIF(excluded.forum_id, ''), releases.forum_id),
            forum_name=COALESCE(NULLIF(excluded.forum_name, ''), releases.forum_name),
            category=excluded.category,
            size=CASE WHEN excluded.size > 0 THEN excluded.size ELSE releases.size END,
            seeders=CASE WHEN excluded.seeders > releases.seeders THEN excluded.seeders ELSE releases.seeders END,
            leechers=CASE WHEN excluded.leechers > 0 THEN excluded.leechers ELSE releases.leechers END,
            downloads=CASE WHEN excluded.downloads > releases.downloads THEN excluded.downloads ELSE releases.downloads END,
            registered=CASE WHEN excluded.registered > 0 THEN excluded.registered ELSE releases.registered END,
            popularity=CASE WHEN excluded.popularity > releases.popularity THEN excluded.popularity ELSE releases.popularity END,
            source=CASE WHEN excluded.source != '' THEN excluded.source ELSE releases.source END,
            updated=excluded.updated
        """,
        rows,
    )
    conn.commit()
    return len(rows)


def _offline_open_xml(path):
    path = Path(path)
    suffix = path.suffix.lower()
    if suffix == ".xz":
        return lzma.open(str(path), "rb")
    if suffix == ".gz":
        return gzip.open(str(path), "rb")
    if suffix == ".bz2":
        return bz2.open(str(path), "rb")
    return open(str(path), "rb")


def offline_import_path(path, source="", delete_after=False):
    """Import a forum-style XML dump into the offline index.

    The file may be plain XML or compressed with .xz/.gz/.bz2.  Parsing is
    streamed, so a multi-gigabyte dump does not have to fit in memory.  Only
    movie and series forums are stored; games, programs, music and books are
    skipped.
    """
    path = Path(path)
    source = source or path.name
    imported = 0
    processed = 0
    skipped = 0
    batch = []
    started = time.time()
    _offline_job_update(
        running=True, phase="import", source=source, processed=0,
        imported=0, skipped=0, started=started, finished=0.0, error="",
        result="",
    )
    log.info("offline import started: %s", path)
    try:
        stream = _offline_open_xml(path)
        conn = _offline_conn()
        root = None
        try:
            for event, elem in ET.iterparse(stream, events=("start", "end")):
                tag = elem.tag.rsplit("}", 1)[-1] if isinstance(elem.tag, str) else ""
                if event == "start":
                    if root is None:
                        root = elem
                    continue
                if tag != "torrent":
                    continue
                # The XML format nests an empty <torrent hash=.../> tag
                # inside each record.  Only the outer element has an id or a
                # title; skip the inner one so clearing it does not wipe the
                # hash before the outer record is read.
                if not elem.get("id") and not any(
                    isinstance(child.tag, str)
                    and child.tag.rsplit("}", 1)[-1] == "title"
                    for child in list(elem)
                ):
                    continue
                processed += 1
                deleted = False
                info_hash = ""
                forum_id = ""
                forum_name = ""
                title = ""
                for child in list(elem):
                    child_tag = child.tag.rsplit("}", 1)[-1] if isinstance(child.tag, str) else ""
                    if child_tag == "del":
                        deleted = True
                    elif child_tag == "torrent":
                        info_hash = child.get("hash") or ""
                    elif child_tag == "forum":
                        forum_id = child.get("id") or ""
                        forum_name = (child.text or "").strip()
                    elif child_tag == "title":
                        title = (child.text or "").strip()
                category = _offline_category(forum_name)
                if deleted or not title or not info_hash or not category:
                    skipped += 1
                else:
                    batch.append({
                        "id": "h:" + re.sub(r"[^0-9a-fA-F]", "", info_hash).lower(),
                        "title": title,
                        "info_hash": info_hash,
                        "forum_id": forum_id,
                        "forum_name": forum_name,
                        "category": category,
                        "size": elem.get("size") or 0,
                        "registered": _offline_parse_date(
                            elem.get("registred_at") or elem.get("registered_at")
                        ),
                        "source": source,
                    })
                elem.clear()
                if root is not None:
                    root.clear()
                if len(batch) >= 2000:
                    imported += _offline_upsert(conn, batch)
                    batch = []
                    _offline_job_update(
                        processed=processed, imported=imported, skipped=skipped
                    )
                if processed % 20000 == 0:
                    log.info(
                        "offline import: %d entries, %d kept, %d skipped",
                        processed, imported, skipped,
                    )
            imported += _offline_upsert(conn, batch)
        finally:
            try:
                conn.close()
            except Exception:
                pass
            try:
                stream.close()
            except Exception:
                pass
        _offline_job_update(
            running=False, phase="done", processed=processed,
            imported=imported, skipped=skipped, finished=time.time(),
            result="Импортировано %d из %d" % (imported, processed),
        )
        log.info(
            "offline import finished: %d processed, %d kept, %d skipped",
            processed, imported, skipped,
        )
        return {"processed": processed, "imported": imported, "skipped": skipped}
    except Exception as exc:
        _offline_job_update(
            running=False, phase="error", finished=time.time(),
            error=str(exc)[:500],
        )
        log.warning("offline import failed: %s", exc)
        raise
    finally:
        if delete_after:
            try:
                path.unlink()
            except OSError:
                pass


def offline_import_url(url, source=""):
    parsed = urllib.parse.urlparse(str(url or ""))
    if parsed.scheme not in ("http", "https"):
        raise ValueError("only http/https URLs are supported")
    OFFLINE_DIR.mkdir(parents=True, exist_ok=True)
    suffix = Path(parsed.path).suffix.lower()
    if suffix not in (".xml", ".xz", ".gz", ".bz2"):
        suffix = ".xml"
    target = OFFLINE_DIR / ("download-" + uuid.uuid4().hex + suffix)
    _offline_job_update(
        running=True, phase="download", source=source or url,
        processed=0, imported=0, skipped=0, started=time.time(),
        finished=0.0, error="", result="",
    )
    request = urllib.request.Request(url, headers={"User-Agent": "media-offline/1.0"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response, open(target, "wb") as fh:
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                fh.write(chunk)
        return offline_import_path(target, source or url, delete_after=True)
    except Exception:
        try:
            target.unlink()
        except OSError:
            pass
        raise


def _offline_tag_text(block, tag):
    match = re.search(
        r"<%s\b[^>]*>(.*?)</%s>" % (re.escape(tag), re.escape(tag)),
        block, re.S | re.I,
    )
    if not match:
        return ""
    text = match.group(1)
    cdata = re.match(r"\s*<!\[CDATA\[(.*?)\]\]>\s*$", text, re.S)
    if cdata:
        text = cdata.group(1)
    return html.unescape(re.sub(r"<[^>]+>", "", text)).strip()


def _offline_torznab_attr(block, name):
    pattern = r'<torznab:attr\b[^>]*name="%s"[^>]*value="([^"]*)"' % re.escape(name)
    match = re.search(pattern, block, re.I)
    if not match:
        pattern = r'<torznab:attr\b[^>]*value="([^"]*)"[^>]*name="%s"' % re.escape(name)
        match = re.search(pattern, block, re.I)
    return html.unescape(match.group(1)) if match else ""


def _offline_parse_torznab(blocks, forced_category=""):
    entries = []
    for block in blocks or []:
        title = _offline_tag_text(block, "title")
        magnet = ""
        attr_magnet = _offline_torznab_attr(block, "magneturl")
        if attr_magnet.lower().startswith("magnet:"):
            magnet = attr_magnet
        if not magnet:
            link = _offline_tag_text(block, "link")
            if link.lower().startswith("magnet:"):
                magnet = link
        enclosure = ""
        match = re.search(r'<enclosure\b[^>]*url="([^"]+)"', block, re.I)
        if match:
            enclosure = html.unescape(match.group(1))
        info_hash = ""
        for value in (magnet, enclosure):
            found = re.search(r"(?i)btih:([a-z0-9]+)", value or "")
            if found:
                info_hash = found.group(1)
                break
        if not magnet and info_hash:
            magnet = _offline_magnet(info_hash, title)
        if not title or not magnet:
            continue
        categories = re.findall(
            r'<torznab:attr\b[^>]*name="category"[^>]*value="([^"]*)"',
            block, re.I,
        )
        indexer_name = _offline_tag_text(block, "jackettindexer").strip()
        category = _offline_category(
            indexer_name,
            ",".join(categories),
            title,
        ) or forced_category
        if category not in ("movies", "series"):
            continue
        seeders = _offline_torznab_attr(block, "seeders")
        peers = _offline_torznab_attr(block, "peers")
        size = _offline_tag_text(block, "size")
        if not size.isdigit():
            length = re.search(r'<enclosure\b[^>]*length="([0-9]+)"', block, re.I)
            size = length.group(1) if length else "0"
        entries.append({
            "id": "h:" + info_hash.lower() if info_hash else "t:" + _offline_norm(title),
            "title": title,
            "info_hash": info_hash,
            "magnet": magnet,
            "forum_name": indexer_name,
            "category": category,
            "size": int(size or 0),
            "seeders": int(seeders or 0) if str(seeders).isdigit() else 0,
            "leechers": int(peers or 0) if str(peers).isdigit() else 0,
            "registered": _offline_parse_date(_offline_tag_text(block, "pubDate")),
            "source": "jackett",
        })
    return entries


# Popular titles are discovered from TMDB instead of being embedded here.
# TMDB is only asked for its public catalogue; the project does not depend on
# a tracker or its API.  Results are cached on disk, so an offline run keeps
# working and the catalogue is refreshed at most once a day.
_tmdb_key_state = {"value": "", "at": 0.0}


def _tmdb_api_key():
    """Find a TMDB API key without storing one in the repository.

    Order: ``TMDB_API_KEY`` from the environment, then the key bundled with
    the installed Lampa player.  The player is already the metadata source
    for the UI, so reusing its key keeps the installer free of secrets.
    """
    env_key = (os.environ.get("TMDB_API_KEY") or "").strip()
    if env_key:
        return env_key
    now = time.time()
    if _tmdb_key_state["value"] and now - _tmdb_key_state["at"] < 3600:
        return _tmdb_key_state["value"]
    key = ""
    candidates = [
        BASE / "lampa" / "html" / "app.min.js",
        BASE / "lampa" / "html" / "plugins" / "modification.js",
    ]
    for path in candidates:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        # Lampa keeps `function key() { return '<32 hex>'; }` in its bundle.
        match = re.search(
            r"function\s+key\s*\(\s*\)\s*\{\s*return\s+['\"]([0-9a-f]{32})['\"]",
            text,
        )
        if not match:
            match = re.search(
                r"TMDB[\w$]*\.key\s*=\s*function\s*\(\s*\)\s*\{\s*return\s+"
                r"['\"]([0-9a-f]{32})['\"]",
                text,
            )
        if match:
            key = match.group(1)
            break
    _tmdb_key_state["value"] = key
    _tmdb_key_state["at"] = now
    if key:
        log.info("offline: using the TMDB key bundled with Lampa")
    return key


def _tmdb_get(path, params=None):
    key = _tmdb_api_key()
    if not key:
        raise RuntimeError("TMDB API key is not configured")
    query = {"api_key": key, "language": "ru-RU"}
    query.update(params or {})
    url = "%s/%s?%s" % (TMDB_BASE, path.lstrip("/"), urllib.parse.urlencode(query))
    request = urllib.request.Request(
        url, headers={"User-Agent": "media-offline/1.0"}
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.loads(response.read().decode("utf-8", "replace"))


_OFFLINE_TMDB_SKIP_TV_GENRES = {10763, 10764, 10766, 10767}  # news/reality/soap/talk


def _offline_tmdb_keep(row, kind):
    """Reject entries that are technically popular but useless as releases."""
    if not isinstance(row, dict) or row.get("adult"):
        return False
    if int(row.get("vote_count") or 0) < 50:
        return False
    today = time.strftime("%Y-%m-%d")
    release = str(row.get("release_date") or row.get("first_air_date") or "")
    if len(release) >= 10 and release > today:
        # Not released yet: no point searching trackers for it now.
        return False
    if kind == "series":
        genres = row.get("genre_ids") or []
        if any(
            str(value).isdigit() and int(value) in _OFFLINE_TMDB_SKIP_TV_GENRES
            for value in genres
        ):
            return False
    return True


def _offline_tmdb_page(path, kind, page=1):
    data = _tmdb_get(path, {"page": page})
    items = []
    for row in data.get("results") or []:
        if not _offline_tmdb_keep(row, kind):
            continue
        titles = []
        if kind == "series":
            titles = [row.get("name"), row.get("original_name")]
        else:
            titles = [row.get("title"), row.get("original_title")]
        popularity = float(row.get("popularity") or 0)
        if popularity <= 0:
            continue
        for title in titles:
            title = str(title or "").strip()
            if not _offline_norm(title):
                continue
            if title not in [item["query"] for item in items]:
                items.append({
                    "query": title,
                    "kind": kind,
                    "popularity": popularity,
                })
    return items


def offline_tmdb_queries(force=False, discover=True):
    """Return popular movie/series titles from TMDB, cached for a day."""
    now = time.time()
    cached = None
    try:
        data = json.loads(OFFLINE_QUERY_CACHE.read_text(encoding="utf-8"))
        if isinstance(data, dict) and isinstance(data.get("items"), list):
            cached = data
    except Exception:
        cached = None
    if not discover:
        return (cached or {}).get("items") or []
    if not force and cached and now - float(cached.get("fetched") or 0) < OFFLINE_QUERY_CACHE_TTL:
        return cached.get("items") or []
    if not _tmdb_api_key():
        return (cached or {}).get("items") or []

    endpoints = (
        ("movie/popular", "movies"),
        ("tv/popular", "series"),
        ("movie/top_rated", "movies"),
        ("tv/top_rated", "series"),
        ("trending/all/week", ""),
    )
    discovered = []
    seen = set()
    problems = []
    for path, kind in endpoints:
        pages = 2 if path != "trending/all/week" else 1
        for page in range(1, pages + 1):
            try:
                if path == "trending/all/week":
                    data = _tmdb_get(path, {"page": page})
                    rows = data.get("results") or []
                    batch = []
                    for row in rows:
                        if row.get("media_type") not in ("movie", "tv"):
                            continue
                        row_kind = "series" if row.get("media_type") == "tv" else "movies"
                        if not _offline_tmdb_keep(row, row_kind):
                            continue
                        titles = (
                            [row.get("name"), row.get("original_name")]
                            if row_kind == "series"
                            else [row.get("title"), row.get("original_title")]
                        )
                        popularity = float(row.get("popularity") or 0)
                        if popularity <= 0:
                            continue
                        for title in titles:
                            title = str(title or "").strip()
                            if _offline_norm(title):
                                batch.append({
                                    "query": title,
                                    "kind": row_kind,
                                    "popularity": popularity,
                                })
                else:
                    batch = _offline_tmdb_page(path, kind, page)
            except Exception as exc:
                problems.append("%s: %s" % (path, str(exc)[:80]))
                log.warning("offline TMDB %s failed: %s", path, exc)
                continue
            for item in batch:
                key = item["kind"] + "|" + _offline_norm(item["query"])
                if key in seen:
                    continue
                seen.add(key)
                discovered.append(item)
    if not discovered:
        # Keep the previous catalogue when TMDB is unreachable.
        return (cached or {}).get("items") or []
    discovered.sort(key=lambda item: float(item.get("popularity") or 0), reverse=True)
    OFFLINE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = OFFLINE_QUERY_CACHE.with_suffix(".tmp")
    tmp.write_text(
        json.dumps(
            {"fetched": now, "items": discovered},
            ensure_ascii=False,
            indent=0,
        ),
        encoding="utf-8",
    )
    os.replace(tmp, OFFLINE_QUERY_CACHE)
    log.info(
        "offline TMDB catalogue: %d titles (%d problems)",
        len(discovered), len(problems),
    )
    return discovered


def _offline_clean_query(text):
    """Turn a library folder name into a usable search query."""
    value = str(text or "")
    value = re.sub(r"[\[\(][^\]\)]*[\]\)]", " ", value)
    # Release names often use dots/underscores as separators
    # ("Mr.Robot.WEB-DL.1080p"), while real titles may contain them
    # ("Steins;Gate").  Only the plain separators are normalised.
    value = value.replace(".", " ").replace("_", " ")
    value = re.sub(r"\b(?:19|20)\d{2}\b", " ", value)
    value = re.sub(
        r"(?i)\b(?:2160p|1080p|720p|480p|web[- ]?dl(?:rip)?|webrip|"
        r"bdrip|brrip|bluray|bdremux|remux|hdtv(?:rip)?|x264|x265|"
        r"h\.?264|h\.?265|hevc|avc|hdr10?|dv|ddp?\d?(?:\.\d)?|aac|"
        r"ac3|dts|truehd|atmos)\b",
        " ",
        value,
    )
    # A series folder may add season/episode markers after the title.
    value = re.split(
        r"(?i)\b(?:сезон|season|s\d{1,2}(?:e\d{1,3})?)\b", value
    )[0]
    value = re.sub(r"\s+", " ", value).strip(" -_.,:/")
    return value[:120]


def _offline_library_queries():
    """Names of the local library folders, used as refresh queries."""
    queries = []
    for base in (MOVIES, SERIES):
        try:
            entries = sorted(base.iterdir())
        except OSError:
            continue
        for item in entries:
            if not item.is_dir() or item.name.startswith("."):
                continue
            cleaned = _offline_clean_query(item.name)
            if cleaned and _offline_norm(cleaned):
                queries.append(cleaned)
    return queries


def offline_query_pool(config=None, discover=True):
    """Custom queries first, then TMDB popularity, then the local library."""
    config = config or offline_load_config()
    custom = [
        part.strip()
        for part in re.split(r"[,;\n]+", str(config.get("queries") or ""))
        if part.strip()
    ]
    pool = []
    seen = set()

    def add(query, kind="", popularity=0.0):
        key = (kind or "") + "|" + _offline_norm(query)
        if not _offline_norm(query) or key in seen:
            return
        seen.add(key)
        pool.append({
            "query": query,
            "kind": kind,
            "popularity": float(popularity or 0),
        })

    for value in custom:
        add(value)
    try:
        tmdb_items = offline_tmdb_queries(discover=discover)
        movies = [item for item in tmdb_items if (item.get("kind") or "") == "movies"]
        series = [item for item in tmdb_items if (item.get("kind") or "") == "series"]
        others = [
            item for item in tmdb_items
            if (item.get("kind") or "") not in ("movies", "series")
        ]
        # Interleave movies and series so an early run is not a wall of TV
        # shows just because TMDB's series popularity numbers are higher.
        for index in range(max(len(movies), len(series))):
            if index < len(movies):
                item = movies[index]
                add(item.get("query"), item.get("kind") or "", item.get("popularity") or 0)
            if index < len(series):
                item = series[index]
                add(item.get("query"), item.get("kind") or "", item.get("popularity") or 0)
        for item in others:
            add(item.get("query"), item.get("kind") or "", item.get("popularity") or 0)
    except Exception as exc:
        log.warning("offline TMDB catalogue failed: %s", exc)
    for value in _offline_library_queries():
        add(value)
    return pool


def _offline_title_matches(title, query):
    """True when a release title looks like the searched title.

    Only used to attach a TMDB popularity score: a search for "Дюна" also
    returns unrelated releases, and those must not inherit its rank.
    """
    have = _offline_norm(title).split()
    need = [token for token in _offline_norm(query).split() if len(token) >= 2]
    if not need or not have:
        return False
    for token in need:
        if token in have:
            continue
        hit = False
        for word in have:
            if (len(token) >= 4 and len(word) >= 4 and
                    (word.startswith(token[:4]) or token.startswith(word[:4]))):
                hit = True
                break
        if not hit:
            return False
    return True


def offline_harvest():
    """Build our own offline dump by searching a rotating set of titles.

    Unlike :func:`offline_refresh_from_jackett`, which sweeps the latest
    releases of two categories, this walks through real movie/series titles.
    The cursor in ``query_index`` makes every run continue where the previous
    one stopped, so the whole pool is covered over time without hammering the
    indexers with the same queries.
    """
    key = jackett_api_key()
    if not key:
        raise RuntimeError("Jackett API key is not configured")
    config = offline_load_config()
    pool = offline_query_pool(config)
    started = time.time()
    offline_save_config({"last_attempt": started})
    _offline_job_update(
        running=True, phase="harvest", source="harvest", processed=0,
        imported=0, skipped=0, started=started, finished=0.0, error="",
        result="",
    )
    log.info("offline harvest started")
    if not pool:
        # Nothing to search: fall back to the category sweep.
        return offline_refresh_from_jackett()

    per_run = max(1, min(60, int(config.get("queries_per_run") or 12)))
    start = int(config.get("query_index") or 0) % len(pool)
    chosen = [pool[(start + i) % len(pool)] for i in range(min(per_run, len(pool)))]
    limit = max(20, min(500, int(config.get("limit") or 200)))
    total = 0
    processed = 0
    problems = []
    conn = _offline_conn()
    try:
        for item in chosen:
            query = item["query"]
            popularity = float(item.get("popularity") or 0)
            url = (
                "%s/api/v2.0/indexers/all/results/torznab/api?" % JACKETT_BASE
            ) + urllib.parse.urlencode({
                "apikey": key,
                "t": "search",
                "q": query,
                "cat": "2000,5000",
                "limit": limit,
            })
            request = urllib.request.Request(
                url, headers={"User-Agent": "media-offline/1.0"}
            )
            _offline_job_update(source=query)
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    text = response.read().decode("utf-8", "replace")
            except Exception as exc:
                # One bad query must not abort the whole run.
                problems.append("%s: %s" % (query, str(exc)[:100]))
                log.warning("offline harvest %r failed: %s", query, exc)
                continue
            blocks = TORZNAB_ITEM_RE.findall(text)
            processed += len(blocks)
            entries = _offline_parse_torznab(blocks)
            kind = item.get("kind") or ""
            if popularity > 0 or kind in ("movies", "series"):
                for entry in entries:
                    if not _offline_title_matches(entry.get("title"), query):
                        continue
                    if popularity > 0:
                        entry["popularity"] = popularity
                    # The TMDB query knows whether the title is a movie or a
                    # series; some indexers tag a release with both 2xxx and
                    # 5xxx, so trust the catalogue over the ambiguous tags.
                    if kind in ("movies", "series"):
                        entry["category"] = kind
            total += _offline_upsert(conn, entries)
            _offline_job_update(
                processed=processed, imported=total,
                skipped=max(0, processed - total),
            )
            # Be gentle with the indexers between queries.
            time.sleep(0.2)
    finally:
        conn.close()

    next_index = (start + len(chosen)) % len(pool)
    message = "Своя база: %d запросов, добавлено/обновлено %d" % (
        len(chosen), total,
    )
    if problems:
        message += " (ошибок: %d)" % len(problems)
    offline_save_config({
        "last_run": time.time(),
        "last_attempt": time.time(),
        "last_result": message,
        "query_index": next_index,
    })
    if config.get("auto_dump"):
        try:
            offline_dump()
        except Exception as exc:
            log.warning("offline harvest dump failed: %s", exc)
            problems.append("dump: %s" % str(exc)[:100])
    _offline_job_update(
        running=False, phase="done", source="harvest",
        processed=processed, imported=total,
        skipped=max(0, processed - total),
        finished=time.time(), result=message,
        error="; ".join(problems[:3]),
    )
    log.info("offline harvest finished: %d queries, %d entries", len(chosen), total)
    return {"queries": len(chosen), "processed": processed, "imported": total,
            "problems": problems}


def offline_refresh_from_jackett():
    """Pull popular movie/series releases from Jackett into the offline index."""
    key = jackett_api_key()
    if not key:
        raise RuntimeError("Jackett API key is not configured")
    config = offline_load_config()
    pages = max(1, min(20, int(config.get("pages") or 1)))
    limit = max(20, min(500, int(config.get("limit") or 200)))
    started = time.time()
    offline_save_config({"last_attempt": started})
    _offline_job_update(
        running=True, phase="jackett", source="jackett", processed=0,
        imported=0, skipped=0, started=started, finished=0.0, error="",
        result="",
    )
    log.info("offline Jackett refresh started")
    total = 0
    processed = 0
    problems = []
    try:
        conn = _offline_conn()
        try:
            for category_code, category_name in (("2000", "movies"), ("5000", "series")):
                for page in range(pages):
                    url = (
                        "%s/api/v2.0/indexers/all/results/torznab/api?"
                        % JACKETT_BASE
                    ) + urllib.parse.urlencode({
                        "apikey": key,
                        "t": "search",
                        "cat": category_code,
                        "limit": limit,
                        "offset": page * limit,
                    })
                    request = urllib.request.Request(
                        url, headers={"User-Agent": "media-offline/1.0"}
                    )
                    try:
                        with urllib.request.urlopen(request, timeout=120) as response:
                            text = response.read().decode("utf-8", "replace")
                    except Exception as exc:
                        # A slow or empty category must not abort the other one:
                        # keep whatever was already indexed and move on.
                        problems.append("%s: %s" % (category_name, str(exc)[:120]))
                        log.warning(
                            "offline Jackett %s page %d failed: %s",
                            category_name, page, exc,
                        )
                        break
                    blocks = TORZNAB_ITEM_RE.findall(text)
                    processed += len(blocks)
                    entries = _offline_parse_torznab(blocks, category_name)
                    total += _offline_upsert(conn, entries)
                    _offline_job_update(
                        processed=processed, imported=total,
                        skipped=max(0, processed - total),
                    )
                    if len(blocks) < limit:
                        break
        finally:
            conn.close()
        message = "Из Jackett добавлено/обновлено %d" % total
        if problems:
            message += " (частично: %s)" % "; ".join(problems[:3])
        offline_save_config({
            "last_run": time.time(),
            "last_attempt": time.time(),
            "last_result": message,
        })
        _offline_job_update(
            running=False, phase="done", processed=processed,
            imported=total, skipped=max(0, processed - total),
            finished=time.time(), result=message,
            error="; ".join(problems[:3]),
        )
        log.info("offline Jackett refresh finished: %d entries", total)
        return {"processed": processed, "imported": total, "problems": problems}
    except Exception as exc:
        offline_save_config({
            "last_attempt": time.time(),
            "last_result": "Ошибка: %s" % str(exc)[:300],
        })
        _offline_job_update(
            running=False, phase="error", finished=time.time(),
            error=str(exc)[:500],
        )
        log.warning("offline Jackett refresh failed: %s", exc)
        raise


def _offline_start(phase, target, *args, **kwargs):
    with OFFLINE_LOCK:
        if OFFLINE_JOBS.get("running"):
            return False
        OFFLINE_JOBS.update({
            "running": True, "phase": phase, "source": str(target or ""),
            "processed": 0, "imported": 0, "skipped": 0,
            "started": time.time(), "finished": 0.0, "error": "", "result": "",
        })

    def worker():
        try:
            if phase == "harvest":
                offline_harvest()
            elif phase == "jackett":
                offline_refresh_from_jackett()
            elif phase == "dump":
                offline_dump()
            elif phase == "url":
                offline_import_url(target)
            else:
                offline_import_path(target, delete_after=kwargs.get("delete_after", False))
        except Exception:
            pass

    threading.Thread(target=worker, daemon=True).start()
    return True


def offline_search(query, kind="", limit=60):
    tokens = _offline_norm(query).split()[:8]
    where = []
    params = []
    if kind in ("movies", "series"):
        where.append("category = ?")
        params.append(kind)
    for token in tokens:
        where.append("title_norm LIKE ?")
        params.append("%" + token + "%")
    sql = (
        "SELECT id, title, info_hash, magnet, forum_name, category, size, "
        "seeders, leechers, downloads, registered FROM releases"
    )
    if where:
        sql += " WHERE " + " AND ".join(where)
    sql += " ORDER BY popularity DESC, seeders DESC, downloads DESC, registered DESC, title LIMIT ?"
    params.append(max(1, min(500, int(limit or 60))))
    conn = _offline_conn()
    try:
        rows = conn.execute(sql, params).fetchall()
    finally:
        conn.close()
    return [dict(row) for row in rows]


def offline_status():
    config = offline_load_config()
    conn = _offline_conn()
    generic_forums = {
        "фильмы", "сериалы", "кино", "видео", "мультфильмы", "тв",
        "movies", "series", "movie", "film", "films", "video", "tv",
        "фильм", "сериал",
    }
    trackers = []
    try:
        total = conn.execute("SELECT COUNT(*) FROM releases").fetchone()[0]
        movies = conn.execute(
            "SELECT COUNT(*) FROM releases WHERE category='movies'"
        ).fetchone()[0]
        series = conn.execute(
            "SELECT COUNT(*) FROM releases WHERE category='series'"
        ).fetchone()[0]
        updated = conn.execute("SELECT MAX(updated) FROM releases").fetchone()[0] or 0
        for row in conn.execute(
            "SELECT forum_name, COUNT(*) AS hits FROM releases "
            "WHERE forum_name IS NOT NULL AND forum_name != '' "
            "GROUP BY forum_name ORDER BY hits DESC LIMIT 16"
        ):
            name = str(row["forum_name"] or "").strip()
            if not name or _offline_norm(name) in generic_forums:
                continue
            trackers.append(name)
            if len(trackers) >= 6:
                break
    finally:
        conn.close()
    try:
        db_size = OFFLINE_DB.stat().st_size
    except OSError:
        db_size = 0
    job = _offline_job_state()
    interval = max(1, int(config.get("interval_hours") or 24))
    last_run = float(config.get("last_run") or 0)
    next_run = (last_run + interval * 3600) if last_run else 0
    pool = offline_query_pool(config, discover=False)
    tmdb_items = offline_tmdb_queries(discover=False)
    tmdb_updated = 0
    try:
        cache = json.loads(OFFLINE_QUERY_CACHE.read_text(encoding="utf-8"))
        tmdb_updated = float(cache.get("fetched") or 0)
    except Exception:
        pass
    try:
        indexers = len(enabled_indexers())
    except Exception:
        indexers = 0
    return {
        "enabled": bool(config.get("enabled")),
        "interval_hours": interval,
        "mode": str(config.get("mode") or "harvest"),
        "queries_per_run": int(config.get("queries_per_run") or 12),
        "auto_dump": bool(config.get("auto_dump")),
        "query_index": int(config.get("query_index") or 0),
        "query_pool": len(pool),
        "tmdb_queries": len(tmdb_items),
        "tmdb_updated": tmdb_updated,
        "custom_queries": len([
            part for part in re.split(
                r"[,;\n]+", str(config.get("queries") or "")
            ) if part.strip()
        ]),
        "pages": int(config.get("pages") or 1),
        "limit": int(config.get("limit") or 200),
        "total": total,
        "movies": movies,
        "series": series,
        "trackers": trackers,
        "indexers": indexers,
        "db_size": db_size,
        "updated": updated,
        "last_run": last_run,
        "next_run": next_run,
        "last_result": config.get("last_result") or "",
        "last_dump": float(config.get("last_dump") or 0),
        "dump_ready": OFFLINE_DUMP_PATH.exists(),
        "job": job,
    }


def offline_dump():
    """Write a popularity-ordered XML snapshot of the offline index."""
    import xml.sax.saxutils as saxutils

    _offline_job_update(
        running=True, phase="dump", source="dump", processed=0,
        imported=0, skipped=0, started=time.time(), finished=0.0,
        error="", result="",
    )
    OFFLINE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = OFFLINE_DUMP_PATH.with_suffix(".xml.tmp")
    count = 0
    conn = _offline_conn()
    try:
        rows = conn.execute(
            "SELECT id, title, info_hash, forum_id, forum_name, category, size, "
            "seeders, leechers, downloads, registered, popularity FROM releases "
            "WHERE category IN ('movies', 'series') "
            "ORDER BY popularity DESC, seeders DESC, downloads DESC, "
            "registered DESC, title"
        )
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write('<?xml version="1.0" encoding="UTF-8"?>\n<torrents>\n')
            for row in rows:
                count += 1
                title = saxutils.escape(str(row["title"] or ""))
                forum = saxutils.escape(str(row["forum_name"] or ""))
                registered = int(row["registered"] or 0)
                stamp = time.strftime("%Y-%m-%d %H:%M", time.localtime(registered)) if registered else ""
                fh.write(
                    '<torrent id=%s registred_at=%s size="%d">\n'
                    '<torrent hash="%s" tracker_id="0"/>\n'
                    '<forum id=%s>%s</forum>\n'
                    "<title>%s</title>\n"
                    "</torrent>\n"
                    % (
                        saxutils.quoteattr(str(row["id"] or "")),
                        saxutils.quoteattr(stamp),
                        int(row["size"] or 0),
                        saxutils.escape(str(row["info_hash"] or "")),
                        saxutils.quoteattr(str(row["forum_id"] or "")),
                        forum,
                        title,
                    )
                )
            fh.write("</torrents>\n")
        os.replace(tmp, OFFLINE_DUMP_PATH)
    finally:
        conn.close()
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
    offline_save_config({"last_dump": time.time()})
    message = "Выгружено %d раздач" % count
    _offline_job_update(
        running=False, phase="done", processed=count, imported=count,
        finished=time.time(), result=message,
    )
    log.info("offline dump finished: %d entries", count)
    return {"count": count, "path": str(OFFLINE_DUMP_PATH)}


def offline_scheduler():
    time.sleep(20)
    while True:
        try:
            config = offline_load_config()
            if config.get("enabled") and not _offline_job_state().get("running"):
                interval = max(1, int(config.get("interval_hours") or 24)) * 3600
                last_run = float(config.get("last_run") or 0)
                last_attempt = float(config.get("last_attempt") or 0)
                now = time.time()
                if now - last_run >= interval and now - last_attempt >= 900:
                    phase = (
                        "jackett"
                        if str(config.get("mode") or "harvest") == "category"
                        else "harvest"
                    )
                    _offline_start(phase, phase)
                    for _ in range(1800):
                        if not _offline_job_state().get("running"):
                            break
                        time.sleep(1)
        except Exception as exc:
            log.warning("offline scheduler: %s", exc)
        time.sleep(60)


def _offline_torznab_item(row):
    published = int(row.get("registered") or 0) or int(row.get("updated") or 0)
    pub_date = time.strftime("%a, %d %b %Y %H:%M:%S +0000", time.gmtime(published))
    size = int(row.get("size") or 0)
    magnet = _xml_escape(row.get("magnet") or "")
    seeders = int(row.get("seeders") or 0)
    peers = int(row.get("leechers") or 0)
    category = "5000" if row.get("category") == "series" else "2000"
    return (
        "<item>"
        "<title>%s</title>"
        '<guid isPermaLink="false">offline-%s</guid>'
        "<link>%s</link>"
        '<enclosure url="%s" length="%d" type="application/x-bittorrent" />'
        "<pubDate>%s</pubDate>"
        "<size>%d</size>"
        '<torznab:attr name="seeders" value="%d" />'
        '<torznab:attr name="peers" value="%d" />'
        '<torznab:attr name="category" value="%s" />'
        '<torznab:attr name="magneturl" value="%s" />'
        '<jackettindexer id="offline">Офлайн XML</jackettindexer>'
        "</item>"
    ) % (
        _cdata(row.get("title") or ""),
        _xml_escape(row.get("id") or ""),
        magnet, magnet, size, pub_date, size, seeders, peers, category, magnet,
    )


def offline_torznab(query, kind="", limit=60):
    rows = offline_search(query, kind, limit)
    body = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<rss version="2.0" '
        'xmlns:torznab="http://torznab.com/schemas/2015/feed">\n'
        "<channel>\n<title>media-offline</title>\n"
        + "\n".join(_offline_torznab_item(row) for row in rows)
        + "\n</channel>\n</rss>\n"
    ).encode("utf-8")
    return body


def offline_results(query, kind="", limit=60):
    now_ms = int(time.time() * 1000)
    items = []
    for row in offline_search(query, kind, limit):
        published = int(row.get("registered") or 0)
        items.append({
            "Title": row.get("title") or "",
            "Tracker": "Офлайн XML",
            "Size": int(row.get("size") or 0),
            "PublishDate": time.strftime(
                "%Y-%m-%d %H:%M", time.localtime(published)
            ) if published else "",
            "PublisTime": published,
            "Seeders": int(row.get("seeders") or 0),
            "Peers": int(row.get("leechers") or 0),
            "MagnetUri": row.get("magnet") or "",
            "Link": row.get("magnet") or "",
            "CategoryDesc": "Сериал" if row.get("category") == "series" else "Фильм",
            "hash": row.get("info_hash") or row.get("id") or "",
            "viewed": 0,
            "checked_at": now_ms,
            "source_rank": 900,
            "offline": True,
        })
    return items


_subtitle_jobs = {}
_subtitle_failed = {}
_subtitle_lock = threading.Lock()
_mkv_track_cache = {}


def _subtitle_format(stream):
    """Return (extension, ffmpeg format, content type) for a text subtitle.

    Image-based tracks (PGS/VobSub) cannot be turned into WebVTT/SRT text, so
    they are skipped instead of making the player wait for a file that will
    never appear.
    """
    codec = str((stream or {}).get("codec") or "").lower()
    if codec in ("ass", "ssa"):
        return "ass", "ass", "text/x-ass"
    if codec in ("webvtt", "vtt"):
        return "vtt", "webvtt", "text/vtt"
    if codec in (
        "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub",
        "dvdsub", "pgssub",
    ):
        return None
    return "srt", "srt", "text/plain"


def subtitle_cache_key(path):
    """Stable cache key for a source file, shared by every caller.

    HLS sessions change whenever the audio track changes, but the embedded
    subtitles do not.  Keying extraction by the file itself means one slow
    MKV scan is reused instead of repeated for every session.
    """
    path = Path(path)
    try:
        stat = path.stat()
        stamp = "%s|%s|%s" % (path, stat.st_size, stat.st_mtime)
    except OSError:
        stamp = str(path)
    return hashlib.sha1(stamp.encode("utf-8")).hexdigest()[:20]


def _subtitle_target(key, index, ext):
    return SUBTITLE_DIR / key / ("sub_%d.%s" % (int(index), ext))


def _subtitle_ready(target):
    try:
        return bool(target.is_file() and target.stat().st_size > 0)
    except OSError:
        return False


def _subtitle_env():
    """mkvextract aborts on hosts with an unset or invalid locale."""
    env = dict(os.environ)
    env["LC_ALL"] = "C.UTF-8"
    env["LANG"] = "C.UTF-8"
    return env


def _subtitle_priority(command):
    """Keep a long subtitle scan from competing with playback transcoding."""
    ionice = shutil.which("ionice")
    nice = shutil.which("nice")
    if ionice:
        command = [ionice, "-c", "2", "-n", "7"] + command
    if nice:
        command = [nice, "-n", "19"] + command
    return command


def _mkv_track_id(source, stream):
    """Map ffprobe's stream index to the track id mkvextract expects.

    ffprobe numbers all streams in container order, while mkvextract uses the
    Matroska track id.  mkvmerge reports both in the same order, so the
    position in its track list is the mapping.  Anything unexpected returns
    None and the caller falls back to ffmpeg.
    """
    if not (MKVEXTRACT and MKVMERGE):
        return None
    source = Path(source)
    if source.suffix.lower() not in (".mkv", ".mka", ".mks"):
        return None
    index = int(stream.get("index"))
    try:
        size, mtime = _file_stamp(source)
    except OSError:
        return None
    cache_key = (str(source), size, mtime)
    with _subtitle_lock:
        cached = _mkv_track_cache.get(cache_key)
    if cached is not None:
        return cached.get(index)
    mapping = {}
    try:
        proc = subprocess.run(
            [MKVMERGE, "-J", str(source)],
            capture_output=True, text=True, timeout=30, env=_subtitle_env(),
        )
        data = json.loads(proc.stdout or "{}")
        for position, track in enumerate(data.get("tracks") or []):
            try:
                mapping[position] = int(track.get("id"))
            except (TypeError, ValueError):
                continue
    except Exception as exc:
        log.debug("mkv track mapping failed for %s: %s", source, exc)
        mapping = {}
    with _subtitle_lock:
        if len(_mkv_track_cache) > 128:
            _mkv_track_cache.clear()
        _mkv_track_cache[cache_key] = mapping
    return mapping.get(index)


def _subtitle_worker(key, source, stream, target, fmt):
    index = int(stream.get("index"))
    part = target.with_name(target.stem + ".part" + target.suffix)
    commands = []
    track_id = _mkv_track_id(source, stream)
    if track_id is not None and fmt in ("srt", "ass"):
        # mkvextract needs the destination extension to match the codec.
        commands.append([
            MKVEXTRACT, "tracks", str(source), "%d:%s" % (track_id, str(part)),
        ])
    commands.append([
        FFMPEG, "-hide_banner", "-loglevel", "error", "-y",
        "-i", str(source), "-map", "0:%d" % index, "-f", fmt, str(part),
    ])
    success = False
    try:
        for number, command in enumerate(commands):
            try:
                if part.exists():
                    part.unlink()
            except OSError:
                pass
            try:
                result = subprocess.run(
                    _subtitle_priority(command),
                    capture_output=True, text=True, timeout=1200,
                    env=_subtitle_env(),
                )
            except Exception as exc:
                result = None
                log.debug("subtitle extractor %s failed: %s", number, exc)
            if (result is not None and result.returncode == 0 and
                    part.is_file() and part.stat().st_size > 0):
                os.replace(part, target)
                success = True
                log.info("subtitle: extracted %s track %s", key, index)
                return
            log.debug(
                "subtitle: extractor %s produced no data for %s track %s",
                number, key, index,
            )
        log.warning("subtitle: no data for %s track %s", key, index)
    finally:
        try:
            if part.exists():
                part.unlink()
        except OSError:
            pass
        with _subtitle_lock:
            job_key = (key, index)
            _subtitle_jobs.pop(job_key, None)
            if success:
                _subtitle_failed.pop(job_key, None)
            else:
                # Do not launch another full scan on every 4-second poll when
                # the track genuinely cannot be extracted.
                _subtitle_failed[job_key] = time.time()


def start_subtitle_extract(key, source, stream):
    """Start extracting *stream* in the background and return its target.

    ``key`` is accepted for callers that already have an HLS session, but the
    cache is keyed by the source file so switching audio tracks does not
    launch a second full scan of the same video.
    """
    spec = _subtitle_format(stream)
    if not spec:
        return None
    ext, fmt, _content_type = spec
    cache = subtitle_cache_key(source)
    try:
        _subtitle_target(cache, 0, ext).parent.mkdir(parents=True, exist_ok=True)
    except OSError:
        pass
    target = _subtitle_target(cache, stream.get("index"), ext)
    if _subtitle_ready(target):
        return target
    job_key = (cache, int(stream.get("index")))
    with _subtitle_lock:
        if job_key in _subtitle_jobs:
            return target
        failed_at = _subtitle_failed.get(job_key)
        if failed_at and time.time() - failed_at < 600:
            return target
        _subtitle_jobs[job_key] = True
    threading.Thread(
        target=_subtitle_worker,
        args=(cache, Path(source), stream, target, fmt),
        daemon=True,
        name="sub-extract",
    ).start()
    return target


def wait_subtitle(key, source, stream, timeout=8.0):
    """Start a background extraction and wait only for the common small-file
    case.  A 4K remux can take minutes, so the player polls /subtitle?warm=1
    instead of holding a request open past its own timeout."""
    target = start_subtitle_extract(key, source, stream)
    if not target:
        return None
    cache = subtitle_cache_key(source)
    deadline = time.time() + max(0.0, timeout)
    while time.time() < deadline:
        if _subtitle_ready(target):
            return target
        with _subtitle_lock:
            running = (cache, int(stream.get("index"))) in _subtitle_jobs
        if not running:
            break
        time.sleep(0.5)
    return target if _subtitle_ready(target) else None


class Handler(BaseHTTPRequestHandler):
    server_version = "media-api/1.0"

    def log_message(self, fmt, *args):
        log.info("%s - %s", self.address_string(), fmt % args)

    def cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")

    def send_json(self, code, payload):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.cors()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_xml(self, code, data):
        self.send_response(code)
        self.cors()
        self.send_header("Content-Type", "application/xml; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            raise ValueError("request too large")
        return self.rfile.read(length) if length else b""

    def save_body(self, target):
        """Stream an upload straight to disk without buffering it in memory."""
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            raise ValueError("empty upload")
        if length > OFFLINE_UPLOAD_LIMIT:
            raise ValueError("upload is too large")
        target = Path(target)
        target.parent.mkdir(parents=True, exist_ok=True)
        remaining = length
        with open(target, "wb") as fh:
            while remaining > 0:
                chunk = self.rfile.read(min(1024 * 1024, remaining))
                if not chunk:
                    break
                fh.write(chunk)
                remaining -= len(chunk)
        return length

    def send_file(self, path, content_type):
        """Serve a file with byte-range support (used for HLS segments)."""
        path = Path(path)
        size = path.stat().st_size
        start = 0
        end = size - 1
        code = 200
        range_header = self.headers.get("Range") or ""
        if range_header:
            match = re.match(r"bytes=(\d*)-(\d*)\s*$", range_header.strip(), re.I)
            if match:
                first, last = match.group(1), match.group(2)
                if first:
                    start = int(first)
                    if last:
                        end = int(last)
                elif last:
                    length = int(last)
                    start = max(0, size - length)
                if start >= size or end < start:
                    self.send_response(416)
                    self.cors()
                    self.send_header("Content-Range", "bytes */%d" % size)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                end = min(end, size - 1)
                code = 206
        length = max(0, end - start + 1)
        self.send_response(code)
        self.cors()
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "no-cache")
        if code == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        try:
            with open(path, "rb") as fh:
                fh.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = fh.read(min(256 * 1024, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def auth_token(self):
        header = self.headers.get("Authorization") or ""
        if header.lower().startswith("bearer "):
            return header[7:].strip()
        return ""

    def require_auth(self):
        if not token_valid(self.auth_token()):
            self.send_json(401, {"ok": False, "error": "unauthorized"})
            return False
        return True

    def do_OPTIONS(self):
        self.send_response(204)
        self.cors()
        self.end_headers()

    def handle_stream(self, head=False):
        parsed = urllib.parse.urlparse(self.path)
        query = urllib.parse.parse_qs(parsed.query)
        token = (query.get("token") or [""])[0] or self.auth_token()
        if not token_valid(token):
            self.send_json(401, {"ok": False, "error": "unauthorized"})
            return
        kind = (query.get("type") or [""])[0]
        name = (query.get("name") or [""])[0]
        try:
            root, _canonical = library_root(kind)
            path = root.joinpath(*_rel_parts(name))
            resolved = path.resolve()
            root_resolved = root.resolve()
            if resolved != root_resolved and root_resolved not in resolved.parents:
                raise ValueError("path outside library")
            if not path.is_file():
                raise ValueError("not found")
            suffix = path.suffix.lower()
            if suffix not in VIDEO_EXT and suffix not in SUB_EXT:
                raise ValueError("unsupported file")
            size = path.stat().st_size
        except ValueError as exc:
            self.send_json(404, {"ok": False, "error": str(exc)[:120]})
            return
        except OSError:
            self.send_json(404, {"ok": False, "error": "not found"})
            return

        start = 0
        end = size - 1
        code = 200
        range_header = self.headers.get("Range") or ""
        if range_header:
            match = re.match(r"bytes=(\d*)-(\d*)\s*$", range_header.strip(), re.I)
            if match:
                first, last = match.group(1), match.group(2)
                if first:
                    start = int(first)
                    if last:
                        end = int(last)
                elif last:
                    length = int(last)
                    start = max(0, size - length)
                if start >= size or end < start:
                    self.send_response(416)
                    self.cors()
                    self.send_header("Content-Range", "bytes */%d" % size)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                end = min(end, size - 1)
                code = 206

        length = max(0, end - start + 1)
        self.send_response(code)
        self.cors()
        self.send_header("Content-Type", STREAM_TYPES.get(suffix, "application/octet-stream"))
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "no-cache")
        self.send_header(
            "Content-Disposition",
            "inline; filename*=UTF-8''" + urllib.parse.quote(path.name),
        )
        if code == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        if head:
            return

        try:
            with open(path, "rb") as fh:
                fh.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = fh.read(min(256 * 1024, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_HEAD(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/") or "/"
        if path == "/stream":
            self.handle_stream(head=True)
            return
        self.send_response(404)
        self.cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/") or "/"
        if path in ("/torznab", "/torznab/api", "/api"):
            query = (urllib.parse.parse_qs(parsed.query).get("q") or [""])[0]
            self.send_xml(200, aggregate_torznab(query))
            return
        if path == "/health":
            qbt_ok = False
            try:
                Qbt().info()
                qbt_ok = True
            except Exception:
                pass
            free = shutil.disk_usage(INCOMING if INCOMING.exists() else BASE).free
            self.send_json(200, {
                "ok": True,
                "qbt": qbt_ok,
                "incoming_free_gb": round(free / (1024 ** 3), 1),
                "torznab_indexers": len(enabled_indexers()),
                "jackett_public": JACKETT_PUBLIC,
                "meta_search": META_SEARCH_BASE,
                "indexer_failures": {name: count for name, (_, count) in _indexer_failures.items()},
            })
            return
        if path in ("/healthz", "/ping"):
            # Fast liveness check: do not touch qBittorrent or Jackett, so a
            # slow or stopped client cannot make media-api look down.
            self.send_json(200, {"ok": True})
            return
        if path in ("/offline", "/offline/status"):
            if not self.require_auth():
                return
            self.send_json(200, {"ok": True, **offline_status()})
            return
        if path == "/offline/results":
            query = urllib.parse.parse_qs(parsed.query)
            search = (query.get("q") or [""])[0]
            kind = (query.get("type") or [""])[0]
            limit = int((query.get("limit") or ["60"])[0] or 60)
            self.send_json(200, {
                "ok": True,
                "results": offline_results(search, kind, limit),
            })
            return
        if path == "/offline/torznab":
            query = urllib.parse.parse_qs(parsed.query)
            search = (query.get("q") or [""])[0]
            kind = (query.get("type") or [""])[0]
            limit = int((query.get("limit") or ["60"])[0] or 60)
            self.send_xml(200, offline_torznab(search, kind, limit))
            return
        if path == "/offline/dump":
            if not self.require_auth():
                return
            if not OFFLINE_DUMP_PATH.exists():
                self.send_json(404, {"ok": False, "error": "dump is not ready"})
                return
            self.send_file(OFFLINE_DUMP_PATH, "application/xml; charset=utf-8")
            return
        if path == "/probe":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            name = (query.get("name") or [""])[0]
            try:
                target, _canonical = resolve_library_item(kind, name)
                if not target.is_file() or target.suffix.lower() not in VIDEO_EXT:
                    raise ValueError("not a video file")
                result = media_compatibility(target)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path in ("/player", "/player/"):
            try:
                body = PLAYER_HTML.read_bytes()
            except OSError:
                self.send_json(404, {"ok": False, "error": "player.html is missing"})
                return
            self.send_response(200)
            self.cors()
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(body)
            return
        if path in ("/hls.js", "/player/hls.js"):
            try:
                body = HLSJS_PATH.read_bytes()
            except OSError:
                self.send_json(404, {"ok": False, "error": "hls.js is missing"})
                return
            self.send_response(200)
            self.cors()
            self.send_header("Content-Type", "application/javascript; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "public, max-age=86400")
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/hls/prepare":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            name = (query.get("name") or [""])[0]
            try:
                target, _canonical = resolve_library_item(kind, name)
                if not target.is_file() or target.suffix.lower() not in VIDEO_EXT:
                    raise ValueError("not a video file")
                vod = (query.get("vod") or ["0"])[0].lower() in ("1", "true", "yes", "on")
                width = _query_int(query, "width")
                if vod:
                    key, meta = ensure_hls_vod_job(
                        target, _query_int(query, "audio"), width
                    )
                else:
                    key, meta = ensure_hls_job(
                        target,
                        _query_int(query, "audio"),
                        _query_mode(query),
                        _query_float(query, "start"),
                        width,
                    )
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {
                "ok": True,
                "key": key,
                "start": meta.get("start", 0),
                "duration": meta.get("duration", 0),
                "window": meta.get("window", 0),
                "segment": meta.get("segment", TRANSCODE_SEGMENT),
                "audio_index": meta.get("audio_index"),
                "audio": meta.get("audio") or [],
                "subtitles": meta.get("subtitles") or [],
                "mode": meta.get("mode"),
                "width": meta.get("width"),
                "video": meta.get("video"),
                "vod": bool(meta.get("vod")),
            })
            return
        if path in ("/hls", "/hls/index.m3u8"):
            query = urllib.parse.parse_qs(parsed.query)
            token = (query.get("token") or [""])[0] or self.auth_token()
            if not token_valid(token):
                self.send_json(401, {"ok": False, "error": "unauthorized"})
                return
            try:
                key = (query.get("key") or [""])[0]
                if key:
                    if not re.match(r"^[0-9a-f]{20}$", key):
                        raise ValueError("bad key")
                    meta = _read_hls_meta(key)
                    if not meta:
                        raise ValueError("unknown key")
                else:
                    kind = (query.get("type") or ["movies"])[0]
                    name = (query.get("name") or [""])[0]
                    target, _canonical = resolve_library_item(kind, name)
                    if not target.is_file() or target.suffix.lower() not in VIDEO_EXT:
                        raise ValueError("not a video file")
                    vod = (query.get("vod") or ["0"])[0].lower() in (
                        "1", "true", "yes", "on"
                    )
                    if vod:
                        key, meta = ensure_hls_vod_job(
                            target, _query_int(query, "audio"), _query_int(query, "width")
                        )
                    else:
                        key, meta = ensure_hls_job(
                            target,
                            _query_int(query, "audio"),
                            _query_mode(query),
                            _query_float(query, "start"),
                            _query_int(query, "width"),
                        )
                if meta.get("vod"):
                    # The VOD playlist is complete before the first fragment
                    # exists; hls.js asks for init and then for the fragment
                    # it needs, so no window wait is necessary here.
                    ensure_hls_vod_job(
                        meta.get("source"),
                        meta.get("audio_index"),
                        meta.get("width"),
                    )
                else:
                    # Give ffmpeg a moment to write the first fragment.  The
                    # segment endpoint also waits, but having it ready here
                    # keeps hls.js from timing out on a cold start.
                    _wait_for_segment(key, 0, timeout=15.0)
                body = hls_playlist_text(key, token, meta)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            data = body.encode("utf-8")
            self.send_response(200)
            self.cors()
            self.send_header("Content-Type", "application/vnd.apple.mpegurl")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(data)
            return
        if path == "/hls/init":
            query = urllib.parse.parse_qs(parsed.query)
            token = (query.get("token") or [""])[0] or self.auth_token()
            if not token_valid(token):
                self.send_json(401, {"ok": False, "error": "unauthorized"})
                return
            key = (query.get("key") or [""])[0]
            if not re.match(r"^[0-9a-f]{20}$", key):
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            meta = _read_hls_meta(key)
            vod = bool(meta.get("vod"))
            if vod:
                # Starting a window also writes init.mp4.
                ensure_vod_segment(key, 0)
            init = _hls_dir(key) / "init.mp4"
            deadline = time.time() + 20.0
            while time.time() < deadline:
                try:
                    ready = (
                        init.is_file()
                        and init.stat().st_size > 0
                        and (vod or bool(_hls_produced(key)[1]))
                    )
                except OSError:
                    ready = False
                if ready:
                    break
                job = _hls_jobs.get(key)
                if job and job.get("proc") and job["proc"].poll() is not None:
                    break
                time.sleep(0.25)
            try:
                if not init.is_file():
                    raise ValueError("not found")
                self.send_file(init, "video/mp4")
            except (OSError, ValueError):
                self.send_json(404, {"ok": False, "error": "not found"})
            return
        if path == "/hls/status":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            key = (query.get("key") or [""])[0]
            try:
                if key:
                    if not re.match(r"^[0-9a-f]{20}$", key):
                        raise ValueError("bad key")
                    meta = _read_hls_meta(key)
                    if not meta:
                        raise ValueError("unknown key")
                else:
                    kind = (query.get("type") or ["movies"])[0]
                    name = (query.get("name") or [""])[0]
                    target, _canonical = resolve_library_item(kind, name)
                    if not target.is_file() or target.suffix.lower() not in VIDEO_EXT:
                        raise ValueError("not a video file")
                    meta = _hls_meta(
                        target,
                        None,
                        _query_int(query, "audio"),
                        _query_mode(query),
                        _query_float(query, "start"),
                    )
                    key = meta["key"]
                result = hls_status(key, meta)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path == "/hls/segment":
            query = urllib.parse.parse_qs(parsed.query)
            token = (query.get("token") or [""])[0] or self.auth_token()
            if not token_valid(token):
                self.send_json(401, {"ok": False, "error": "unauthorized"})
                return
            key = (query.get("key") or [""])[0]
            name = os.path.basename((query.get("name") or [""])[0])
            index_raw = (query.get("index") or [""])[0]
            if index_raw:
                try:
                    name = "seg_%05d.m4s" % int(index_raw)
                except (TypeError, ValueError):
                    name = ""
            if not re.match(r"^seg_\d{5}\.(?:m4s|ts)$", name) or not re.match(r"^[0-9a-f]{20}$", key):
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            meta = _read_hls_meta(key)
            if name.endswith(".m4s"):
                if meta.get("vod"):
                    segment = ensure_vod_segment(key, int(name[4:9]))
                else:
                    # ffmpeg writes the file before it is complete; wait until
                    # it is listed in ffmpeg's own playlist.  The custom player
                    # keeps seeks close to the encode head, so this is at most
                    # a few seconds for sequential playback.
                    segment = _wait_for_segment(key, int(name[4:9]), timeout=50.0)
            else:
                segment = _hls_dir(key) / name
                deadline = time.time() + 18.0
                while time.time() < deadline and not segment.is_file():
                    job = _hls_jobs.get(key)
                    if job and job.get("proc") and job["proc"].poll() is not None:
                        break
                    time.sleep(0.4)
            try:
                if not segment or not segment.is_file():
                    raise ValueError("not found")
                content_type = "video/iso.segment" if name.endswith(".m4s") else "video/mp2t"
                self.send_file(segment, content_type)
            except (OSError, ValueError):
                self.send_json(404, {"ok": False, "error": "not found"})
            return
        if path == "/hls/subtitle":
            query = urllib.parse.parse_qs(parsed.query)
            token = (query.get("token") or [""])[0] or self.auth_token()
            if not token_valid(token):
                self.send_json(401, {"ok": False, "error": "unauthorized"})
                return
            key = (query.get("key") or [""])[0]
            try:
                index = int((query.get("index") or [""])[0])
            except (TypeError, ValueError):
                index = -1
            if not re.match(r"^[0-9a-f]{20}$", key) or index < 0:
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            meta = _read_hls_meta(key)
            source = Path(meta.get("source") or "")
            streams = meta.get("subtitles") or []
            stream = None
            for item in streams:
                try:
                    if int(item.get("index")) == index:
                        stream = item
                        break
                except (TypeError, ValueError):
                    continue
            if not source.is_file() or not stream:
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            spec = _subtitle_format(stream)
            if not spec:
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            _ext, _fmt, content_type = spec
            target = wait_subtitle(key, source, stream, timeout=8.0)
            try:
                if not target:
                    raise ValueError("not found")
                self.send_file(target, content_type)
            except (OSError, ValueError):
                self.send_json(404, {"ok": False, "error": "not found"})
            return
        if path == "/subtitle":
            query = urllib.parse.parse_qs(parsed.query)
            # The browser requests subtitle tracks without an Authorization
            # header (same as /stream and /hls/subtitle), so accept the token
            # from the query string as well.
            token = (query.get("token") or [""])[0] or self.auth_token()
            if not token_valid(token):
                self.send_json(401, {"ok": False, "error": "unauthorized"})
                return
            kind = (query.get("type") or ["movies"])[0]
            name = (query.get("name") or [""])[0]
            try:
                index = int((query.get("index") or [""])[0])
            except (TypeError, ValueError):
                index = -1
            warm = (query.get("warm") or ["0"])[0].lower() in ("1", "true", "yes")
            try:
                target, _canonical = resolve_library_item(kind, name)
                if not target.is_file() or target.suffix.lower() not in VIDEO_EXT:
                    raise ValueError("not a video file")
                info = probe_media(target)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            stream = None
            for item in info.get("subtitles") or []:
                try:
                    if int(item.get("index")) == index:
                        stream = item
                        break
                except (TypeError, ValueError):
                    continue
            if not stream:
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            spec = _subtitle_format(stream)
            if not spec:
                self.send_json(404, {"ok": False, "error": "not found"})
                return
            _ext, _fmt, content_type = spec
            try:
                stat = target.stat()
                stamp = "%s|%s|%s" % (target, stat.st_size, stat.st_mtime)
            except OSError:
                stamp = str(target)
            key = hashlib.sha1(stamp.encode("utf-8")).hexdigest()[:20]
            if warm:
                start_subtitle_extract(key, target, stream)
                out = _subtitle_target(key, index, spec[0])
                with _subtitle_lock:
                    failed_at = _subtitle_failed.get((key, index))
                self.send_json(200, {
                    "ok": True,
                    "ready": _subtitle_ready(out),
                    "failed": bool(failed_at and time.time() - failed_at < 600),
                })
                return
            out = wait_subtitle(key, target, stream, timeout=8.0)
            try:
                if not out:
                    raise ValueError("not found")
                self.send_file(out, content_type)
            except (OSError, ValueError):
                self.send_json(404, {"ok": False, "error": "not found"})
            return
        if path == "/stream":
            self.handle_stream()
            return
        if path == "/library/browse":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            rel = (query.get("path") or [""])[0]
            try:
                result = library_browse(kind, rel)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path == "/library/folders":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            rel = (query.get("path") or [""])[0]
            try:
                result = library_folders(kind, rel)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path == "/library/seasons":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["series"])[0]
            rel = (query.get("path") or [""])[0]
            try:
                result = library_seasons(kind, rel)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, result)
            try:
                root, _canonical = library_root(kind)
                warm = []
                for season in (result.get("seasons") or {}).values():
                    for episode in (season.get("episodes") or []):
                        local = episode.get("_local") or {}
                        episode_rel = local.get("play_rel") or local.get("rel")
                        if episode_rel:
                            warm.append(root.joinpath(*_rel_parts(episode_rel)))
                if warm:
                    warm_probes(warm)
            except Exception:
                pass
            return
        if path == "/library/progress":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            rel = (query.get("name") or [""])[0]
            try:
                result = watch_progress_get(kind, rel)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, "progress": result})
            return
        if path == "/library/find":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            title = (query.get("title") or [""])[0]
            original_title = (query.get("original_title") or [""])[0]
            year = (query.get("year") or [""])[0]
            tmdbid = (query.get("tmdbid") or [""])[0]
            try:
                result = find_library_match(kind, title, original_title, year, tmdbid)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path == "/library/subtitles":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            name = (query.get("name") or [""])[0]
            try:
                result = library_subtitles(kind, name)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, **result})
            return
        if path == "/jobs":
            if not self.require_auth():
                return
            with _db_lock, db() as conn:
                rows = [
                    dict(row)
                    for row in conn.execute(
                        "SELECT * FROM jobs WHERE status IS NULL OR status != 'removed' "
                        "ORDER BY created_at DESC LIMIT 100"
                    ).fetchall()
                ]

            torrents = {
                str(item.get("hash", "")).lower(): item
                for item in qbt_info_cached()
            }
            for job in rows:
                torrent = torrents.get(str(job.get("hash", "")).lower())
                job["live"] = bool(torrent)
                if torrent:
                    try:
                        progress = round(float(torrent.get("progress") or 0) * 100, 1)
                    except (TypeError, ValueError):
                        progress = 0.0
                    job["progress"] = max(0.0, min(100.0, progress))
                    job["state"] = torrent.get("state")
                    job["dlspeed"] = int(torrent.get("dlspeed") or 0)
                    job["upspeed"] = int(torrent.get("upspeed") or 0)
                    job["eta"] = int(torrent.get("eta") or 0)
                    job["size"] = int(torrent.get("size") or 0)
                    job["downloaded"] = int(torrent.get("downloaded") or 0)
                    job["seeds"] = int(torrent.get("num_seeds") or 0)
                    job["peers"] = int(torrent.get("num_leechs") or 0)
                    try:
                        job["ratio"] = float(torrent.get("ratio") or 0)
                    except (TypeError, ValueError):
                        job["ratio"] = 0.0
                    job["qbt_name"] = torrent.get("name") or job.get("qbt_name")
                    job["save_path"] = torrent.get("save_path")
                    job["added_on"] = torrent.get("added_on")
                    job["completion_on"] = torrent.get("completion_on")
                else:
                    job["progress"] = 100.0 if job.get("status") == "done" else 0.0
                    job.setdefault("state", job.get("status"))

                status = str(job.get("status") or "")
                job["can_pause"] = bool(torrent) and status not in ("done", "canceled", "removed")
                job["can_resume"] = bool(torrent) and status not in ("done", "canceled", "removed")
                job["can_cancel"] = status not in ("done", "canceled", "removed")
                job["can_reclassify"] = status not in ("canceled", "removed")

            self.send_json(200, {"ok": True, "jobs": rows})
            return
        if path == "/library":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["all"])[0]
            try:
                if kind in ("", "all"):
                    sections = {"movies": scan_library("movies"), "series": scan_library("series")}
                else:
                    _root, canonical = library_root(kind)
                    sections = {canonical: scan_library(canonical)}
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            disk, usage = library_disk_usage(sections)
            self.send_json(200, {
                "ok": True,
                "sections": sections,
                "disk": disk,
                "usage": usage,
                "watch": watch_progress_sections(sections),
            })
            return
        if path == "/library/formats":
            if not self.require_auth():
                return
            query = urllib.parse.parse_qs(parsed.query)
            kind = (query.get("type") or ["movies"])[0]
            try:
                presets = naming_presets(kind)
                _root, canonical = library_root(kind)
            except Exception as exc:
                self.send_json(400, {"ok": False, "error": str(exc)[:300]})
                return
            self.send_json(200, {"ok": True, "type": canonical, "presets": presets})
            return
        self.send_json(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        try:
            if path == "/auth":
                self.handle_auth()
                return
            if path == "/download":
                if not self.require_auth():
                    return
                self.handle_download()
                return
            if path == "/offline/config":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                updates = {}
                if "enabled" in payload:
                    updates["enabled"] = bool(payload.get("enabled"))
                if "interval_hours" in payload:
                    updates["interval_hours"] = max(
                        1, min(168, int(payload.get("interval_hours") or 24))
                    )
                if "mode" in payload:
                    mode = str(payload.get("mode") or "").strip().lower()
                    if mode in ("harvest", "category"):
                        updates["mode"] = mode
                if "queries" in payload:
                    updates["queries"] = str(payload.get("queries") or "")[:4000]
                if "queries_per_run" in payload:
                    updates["queries_per_run"] = max(
                        1, min(60, int(payload.get("queries_per_run") or 12))
                    )
                if "query_index" in payload:
                    updates["query_index"] = max(
                        0, int(payload.get("query_index") or 0)
                    )
                if "auto_dump" in payload:
                    updates["auto_dump"] = bool(payload.get("auto_dump"))
                if "pages" in payload:
                    updates["pages"] = max(1, min(20, int(payload.get("pages") or 1)))
                if "limit" in payload:
                    updates["limit"] = max(20, min(500, int(payload.get("limit") or 200)))
                offline_save_config(updates)
                if updates.get("enabled") and not offline_load_config().get("last_run"):
                    phase = (
                        "jackett"
                        if offline_load_config().get("mode") == "category"
                        else "harvest"
                    )
                    _offline_start(phase, phase)
                self.send_json(200, {"ok": True, **offline_status()})
                return
            if path == "/offline/import":
                if not self.require_auth():
                    return
                content_type = (self.headers.get("Content-Type") or "").lower()
                if "application/json" in content_type:
                    payload = json.loads(self.body() or b"{}")
                    source = str(payload.get("path") or payload.get("url") or "").strip()
                    if not source:
                        self.send_json(400, {"ok": False, "error": "path or url is required"})
                        return
                    if source.lower().startswith(("http://", "https://")):
                        started = _offline_start("url", source)
                    else:
                        candidate = Path(source).expanduser()
                        if not candidate.is_file():
                            self.send_json(400, {"ok": False, "error": "file not found"})
                            return
                        started = _offline_start("import", str(candidate))
                else:
                    query = urllib.parse.parse_qs(parsed.query)
                    name = (query.get("name") or ["upload.xml"])[0]
                    suffix = Path(name).suffix.lower()
                    if suffix not in (".xml", ".xz", ".gz", ".bz2"):
                        suffix = ".xml"
                    target = OFFLINE_DIR / ("upload-" + uuid.uuid4().hex + suffix)
                    try:
                        self.save_body(target)
                    except ValueError as exc:
                        self.send_json(400, {"ok": False, "error": str(exc)})
                        return
                    started = _offline_start("import", str(target), delete_after=True)
                if not started:
                    self.send_json(409, {"ok": False, "error": "another offline job is running"})
                    return
                self.send_json(202, {"ok": True, **offline_status()})
                return
            if path == "/offline/refresh":
                if not self.require_auth():
                    return
                # Default to the query-driven harvest; an explicit mode in the
                # body or the query string can ask for the category sweep or
                # a plain dump instead.
                requested = (
                    urllib.parse.parse_qs(
                        urllib.parse.urlparse(self.path).query
                    ).get("mode") or [""]
                )[0]
                try:
                    payload = json.loads(self.body() or b"{}")
                except Exception:
                    payload = {}
                if isinstance(payload, dict) and payload.get("mode"):
                    requested = str(payload.get("mode"))
                requested = requested.strip().lower()
                if requested not in ("harvest", "category", "dump"):
                    requested = (
                        "category"
                        if str(offline_load_config().get("mode") or "") == "category"
                        else "harvest"
                    )
                phase = {
                    "harvest": "harvest",
                    "category": "jackett",
                    "dump": "dump",
                }[requested]
                if not _offline_start(phase, phase):
                    self.send_json(409, {"ok": False, "error": "another offline job is running"})
                    return
                self.send_json(202, {"ok": True, **offline_status(), "mode": requested})
                return
            if path == "/offline/dump":
                if not self.require_auth():
                    return
                if not _offline_start("dump", "dump"):
                    self.send_json(409, {"ok": False, "error": "another offline job is running"})
                    return
                self.send_json(202, {"ok": True, **offline_status()})
                return
            if path == "/organize":
                if not self.require_auth():
                    return
                threading.Thread(target=organize_once, daemon=True).start()
                self.send_json(200, {"ok": True})
                return
            if path == "/jobs/control":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                job = control_job(str(payload.get("hash") or ""), str(payload.get("action") or ""))
                self.send_json(200, {"ok": True, "job": job})
                return
            if path == "/jobs/type":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                job = reclassify_job(
                    str(payload.get("hash") or ""),
                    str(payload.get("media_type") or ""),
                )
                self.send_json(200, {"ok": True, "job": job})
                return
            if path == "/jobs/move":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                job = get_job(str(payload.get("hash") or ""))
                if not job or not job.get("dest"):
                    self.send_json(400, {"ok": False, "error": "у задания нет папки"})
                    return
                source_dir = Path(job.get("dest") or "")
                if source_dir.is_file():
                    source_dir = source_dir.parent
                root = _library_root_for(source_dir)
                if not source_dir.exists() or root is None:
                    self.send_json(400, {"ok": False, "error": "папка вне медиатеки"})
                    return
                kind = "movies" if root == MOVIES.resolve() else "series"
                rel = source_dir.relative_to(root).as_posix()
                target = str(payload.get("target_folder") or "")
                mode = str(payload.get("mode") or "folder")
                if mode == "contents":
                    result = library_gather(kind, target, [rel])
                    update_job(str(payload.get("hash") or ""), dest=result["path"])
                else:
                    result = library_move(kind, rel, kind, target)
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/move":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_move(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("target_type") or ""),
                    str(payload.get("target_folder") or ""),
                    str(payload.get("new_name") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/gather":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                sources = payload.get("sources") or []
                if not isinstance(sources, list):
                    raise ValueError("sources must be a list")
                result = library_gather(
                    str(payload.get("type") or ""),
                    str(payload.get("target_folder") or ""),
                    sources,
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/rename":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_rename(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("new_name") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/mkdir":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_mkdir(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("parent") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/progress":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = watch_progress_set(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("series") or ""),
                    int(payload.get("season") or 0),
                    int(payload.get("episode") or 0),
                    payload.get("time") or 0,
                    payload.get("duration") or 0,
                )
                self.send_json(200, {"ok": True, "progress": result})
                return
            if path == "/library/organize_seasons":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_organize_seasons(
                    str(payload.get("type") or "series"),
                    str(payload.get("name") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/delete":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                if str(payload.get("confirm") or "") != "DELETE":
                    self.send_json(400, {"ok": False, "error": "confirmation required"})
                    return
                result = library_delete(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/rename_media":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = rename_media(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("template") or ""),
                    bool(payload.get("dry_run", True)),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/identify":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_identify(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("target_type") or ""),
                    str(payload.get("title") or ""),
                    str(payload.get("year") or ""),
                    str(payload.get("tmdb_id") or ""),
                    str(payload.get("imdb_id") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            if path == "/library/attach_subtitle":
                if not self.require_auth():
                    return
                payload = json.loads(self.body() or b"{}")
                result = library_attach_subtitle(
                    str(payload.get("type") or ""),
                    str(payload.get("name") or ""),
                    str(payload.get("subtitle") or ""),
                    str(payload.get("lang") or ""),
                )
                self.send_json(200, {"ok": True, "result": result})
                return
            self.send_json(404, {"ok": False, "error": "not found"})
        except ValueError as exc:
            self.send_json(400, {"ok": False, "error": str(exc)[:300]})
        except QbtError as exc:
            log.warning("qBittorrent request failed: %s", exc)
            self.send_json(502, {"ok": False, "error": str(exc)[:300]})
        except Exception as exc:
            log.exception("request failed: %s", path)
            self.send_json(500, {"ok": False, "error": str(exc)[:300]})

    def handle_auth(self):
        ip = self.client_address[0]
        now = time.time()
        settings = load_settings()
        max_attempts = _setting_int(settings, "pin_max_attempts", 3)
        lockout = _setting_int(settings, "pin_lockout_seconds", PIN_LOCKOUT_DEFAULT)
        limited = max_attempts > 0 and lockout > 0

        # A lockout survives further requests from the same address.  The
        # counters are in memory: restarting the service is a privileged
        # action, and the PIN file is already readable to root at that point.
        with _auth_lock:
            entry = _pin_failures.get(ip) or {}
            locked_until = float(entry.get("locked_until") or 0)
            if limited and locked_until > now:
                retry = int(locked_until - now) + 1
                self.send_json(429, {
                    "ok": False,
                    "error": "too many attempts",
                    "retry_after": retry,
                    "locked_until": int(locked_until),
                    "attempts_left": 0,
                })
                return
            if not limited and entry:
                _pin_failures.pop(ip, None)

        payload = json.loads(self.body() or b"{}")
        pin = str(payload.get("pin") or "").strip()
        expected = str(settings.get("download_pin") or "")
        time.sleep(0.25)
        if not expected or not hmac.compare_digest(pin, expected):
            if not limited:
                self.send_json(403, {"ok": False, "error": "bad pin"})
                return
            with _auth_lock:
                entry = _pin_failures.get(ip) or {}
                count = int(entry.get("count") or 0) + 1
                if count >= max_attempts:
                    until = now + lockout
                    _pin_failures[ip] = {"count": 0, "locked_until": until}
                else:
                    _pin_failures[ip] = {"count": count, "locked_until": 0}
            if count >= max_attempts:
                self.send_json(429, {
                    "ok": False,
                    "error": "too many attempts",
                    "retry_after": lockout,
                    "locked_until": int(now + lockout),
                    "attempts_left": 0,
                })
                return
            self.send_json(403, {
                "ok": False,
                "error": "bad pin",
                "attempts_left": max_attempts - count,
            })
            return

        with _auth_lock:
            _pin_failures.pop(ip, None)
        token, expires = issue_token()
        self.send_json(200, {"ok": True, "token": token, "expires": expires})

    def handle_download(self):
        payload = json.loads(self.body() or b"{}")
        source = str(payload.get("magnet") or payload.get("link") or "").strip()
        if not source:
            self.send_json(400, {"ok": False, "error": "magnet/link is required"})
            return
        if len(source) > 8192:
            self.send_json(400, {"ok": False, "error": "source is too long"})
            return

        media = detect_payload(payload)
        scope = str(payload.get("scope") or "").strip().lower()
        if scope not in ("movie", "series", "episode", "season"):
            scope = "episode" if media["media_type"] == "series" else "movie"
        if media["media_type"] != "series":
            scope = "movie"
        elif scope == "movie":
            scope = "series"

        if scope == "season":
            season_number = _as_int(payload.get("season"))
            if season_number is None or season_number <= 0:
                self.send_json(400, {"ok": False, "error": "season is required"})
                return
            media["season"] = season_number
            media["episode"] = None

        category = "series" if media["media_type"] == "series" else "movies"
        savepath = "/downloads/" + category
        target_file = str(payload.get("file") or "")
        qbt = Qbt()
        torrent_hash, qbt_name = qbt.add(
            source,
            savepath=savepath,
            category=category,
            tags="media-auto",
        )
        if not torrent_hash:
            self.send_json(502, {"ok": False, "error": "could not determine torrent hash"})
            return

        existing = get_job(torrent_hash) or {}
        job = {
            "hash": torrent_hash,
            "title": media["title"],
            "year": media["year"],
            "media_type": media["media_type"],
            "season": media["season"],
            "episode": media["episode"],
            "tmdb_id": media["tmdb_id"],
            "imdb_id": media["imdb_id"],
            "category": category,
            "savepath": savepath,
            "qbt_name": qbt_name,
            # A repeated download reuses the same hash; reset the job so the
            # organizer processes the newly added torrent again.
            "status": "queued",
            "dest": "",
            "scope": scope,
            "target_file": target_file,
            "created_at": existing.get("created_at"),
        }
        save_job(job)

        if scope in ("episode", "season"):
            threading.Thread(
                target=prioritize_episode_files,
                args=(torrent_hash, target_file, media["season"], media["episode"]),
                daemon=True,
                name="episode-priorities",
            ).start()
        else:
            threading.Thread(
                target=prioritize_all_files,
                args=(torrent_hash,),
                daemon=True,
                name="all-priorities",
            ).start()

        episode_label = ""
        if media["season"] is not None and media["episode"] is not None:
            episode_label = " S%02dE%02d" % (media["season"], media["episode"])
        elif media["season"] is not None:
            episode_label = " S%02d" % media["season"]
        log.info(
            "queued %s %s as %s: %s%s",
            media["media_type"], scope, category, media["title"], episode_label,
        )
        self.send_json(200, {
            "ok": True,
            "type": media["media_type"],
            "scope": scope,
            "title": media["title"],
            "year": media["year"],
            "season": media["season"],
            "episode": media["episode"],
            "hash": torrent_hash,
            "category": category,
        })


def main():
    init_db()
    for path in (INCOMING, MOVIES, SERIES):
        ensure_dir(path)
    ensure_dir(INCOMING / "incomplete")
    ensure_dir(OFFLINE_DIR)
    threading.Thread(target=organizer_loop, daemon=True).start()
    threading.Thread(target=offline_scheduler, daemon=True).start()
    log.info("listening on %s:%s", LISTEN_HOST, LISTEN_PORT)
    ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
