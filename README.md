# Lampa Media Stack

A self-hosted “search → download → library → playback” stack for
[Lampa](https://github.com/yumata/lampa), built around qBittorrent, Jackett,
FlareSolverr, TorrServer and an optional Jellyfin.

The stack is deliberately small:

* **TorrServer** streams torrents and can transcode AC3/DTS audio with
  GStreamer.
* **Jackett + FlareSolverr** search public and private trackers, including
  tracker and tracker.
* **media-api** (this repository) is a dependency-free Python service that
  aggregates Torznab results, sends downloads to qBittorrent, moves finished
  files into a Jellyfin-compatible library, and serves the library over HTTP.
* **modification.js** is a Lampa plugin that replaces the default torrent
  parser, adds one-click playback, a Downloads screen and a Library screen
  with folder browsing, direct playback, manual re-identification, subtitle
  attachment and whole-season downloads.
* **Jellyfin** is optional. Direct playback works without it; Jellyfin is only
  needed if you want a traditional media server UI and metadata scraping.

> **Language:** [Русская версия](README_ru.md)

---

## Contents

1. [Features](#features)
2. [Architecture](#architecture)
3. [Requirements](#requirements)
4. [Repository layout](#repository-layout)
5. [Installation](#installation)
6. [Configuration](#configuration)
7. [Using the Lampa plugin](#using-the-lampa-plugin)
8. [API reference](#api-reference)
9. [Direct playback limitations](#direct-playback-limitations)
10. [Troubleshooting](#troubleshooting)
11. [Security](#security)
12. [Maintenance](#maintenance)
13. [License](#license)

---

## Features

### Search and automatic playback

* Replaces Lampa’s torrent parser with one that understands Russian titles,
  original titles, transliteration, seasons and episode packs.
* Scores releases by title/year match, quality, seeders and Russian audio,
  and filters out CAM/TS, samples, audiobooks, music and dead torrents.
* For series it selects the right file inside a season pack and resumes from
  the last unfinished episode (`Lampa.Timeline`).
* Automatically enables TorrServer GStreamer transcoding when available.

### Downloads

* Native **Download** button in the player panel.
* PIN-protected: the PIN lives only on the server; the browser receives a
  12-hour token.
* Download scopes:
  * `movie` — one movie;
  * `episode` — the current episode only, even from a season pack;
  * `season` — every episode of one season;
  * `series` — the whole series, as one pack or as a plan of season packs.
* Live qBittorrent progress, pause/resume, cancel, reclassify movie ↔ series,
  and move to another library folder.
* qBittorrent file priorities are used so an episode/season download does not
  pull the entire pack.

### Library

* **Медиатека / Library** screen with separate Movies and Series sections,
  shown as a poster grid with TMDB artwork and localized titles.
* Selecting a movie opens the full Lampa card with online description,
  poster, reviews and comments (TMDB/CUB). A downloaded file keeps a
  **«Смотреть локально» / Watch locally** action; if the online services do
  not answer, the card falls back to local data after a few seconds instead
  of hanging.
* Online movie and series cards also get a **«Смотреть локально»** button when
  a matching file is already in the library. The card stays open, so local
  playback and torrents remain separate choices.
* Browse folders recursively, play a video directly, or run actions on a
  folder/file with a long press (or right click).
* Create, rename, move and delete folders and files, including cross-type
  moves (movie ↔ series).
* Rename files to Jellyfin/Radarr/Sonarr-style presets, with a preview and
  conflict protection; subtitles move together with their episode.
* **Re-identify** an item: “this is another movie” or “this is a series”,
  with title, year, TMDB ID and IMDB ID. The folder and files are renamed and
  download-job metadata is updated.
* Attach an existing subtitle file to a video with one action.
* **Download whole season** from the library, alongside whole-series and
  current-episode downloads.

### Direct playback

* `GET /stream?type=…&name=…&token=…` streams files from the library with
  HTTP Range (`206 Partial Content`), CORS and correct MIME types.
* Works without Jellyfin and without ffmpeg. It is raw HTTP streaming, so the
  browser must support the container and codecs (see
  [limitations](#direct-playback-limitations)).
* Subtitle sidecars are passed to Lampa’s player.

---

## Architecture

```
                    ┌──────────────────────────────┐
                    │            Lampa             │
                    │  modification.js (plugin)    │
                    └──────────────┬───────────────┘
                                   │ HTTP
              ┌────────────────────┼────────────────────┐
              │                    │                    │
              ▼                    ▼                    ▼
      ┌──────────────┐     ┌──────────────┐     ┌──────────────┐
      │  TorrServer  │     │  media-api   │     │   Jellyfin   │
      │  :8090       │     │  :8099       │     │   :8096      │
      └──────┬───────┘     └──────┬───────┘     └──────┬───────┘
             │                    │                    │
             │           ┌────────┴────────┐           │
             │           ▼                 ▼           │
             │    ┌────────────┐    ┌────────────┐     │
             │    │qBittorrent │    │  Jackett   │     │
             │    │  :8080     │    │  :9117     │     │
             │    └────────────┘    └─────┬──────┘     │
             │                            ▼            │
             │                     ┌────────────┐      │
             │                     │FlareSolverr│      │
             │                     │  :8191     │      │
             │                     └────────────┘      │
             │                                         │
             └──────────── content/movies|series ──────┘
```

* TorrServer is configured with **one** Torznab URL:
  `http://YOUR_LAN_IP:8099/torznab/api`.
* media-api fans the query out to all enabled Jackett indexers in parallel
  and also queries Knaben, then merges the results.
* qBittorrent downloads into `content/.incoming`; media-api moves finished
  files into `content/movies` or `content/series`.
* Lampa talks to TorrServer for playback and to media-api for downloads,
  browsing, direct playback and library management.

---

## Requirements

### Hardware / OS

* Linux host (a Proxmox LXC or a normal server is fine).
* Docker + Docker Compose v2 for qBittorrent, Jackett, FlareSolverr,
  TorrServer and optional Jellyfin.
* Python **3.8+** for media-api and the helper scripts. No third-party Python
  packages are required.
* A static LAN address or DNS name for the host. Lampa, TorrServer and
  Jellyfin must be reachable from your TV/phone/browser.

### Services

| Service | Default port | Required | Purpose |
|---|---|---|---|
| Lampa | 80 | yes | Web UI |
| media-api | 8099 | yes | Aggregation, downloads, library, direct playback |
| TorrServer | 8090 | yes | Torrent streaming / transcoding |
| qBittorrent | 8080 | yes | Download client |
| Jackett | 9117 | yes | Torznab indexers |
| FlareSolverr | 8191 | for tracker/tracker | Cloudflare solver |
| Jellyfin | 8096 | optional | Media server / metadata |

### Trackers and accounts

* Jackett indexers you are allowed to use. tracker and tracker need
  accounts and FlareSolverr.
* A Jackett API key (found in Jackett → Settings → API Key).
* A qBittorrent WebUI username/password.
* A numeric download PIN chosen by you.

---

## Repository layout

```
.
├── media_api.py                  # dependency-free API service
├── modification.js               # Lampa plugin
├── setup.js                      # Lampa defaults (edit placeholders)
├── prepare-lampa.py              # generates setup.js from env/Jackett config
├── warm_tracker.py             # keeps tracker Cloudflare clearance warm
├── health.sh                     # end-to-end health check
├── docker-compose.example.yml    # Docker stack example
├── compose.env.example           # variables for docker compose
├── torrserver-gst/
│   ├── Dockerfile                # Debian + GStreamer + TorrServer
│   └── docker-entrypoint.sh
├── media-api.service             # systemd unit for media-api
├── media-tracker-warm.service  # systemd unit for the warm script
├── media-tracker-warm.timer
├── .env.example
├── secrets.example.json
├── LICENSE
├── README.md                     # this file
└── README_ru.md                  # Russian translation
```

---

## Installation

The examples below use `/opt/media` as the installation root and
`YOUR_LAN_IP` as the host address. Replace both with your values.

### 1. Create the directory tree

```bash
sudo mkdir -p /opt/media/{api,scripts,secrets,lampa/html/plugins}
sudo mkdir -p /opt/media/content/{movies,series,music}
sudo mkdir -p /opt/media/content/.incoming
sudo mkdir -p /opt/media/{jackett/config,jackett/downloads,qbittorrent/config,jellyfin/config,torrserver}
sudo chown -R 1000:1000 /opt/media/content /opt/media/jackett /opt/media/qbittorrent /opt/media/jellyfin /opt/media/torrserver
```

Copy the repository files into `/opt/media`:

```bash
sudo cp media_api.py /opt/media/api/
sudo cp warm_tracker.py health.sh prepare-lampa.py /opt/media/scripts/
sudo cp modification.js /opt/media/lampa/html/plugins/
sudo cp setup.js /opt/media/lampa/html/
sudo cp media-api.service media-tracker-warm.service media-tracker-warm.timer /etc/systemd/system/
```

> `setup.js` belongs in the Lampa web root (`/opt/media/lampa/html/setup.js`),
> while `modification.js` belongs in `plugins/`.

### 2. Docker stack

```bash
cd /opt/media
cp /path/to/docker-compose.example.yml docker-compose.yml
cp /path/to/compose.env.example .env
# edit .env: set MOVIES_PATH, SERIES_PATH, MUSIC_PATH, TZ and LAN_HOST
docker compose up -d
```

The example compose starts:

* `qbittorrent` on `8080`;
* `jackett` on `9117`;
* `flaresolverr` on `8191`;
* `torrserver` on `8090` (built from `torrserver-gst/`);
* `lampa` on `80`;
* `jellyfin` on `8096` (optional; remove it if you do not need it).

Check:

```bash
docker compose ps
curl -s http://127.0.0.1:8080/api/v2/app/version   # qBittorrent
curl -s http://127.0.0.1:9117/api/v2.0/indexers    # Jackett
curl -s http://127.0.0.1:8090/echo                 # TorrServer
```

### 3. TorrServer with GStreamer

The public repository does **not** ship the 64 MB TorrServer binary. Put a
GStreamer-enabled TorrServer build into `torrserver-gst/`:

```bash
cd /opt/media/torrserver-gst
# Download a TorrServer release that includes GStreamer support, for example:
# https://github.com/YouROK/TorrServer/releases
# Rename it to TorrServer-gst-linux-amd64 and make it executable:
chmod +x TorrServer-gst-linux-amd64
cd /opt/media
docker compose build torrserver
docker compose up -d torrserver
```

The included `Dockerfile` installs `ffmpeg` and the GStreamer
good/bad/ugly/libav plugins on Debian trixie. The entrypoint accepts the
standard `TS_*` environment variables used by TorrServer.

Verify:

```bash
curl -s http://127.0.0.1:8090/gst/settings
curl -s http://127.0.0.1:8090/gst/echo
```

`TranscodeAVI` should be `true`. If it is not, set it:

```bash
curl -s http://127.0.0.1:8090/gst/settings \
  | python3 -c "import sys,json; c=json.load(sys.stdin)['config']; c['TranscodeAVI']=True; print(json.dumps({'config':c}))" \
  | curl -s -X POST http://127.0.0.1:8090/gst/settings \
      -H 'Content-Type: application/json' -d @-
```

### 4. Secrets

```bash
cp /path/to/secrets.example.json /opt/media/secrets/secrets.json
chmod 600 /opt/media/secrets/secrets.json
sudoedit /opt/media/secrets/secrets.json
```

```json
{
  "download_pin": "1234",
  "qbittorrent_user": "admin",
  "qbittorrent_password": "CHANGE_ME"
}
```

* `download_pin` — digits only, used by the Lampa plugin.
* `qbittorrent_user` / `qbittorrent_password` — qBittorrent WebUI account.
* tracker credentials, if needed, are configured **inside Jackett**, not in
  this file.

### 5. media-api environment

```bash
sudo cp /path/to/.env.example /etc/default/media-api
sudoedit /etc/default/media-api
```

Minimum:

```bash
MEDIA_ROOT=/opt/media
MEDIA_API_PORT=8099
QBT_BASE=http://127.0.0.1:8080
JACKETT_BASE=http://127.0.0.1:9117
JACKETT_PUBLIC=http://YOUR_LAN_IP:9117
TORRSERVER_BASE=http://127.0.0.1:8090
```

`JACKETT_PUBLIC` must be reachable from the TorrServer container. Do **not**
use `127.0.0.1` there.

Start the service:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-api.service
sudo systemctl status media-api.service
curl -s http://127.0.0.1:8099/health | python3 -m json.tool
```

Expected: `"ok": true`, `"qbt": true`, a non-zero `torznab_indexers` and your
`jackett_public` address.

### 6. Jackett

1. Open `http://YOUR_LAN_IP:9117/`.
2. Add the indexers you need (tracker, tracker, tracker, etc.).
3. Set the FlareSolverr URL to `http://YOUR_LAN_IP:8191` (or
   `http://flaresolverr:8191` from inside the Docker network).
4. For tracker:
   * raise **FlareSolverr Max Timeout** to `120000` ms (Cloudflare can take
     ~64 s on a cold start);
   * disable **Strip Russian Letters** (`striprussianletters = false`),
     otherwise Cyrillic titles become unreadable stubs;
   * disable magnet links in the indexer if your Jackett build returns
     redirects instead of `.torrent` files.
5. Copy the API key from Jackett → Settings → API Key.

### 7. Lampa

Download Lampa and unpack it into `/opt/media/lampa/html`:

```bash
cd /opt/media/lampa/html
# Download the latest release from https://github.com/yumata/lampa
# and extract it here, preserving setup.js and plugins/modification.js.
```

Make sure `index.html` loads `setup.js` before the app:

```html
<script src="setup.js"></script>
```

Then generate `setup.js` with your LAN address and Jackett key:

```bash
MEDIA_ROOT=/opt/media MEDIA_LAN_IP=YOUR_LAN_IP \
  python3 /opt/media/scripts/prepare-lampa.py
```

Or edit `setup.js` manually:

```js
"jackett_url": "YOUR_LAN_IP:9117",
"jackett_key": "YOUR_JACKETT_API_KEY",
"torrserver_url": "YOUR_LAN_IP:8090",
```

The plugin uses `location.hostname`, so `modification.js` does not need an
IP address.

Restart/reload Lampa and open `http://YOUR_LAN_IP/`.

### 8. tracker warm timer (optional but recommended)

tracker’s Cloudflare challenge can take ~64 seconds on a cold start. The
timer sends a rotating real query every 10 minutes so the clearance stays
warm.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-tracker-warm.timer
systemctl list-timers media-tracker-warm.timer
cat /opt/media/api/tracker-warm.json
```

### 9. Jellyfin (optional)

1. Open `http://YOUR_LAN_IP:8096/`.
2. Add libraries:
   * Movies → `/data/movies`;
   * Shows → `/data/series`;
   * Music → `/data/music`.
3. Enable real-time monitoring so new files appear automatically.
4. Prefer **Direct Play** on weak clients; there is no GPU requirement for
   direct playback.

If you do not need Jellyfin, remove the `jellyfin` service from the compose
file. The plugin’s Library screen and direct playback do not depend on it.

---

## Configuration

### `.env` (Docker Compose)

| Variable | Meaning |
|---|---|
| `MOVIES_PATH` | Host path mounted as `/data/movies` and `/movies` |
| `SERIES_PATH` | Host path mounted as `/data/series` and `/series` |
| `MUSIC_PATH` | Host path mounted as `/data/music` and `/music` |
| `TZ` | Container timezone |

### `/etc/default/media-api`

| Variable | Default | Meaning |
|---|---|---|
| `MEDIA_ROOT` | `/opt/media` | Root containing `content/`, `api/`, `secrets/` |
| `MEDIA_API_PORT` | `8099` | Listen port |
| `QBT_BASE` | `http://127.0.0.1:8080` | qBittorrent WebUI |
| `JACKETT_BASE` | `http://127.0.0.1:9117` | Jackett API (server-side) |
| `JACKETT_PUBLIC` | `http://YOUR_LAN_IP:9117` | Address returned to TorrServer/Lampa |
| `TORRSERVER_BASE` | `http://127.0.0.1:8090` | TorrServer API |
| `TORZNAB_TIMEOUT` | `9` | Per-indexer timeout, seconds |
| `TORZNAB_WORKERS` | `6` | Parallel indexer workers |
| `INDEXER_CACHE_TTL` | `180` | Per-indexer result cache, seconds |
| `KNABEN_BASE` | `https://knaben.org` | Knaben meta-search base |
| `KNABEN_TIMEOUT` | `5` | Knaben timeout, seconds |

Additional tuning variables exist in `media_api.py`
(`INDEXER_FAIL_COOLDOWN`, `INDEXER_FAIL_THRESHOLD`, `TORZNAB_CACHE_TTL`,
`KNABEN_CACHE_TTL`).

### `/opt/media/secrets/secrets.json`

```json
{
  "download_pin": "1234",
  "qbittorrent_user": "admin",
  "qbittorrent_password": "CHANGE_ME"
}
```

Keep it `chmod 600`. Never commit it.

### `setup.js`

```js
{
  "language": "ru",
  "parser_use": "true",
  "parser_torrent_type": "torrserver",
  "parser_use_link": "one",
  "jackett_url": "YOUR_LAN_IP:9117",
  "jackett_key": "YOUR_JACKETT_API_KEY",
  "torrserver_url": "YOUR_LAN_IP:8090",
  "torrserver_use_link": "one",
  "torrserver_search_type": "both",
  "torrserver_auth": "false",
  "torrserver_gts": "true"
}
```

`setup.js` only writes keys that are not already in `localStorage`. If the
browser has old values, clear site data or change them in Lampa settings.

---

## Using the Lampa plugin

### Search and playback

1. Open `http://YOUR_LAN_IP/`.
2. Find a movie or series.
3. Press **Watch**. The plugin picks the best release and starts playback.
4. For a series it picks the right episode file and resumes from history.
5. To choose another release manually, open the **Torrents** tab.

### Downloads screen

The main menu contains **Скачивания / Downloads**:

* live status, progress, speed, ETA, seeds and destination;
* `Enter` opens actions: details, pause/resume, cancel, reclassify,
  move, remove from list;
* the list refreshes every 5 seconds while visible;
* access is protected by the same PIN as downloading.

Pause/resume uses qBittorrent. Cancel deletes an unfinished torrent and its
files; **Remove from list** only hides a finished job and never deletes the
library file.

### Library screen

The main menu contains **Медиатека / Library**:

* Movies and Series sections as a poster grid with TMDB posters and localized
  titles; file counts and sizes stay under each tile;
* `Enter` on a folder opens it; `Enter` on a video plays it;
* long press (or right click) opens actions;
* create, rename, move, delete, cross-type move;
* rename to Jellyfin/Radarr/Sonarr-style templates with preview;
* re-identify;
* attach subtitles;
* download a whole season.

### Folder browsing

* `Enter` on a folder navigates into it.
* The first rows are **Folder actions** and **Up**.
* `Back` goes to the parent folder; at the root it leaves the screen.
* Subtitle files are hidden from the list but are offered when playing.

### Direct playback

`Enter` on a video, or **Watch** in its action menu, calls:

```
GET http://YOUR_LAN_IP:8099/stream?type=series&name=<relative path>&token=<token>
```

The server supports:

* `Range: bytes=…` → `206 Partial Content`;
* `HEAD`;
* CORS;
* video and subtitle MIME types.

This is raw streaming. The browser must support the container/codecs. See
[limitations](#direct-playback-limitations).

### HLS transcoding

Before playback the plugin asks `GET /probe` whether the browser can decode
the file as-is. Direct streaming is used for MP4/M4V/WebM with H.264/VP8/VP9/
AV1, 8-bit 4:2:0, up to 1080p, SDR and AAC/MP3/Opus/Vorbis audio. Everything
else — typically 4K HEVC/HDR remuxes — is played through the server-side HLS
transcoder:

* `GET /hls/index.m3u8?type=…&name=…&token=…` starts (or reuses) an ffmpeg job
  and returns a VOD playlist. The playlist lists every segment up front, so
  hls.js starts at `0` instead of the live edge. The response waits at most
  ~6 seconds for the first segment.
* `GET /hls/segment?key=…&name=…&token=…` serves the `.ts` segments. If the
  player requests a segment ffmpeg has not written yet, the endpoint waits up
  to 18 seconds for the encoder to catch up (kept below hls.js's 20-second
  fragment timeout).
* `GET /hls/status?type=…&name=…&token=…` reports progress and cache state.
* Output is H.264 1280-wide (or the source width if smaller), `ultrafast`
  CRF 24, AAC stereo 160k, 4-second segments. The Russian audio track is
  preferred, then an untagged track, then the first one.
* Transcoded segments are cached in `MEDIA_TRANSCODE_DIR` (default
  `/opt/media/cache/transcode`) and the oldest jobs are removed when the
  cache grows past `MEDIA_TRANSCODE_CACHE_GB`.

No GPU is required; the transcode is CPU-only. On a 4-core box a typical 4K
HEVC movie runs at roughly 1.0–1.2× realtime. Very high-bitrate 4K HDR/Dolby
Vision remuxes (around 60–65 Mbps) are limited by HEVC decoding itself and may
run at only ~0.5× realtime: they start and show video, but playback can
stutter and far seeks wait for the encoder. For such files a 1080p source is
the practical choice.

### Re-identification

Use **Определить заново… / Re-identify** on a folder or file:

1. Choose **Movie** or **Series**.
2. Enter title (required), year, TMDB ID and IMDB ID (optional).
3. The server:
   * moves the item to the correct library root if the type changed;
   * renames the folder to `Title (Year) [tmdbid-…]` / `[imdbid-…]`;
   * renames files to the Jellyfin template;
   * updates matching download jobs (`title`, `year`, `media_type`,
     `scope`, `tmdb_id`, `imdb_id`, `dest`).

### Subtitles

* **Attach subtitles…** lists `.srt`, `.ass`, `.ssa`, `.vtt` and `.sub` files
  in the same folder.
* The chosen file is renamed to `<video>.<lang>.<ext>` so players pick it up.
* When playing, all sidecars in the folder are offered to Lampa’s player.

### Season download

From a series, a season folder or an episode:

* **Download whole season N** uses `scope: "season"`, `season: N`,
  `file: ""`;
* the plugin searches for a season pack, shows size/seeds/tracker and sends
  the magnet;
* media-api sets qBittorrent priorities so only that season is downloaded;
* the organizer moves only that season into
  `Series (Year)/Season NN/`.

### Rename templates

Presets include:

* `Jellyfin`: `Title (Year)/Season 01/Title (Year) - S01E01.mkv`
* `Jellyfin + episode title`
* `Compact`: `S01E01.mkv`
* `Multi-season`: season only in the folder
* Movies: `Title (Year)/Title (Year).mkv`, with `[tmdbid-…]`, quality, or
  `Year - Title` variants.

A custom template supports `{title}`, `{year}`, `{season}`, `{episode}`,
`{episode_title}`, `{quality}`, `{ext}` and `{part}`.

A preview shows every source → target pair and refuses to overwrite existing
files. Subtitles move with their episode.

---

## API reference

All endpoints except `/health`, `/auth`, `/torznab` and `/stream` require:

```
Authorization: Bearer <token>
```

`/stream` accepts the token as `?token=` so a `<video>` element can use it.

### Public

| Method | Path | Description |
|---|---|---|
| `GET` | `/health` | Service status, qBittorrent reachability, free space, indexer count |
| `POST` | `/auth` | `{"pin":"1234"}` → `{"ok":true,"token":"…","expires":…}` |
| `GET` | `/torznab/api?q=…` | Aggregated Torznab XML (also `/torznab`, `/api`) |
| `GET`/`HEAD` | `/stream?type=&name=&token=` | Range-capable file stream |

### Downloads

| Method | Path | Body |
|---|---|---|
| `POST` | `/download` | `magnet`, `title`, `file`, `season`, `episode`, `scope`, `card` |
| `POST` | `/organize` | none; runs the organizer now |
| `GET` | `/jobs` | — |
| `POST` | `/jobs/control` | `{"hash":"…","action":"pause|resume|cancel|remove"}` |
| `POST` | `/jobs/type` | `{"hash":"…","media_type":"movie|series"}` |
| `POST` | `/jobs/move` | `{"hash":"…","target_folder":"…"}` |

`scope` is one of `movie`, `episode`, `season`, `series`. For `season`,
`season` is required and `episode` is ignored.

### Library

| Method | Path | Body / query |
|---|---|---|
| `GET` | `/library?type=all|movies|series` | — |
| `GET` | `/library/browse?type=&path=` | — |
| `GET` | `/library/subtitles?type=&name=` | — |
| `GET` | `/library/find?type=&title=&original_title=&year=&tmdbid=` | — |
| `GET` | `/library/formats?type=` | — |
| `POST` | `/library/move` | `type`, `name`, `target_type`, `target_folder`, `new_name` |
| `POST` | `/library/rename` | `type`, `name`, `new_name` |
| `POST` | `/library/mkdir` | `type`, `name`, `parent` |
| `POST` | `/library/delete` | `type`, `name`, `confirm:"DELETE"` |
| `POST` | `/library/rename_media` | `type`, `name`, `template`, `dry_run` |
| `POST` | `/library/identify` | `type`, `name`, `target_type`, `title`, `year`, `tmdb_id`, `imdb_id` |
| `POST` | `/library/attach_subtitle` | `type`, `name`, `subtitle`, `lang` |

### Playback

| Method | Path | Body / query |
|---|---|---|
| `GET` | `/probe?type=&name=` | — |
| `GET` | `/stream?type=&name=&token=` | Range supported |
| `GET` | `/hls/index.m3u8?type=&name=&token=` | — |
| `GET` | `/hls/segment?key=&name=&token=` | — |
| `GET` | `/hls/status?type=&name=` | Bearer token |

### Examples

```bash
TOKEN=$(curl -s -X POST http://127.0.0.1:8099/auth \
  -H 'Content-Type: application/json' \
  -d '{"pin":"1234"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:8099/library?type=all' | python3 -m json.tool

curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:8099/library/browse?type=series&path=Better%20Call%20Saul'

curl -s -H "Authorization: Bearer $TOKEN" \
  -H 'Range: bytes=0-1023' \
  'http://127.0.0.1:8099/stream?type=series&name=Better%20Call%20Saul%2FSeason%201%2FS01E01.mkv&token='"$TOKEN"
```

---

## Direct playback limitations

Direct playback (`/stream`) is a plain HTTP file server. It does **not**
remux or transcode. Consequences:

* **MKV with H.264/AAC** usually works in Chromium-based browsers and many TV
  browsers.
* **HEVC/H.265, DTS, TrueHD, AC3, AVI, MPEG-2** may fail depending on the
  client. The error is usually “video not found or damaged”.
* For broad compatibility, use TorrServer playback (which can transcode audio
  with GStreamer) or Jellyfin.
* For local files, the plugin automatically falls back to the HLS transcoder
  described above when `/probe` says the browser cannot decode the file.
  `ffmpeg`/`ffprobe` must be installed on the `media-api` host for this.
* Range requests are supported, so seeking works when the browser can decode
  the file.

TorrServer GStreamer build is required for AC3/DTS → AAC and AVI → H.264/AAC
fMP4 HLS transcoding. The local HLS transcoder in `media-api` is independent
of TorrServer and works without it.

---

## Troubleshooting

### `/health` says `"qbt": false`

* Check qBittorrent is running: `curl -s http://127.0.0.1:8080/api/v2/app/version`.
* Check `qbittorrent_user` / `qbittorrent_password` in `secrets.json`.
* Too many failed logins temporarily ban the IP (`403 Forbidden`). Restart
  the qBittorrent container or wait for the ban to expire.

### No search results

* Open Jackett and run the same query there.
* tracker/tracker: check FlareSolverr and the 120000 ms timeout.
* tracker Cyrillic: set `striprussianletters = false`.
* Check `indexer_failures` in `/health`.
* Try the aggregate endpoint directly:
  `curl -s --get --data-urlencode 'q=Matrix' http://127.0.0.1:8099/torznab/api`.

### TorrServer returns “unsupported container” for AVI

* `TranscodeAVI` is off. Enable it (see installation) and confirm
  `curl -s http://127.0.0.1:8090/gst/settings`.

### Playback starts but there is no sound

* AC3/DTS is not supported by the client and GStreamer transcoding is off.
* Enable `torrserver_gts` in Lampa and `TranscodeAVI` in TorrServer.
* Check the client’s audio track and volume.

### Direct playback says “video not found or damaged”

* The browser cannot decode the codec/container. Try TorrServer or Jellyfin.
* Confirm the file is reachable:
  `curl -I 'http://127.0.0.1:8099/stream?...'`.

### Season download grabs the whole pack

* Check the server log for `episode scope` / priority messages.
* The pack may not contain parseable `SxxExx` names. Rename or use the
  current-episode scope.

### Rename says files already exist

* The target names collide. The API refuses to overwrite. Rename or remove
  the conflicting file first.

### tracker cold start is slow

* Enable `media-tracker-warm.timer`; the first search after a long idle may
  still take ~64 seconds.

### Lampa shows old settings

* `setup.js` only fills missing keys. Clear site data or edit the values in
  Lampa settings.

### Plugin is not loaded

* Confirm `http://YOUR_LAN_IP/plugins/modification.js` returns JavaScript.
* Check the browser console for `media: helper loaded`.
* Do not delete the file when updating Lampa.

---

## Security

* `secrets.json` contains the download PIN and qBittorrent password. Keep it
  `chmod 600`, owned by root. Never commit it.
* The Jackett API key is a credential. It lives in Jackett’s
  `ServerConfig.json` and in `setup.js` (because the browser must query
  Jackett). Do not publish your real `setup.js`.
* Tokens are random 32-byte URL-safe strings, valid for 12 hours, stored in
  SQLite. `/auth` rate-limits failed attempts per IP.
* `/stream` requires a token. Do not expose port `8099` to the internet
  without a reverse proxy and TLS.
* All library paths are resolved and checked against the library root; `..`
  traversal is rejected.
* Delete requires an explicit `confirm: "DELETE"` and is irreversible.
* This stack is designed for a trusted LAN. If you expose it, put it behind
  a VPN or an authenticating reverse proxy.

---

## Maintenance

```bash
# health of everything
sudo /opt/media/scripts/health.sh

# media-api logs
sudo journalctl -u media-api.service -f

# restart
sudo systemctl restart media-api.service

# Docker stack
cd /opt/media
docker compose ps
docker compose logs -f torrserver
docker compose pull
docker compose up -d
```

### Updating Lampa

Download the new Lampa release and unpack it into
`/opt/media/lampa/html`, **preserving** `setup.js` and
`plugins/modification.js`. Re-run `prepare-lampa.py` if the LAN address or
Jackett key changed.

### Updating this repository

Replace `media_api.py`, `modification.js`, `setup.js`, `health.sh` and the
systemd units, then restart `media-api` and reload Lampa.

### Backups

Back up at least:

* `/opt/media/secrets/secrets.json`
* `/opt/media/api/jobs.db`
* `/opt/media/jackett/config/`
* `/opt/media/qbittorrent/config/`
* `/opt/media/jellyfin/config/`
* `/opt/media/content/` (media files)

---

## License

MIT. See [LICENSE](LICENSE).
