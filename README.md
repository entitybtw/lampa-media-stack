# Lampa Media Stack

A self-hosted “search → download → library → playback” stack for
[Lampa](https://github.com/yumata/lampa), built around qBittorrent, Jackett,
FlareSolverr, TorrServer and an optional Jellyfin.

**What you get:** one server and one web UI. Search the indexers you already
use, start watching a torrent immediately, and keep the same card, resume
point and library entry when the download finishes. Local files use Lampa's
native player, so there is no second interface to learn. Everything runs on
your own hardware; the stack does not require an account or a cloud service.

**One-command install:**

```bash
curl -fsSL https://git.entitybtw.ru/entitybtw/lampa-media-stack/raw/main/install.sh | sudo sh
```

The stack is deliberately small:

* **TorrServer** streams torrents and can transcode AC3/DTS audio with
  GStreamer.
* **Jackett + FlareSolverr** search whatever public and private indexers you
  add to Jackett.
* **media-api** (this repository) is a dependency-free Python service that
  aggregates Torznab results, sends downloads to qBittorrent, moves finished
  files into a Jellyfin-compatible library, and serves the library over HTTP.
* **modification.js** is a Lampa plugin that replaces the default torrent
  parser, adds one-click playback, a Downloads screen and a Library screen
  with folder browsing, direct playback, manual re-identification, subtitle
  attachment and whole-season downloads.
* **Jellyfin** is optional. Local playback works without it; Jellyfin is only
  needed if you want a traditional media server UI and metadata scraping.

> **Language:** [Русская версия](README_ru.md)

---

## Screenshots

**Library.** Posters, disk usage and folder actions in one screen.

![Library with posters, disk usage and folder actions](docs/screenshots/library.jpg)

**Movie card.** Torrents, trailers and the downloaded local copy in the same
source list; the local file opens in Lampa's own player.

![Movie card with torrent, trailer and local sources](docs/screenshots/movie-card.jpg)

**Downloads.** Live progress, pause/resume and the exact download scope.

![Downloads with progress and status](docs/screenshots/downloads.jpg)

*Screenshots show the interface with example media. Titles and artwork belong
to their respective rights holders and are shown for illustration only.*

---

## Contents

1. [Screenshots](#screenshots)
2. [Features](#features)
3. [Architecture](#architecture)
4. [Requirements](#requirements)
5. [Repository layout](#repository-layout)
6. [Installation](#installation)
7. [Configuration](#configuration)
8. [Using the Lampa plugin](#using-the-lampa-plugin)
9. [API reference](#api-reference)
10. [Local playback limitations](#local-playback-limitations)
11. [Troubleshooting](#troubleshooting)
12. [Security](#security)
13. [Maintenance](#maintenance)
14. [Legal](#legal)
15. [License](#license)

---

## Features

### Search and automatic playback

* Replaces Lampa’s torrent parser with one that understands Russian titles,
  original titles, transliteration, seasons and episode packs.
* On the first automatic playback it asks which voice-over language, subtitle
  language and quality you want, remembers them, and applies them to every
  later launch. The voice-over and subtitle menus cover the languages
  trackers actually tag (Russian, Ukrainian, English, Polish, German, French,
  Spanish, Italian, Portuguese, Turkish, Japanese, Korean, Chinese, Czech,
  Hungarian, Dutch, Swedish, Danish, Norwegian, Finnish, Romanian, Greek,
  Hebrew, Arabic, Hindi, Thai, Vietnamese, Indonesian, Kazakh, Belarusian)
  plus original/any/none. The quality list covers 4K/2160p (including 8K
  releases), 1440p, 1080p, 720p, best available and **any** (do not narrow the
  choice by resolution). All of them can be changed later in
  **Автозапуск / Autoplay** in the main menu or from a library item’s action
  menu.
* A series card has a visible **Автозапуск / Autoplay** button next to Play
  and Options, so the setting is reachable with a remote, a phone tap or a
  desktop click. It opens per-title voice-over, subtitle language, quality
  and a series auto-start on/off switch; the dialog also lists which languages
  are present in the releases already found for that card. The override is
  keyed by TMDB id and by a normalized title/year alias, so the library tile
  and the online card edit the same series; the global choice stays the
  fallback for every title.
* Local audio tracks use the embedded track title (`Wakanim`, `Anilibria`,
  `LostFilm`, …) instead of a bare `01 / rus`; when a file has no track names,
  the menu falls back to a readable language name and codec. Embedded
  subtitle and audio choices follow the same voice-over/subtitle language
  settings as torrent playback.
* A configurable priority list controls the search variants: exact query,
  original title, localized title, synonyms, transliteration, Arabic/Roman
  numerals, articles, season and year. Variants can be disabled or reordered.
* Scores releases by title/year match, the chosen quality and voice-over,
  seeders and health, and filters out CAM/TS, samples, audiobooks, music and
  dead torrents.
* For series it selects the right file inside a season pack and resumes from
  the last unfinished episode (`Lampa.Timeline`).
* Automatically enables TorrServer GStreamer transcoding when available.
* An offline release base can be filled from an uploaded XML dump or built
  automatically from the configured indexer. The **Torrents** page has a
  visible source switch: **Automatic**, **Online** or **Offline base**.
  Automatic uses the online indexers first and switches to the offline base
  when the trackers are unreachable or return nothing; the other two modes
  force one source. The switch also shows what is behind the selected mode:
  the number of online indexers, or the trackers that supplied the offline
  base. Only movies and series are kept — games, programs, music and books
  are discarded — and the XML dump is ordered by popularity (TMDB), then
  seeders and downloads. In the default `harvest` mode the base grows itself:
  popular movie/series titles are taken from TMDB, cached, and searched in a
  rotating order, so no title list is baked into the code.

### Downloads

* Native **Download** button in the player panel.
* PIN-protected: the PIN lives only on the server; the browser receives a
  token whose lifetime is configurable in seconds, minutes, hours or days
  (default: 12 hours). Failed attempts are limited (default: 3) and the client
  is locked out for a configurable cooldown (default: 5 hours). The PIN dialog
  accepts a physical keyboard on Lampa desktop.
* Download scopes:
  * `movie` — one movie;
  * `episode` — the current episode only, even from a season pack;
  * `season` — every episode of one season;
  * `series` — the whole series, as one pack or as a plan of season packs.
* A visible **Download** button on a movie or series card: for a movie it
  searches the indexers with the saved voice-over/quality preferences and
  asks to confirm the release; for a series it offers the whole series or any
  single season, so nothing has to be opened episode by episode. The player
  panel keeps its own **Download** button for the release currently playing.
* Live qBittorrent progress, pause/resume, cancel, reclassify movie ↔ series,
  and move to another library folder.
* qBittorrent file priorities are used so an episode/season download does not
  pull the entire pack.
* Whole-series and season downloads stay on the tracker the user opened the
  release from: a session opened on one indexer is not silently replaced by a
  release from another just because it has more seeders. Another indexer is
  used only when the current one cannot cover every season.

### Library

* **Медиатека / Library** screen with separate Movies and Series sections,
  shown as a poster grid with TMDB artwork and localized titles.
* Selecting a movie opens the full Lampa card with online description,
  poster, reviews and comments (TMDB/CUB). A downloaded file adds a
  **«Локальный» / Local** entry to the Watch source list; if the online
  services do not answer, the card falls back to local data after a few
  seconds instead of hanging. A small status box shows while the card is
  opening.
* Series use the same card and Lampa's native episodes screen: seasons,
  episode names and stills come from TMDB, and the matching local file is
  merged into each episode. Local playback is a source, not a second watch
  button; on a local-only card Watch starts the single local source.
* One title is one card everywhere. When a local file has a TMDB identity,
  the library, search, history and “Continue watching” all use that same TMDB
  card, and the file is only a **Local** source. Local-only cards are folded
  into the canonical card on startup, again after playback, and whenever
  Lampa reloads bookmarks; the same cleanup runs over history, bookmarks,
  likes and watched, so the same film or series stops appearing twice even
  when a local card is created minutes after launch.
* Browse folders recursively, play a video directly, or run actions on a
  folder/file with a long press (or right click).
* Create, rename, move and delete folders and files, including cross-type
  moves (movie ↔ series). Folders are visible as tiles with a poster or
  initials, stay visible even when empty, and can be nested; the move into
  another folder is in the long-press (right-click) menu.
* Create nested folders inside a series, make `Season NN` folders, and
  **organize episodes into season folders** in one action. This is useful
  when two seasons were downloaded separately into one title folder.
* Merge several folders or episodes from the folder action **Merge into one
  folder…**. Tick two or more seasons/folders (or individual episodes), then
  choose **Into the current folder** (files land directly in it, no
  subfolders) or **Into a new folder…**. Episodes are not mixed up and empty
  source folders are removed.
* The move-to-folder picker lists the real library tree, so plain and nested
  folders are valid targets too, not only recognized media sections. A folder
  can be moved **as a folder** or **contents only** — the latter puts its
  files directly into the chosen target folder.
* The library remembers playback on the server (`/library/progress`), so a
  **Continue** action and a progress bar appear on the tile even after a
  cache clear or on another device. Finished episodes advance to the next
  one instead of replaying the credits.
* Rename files to Jellyfin/Radarr/Sonarr-style presets, with a preview and
  conflict protection; subtitles move together with their episode.
* **Re-identify** an item by pasting a TMDB/IMDB ID or a TMDB/IMDB link
  (one prompt), by searching the TMDB catalogue, or manually. The folder
  and files are renamed and download-job metadata is updated.
* Attach an existing subtitle file to a video with one action.
* **Download whole season** from the library, alongside whole-series and
  current-episode downloads.
* The library header reports the media disk: total, used and free space, a
  usage bar, and the summed size of the Movies, Series and whole-library
  sections (`shutil.disk_usage` on the content mount plus scanned item sizes).
* Deleting, moving or renaming an item refreshes the open screen
  automatically: local-match and season caches are cleared, its continue
  history is forgotten, and the library/downloads lists reload.

### Local playback (native Lampa player)

* Local files play through Lampa's own player (`Lampa.Player.play`), the same
  player used for torrents. The plugin does not mount a second player or an
  iframe: video, controls, timeline, audio and subtitle menus are Lampa's.
* A local file is added to the Watch source list as **«Локальный» / Local**
  next to Torrents and Shots. On a card that exists only locally, Watch starts
  that single source directly.
* Movies and series use Lampa's native full card and native **episodes**
  screen. Episode names, stills, air dates and resume points come from TMDB
  and match torrent playback; local files are merged into the TMDB seasons.
* Pressing an episode in that local episode list starts its file immediately;
  the Torrents/Shots source picker is not shown. The rest of the season becomes
  a Lampa playlist, so the panel's next/previous buttons and auto-next work the
  same way as with a torrent.
* Local history is stored in a separate `localStorage` map
  (`media_dl_local_history_v1`) because `Favorite.add` strips `_local`. The
  card in Continue Watching remembers the last season/episode and opens it.
  Position is shared with torrent playback through `Lampa.Timeline`, keyed by
  the cached TMDB original title.
* A server-side copy of the position (`/library/progress`) is written every
  few seconds and on pause/close. It survives a cleared browser cache and is
  shared by the TV, phone and desktop app. Opening a series tile resumes the
  last unfinished episode directly; a finished episode continues with the
  next one. There is no mandatory season/episode picker every time.
* The player-panel PiP button uses the system picture-in-picture window when
  available, otherwise an in-page mini window. Closing the system PiP
  (`Esc`, the OS button or the end of the video) moves playback into that
  mini window instead of stopping it.
* While minimized, `Back`/`Esc` navigates the catalog and the film keeps
  playing. A floating **Сейчас играет / Now playing** panel shows the poster,
  title, season/episode and a **Продолжить / Resume** action that restores
  the full player.
* The plugin probes the file and chooses:
  * **direct** — raw `/stream` for MP4/M4V/WebM with browser-decodable
    video and audio; HTTP Range makes seeking instant. Resolution is not a
    reason to transcode: a 4K H.264/AV1 MP4 plays at its native 2160p.
  * **VOD HLS** — full-duration fMP4 HLS for MKV/HEVC/other codecs or several
    audio tracks. The playlist lists every fragment up front and ffmpeg
    produces short windows on demand, so a seek starts a job at the target
    instead of waiting for a linear encoder.
* The quality menu shows the real source resolution (a 704×400 AVI is
  `400p`, not `720p`). A full-resolution entry is always offered whenever the
  source exceeds the default encode width (for example `2160p · полный`), so
  a 4K film or episode is not silently capped at 1080p; 4K/8K sources are
  also matched by the 4K and best autoplay preferences. A 1440p-class step
  and lower entries (1440p, 1080p, 720p, 480p) are available for weaker
  hardware. Switching quality keeps the current position and the selected
  subtitle. Low-resolution sources use a slower x264 preset and a lower CRF
  so the re-encode does not look softer than the file.
* Audio tracks are exposed as Lampa voiceovers; switching recreates the video
  at the same position instead of restarting from zero.
* Sidecar subtitles (SRT/VTT/ASS/SSA) and embedded text tracks (SRT/ASS/
  WebVTT) appear in Lampa's subtitle menu. Embedded tracks are extracted on
  the server in the background and cached per source file. The player selects
  the track immediately and enables it when extraction finishes, showing
  “Субтитры готовятся…” meanwhile; a full 4K remux scan can take minutes on
  first use, later openings are instant. A track that cannot be extracted is
  not retried on every poll.
* Russian is preferred for automatic subtitle selection, then Ukrainian, then
  the track remembered for this title, then Lampa's configured language.
  Forced/signs tracks stay in the menu but are not auto-selected while a full
  track exists; image subtitles (PGS/DVD) are skipped.
* `/player` and `player.html` remain available as a standalone fallback, but
  the plugin no longer uses them for local playback.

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
  `http://YOUR_SERVER_IP:8099/torznab/api`. The installer writes it on install
  and on update, so TorrServer's own search uses the same indexers as Lampa.
* media-api fans the query out to the selected Jackett indexers in parallel
  and, when configured, to an optional public meta-search, then merges the
  results.
* qBittorrent downloads into `content/.incoming`; media-api moves finished
  files into `content/movies` or `content/series`.
* Lampa talks to TorrServer for playback and to media-api for downloads,
  browsing, direct playback and library management.

---

## Requirements

### Hardware / OS

* Linux host (a Proxmox LXC or a normal server is fine).
* Docker + Docker Compose v2 for qBittorrent, Jackett, FlareSolverr,
  TorrServer and optional Jellyfin.  If Docker is already installed but the
  Compose plugin is missing, the installer installs the distro package or the
  official Compose plugin binary automatically.
* Python **3.8+** for media-api and the helper scripts. No third-party Python
  packages are required.
* `ffmpeg`/`ffprobe` for local playback and subtitle extraction. `mkvtoolnix`
  (`mkvextract`, `mkvmerge`) is optional: when present, embedded MKV subtitle
  extraction is roughly twice as fast and ffmpeg is used as the fallback.
* A stable IP address or DNS name for the host. It can be a LAN address
  (192.168.x.x), a VPN address (10.x.x.x, 100.64.x.x) or a public
  address/DNS name. Lampa, TorrServer and Jellyfin must be reachable from
  your TV/phone/browser; the installer also uses this address in poster and
  stream links, QR codes, qBittorrent allowed domains and the TorrServer
  Torznab URL.

### Services

| Service | Default port | Required | Purpose |
|---|---|---|---|
| Lampa | 80 | yes | Web UI |
| media-api | 8099 | yes | Aggregation, downloads, library, direct playback |
| TorrServer | 8090 | yes | Torrent streaming / transcoding |
| qBittorrent | 8080 | yes | Download client |
| Jackett | 9117 | yes | Torznab indexers |
| FlareSolverr | 8191 | for indexers behind Cloudflare | Cloudflare solver |
| Jellyfin | 8096 | optional | Media server / metadata |

### Trackers and accounts

* Jackett indexers you choose to use. Some of them need accounts and
  FlareSolverr.
* A Jackett API key (found in Jackett → Settings → API Key).
* A qBittorrent WebUI username/password.
* A numeric download PIN chosen by you.

---

## Repository layout

```
.
├── media_api.py                  # dependency-free API service
├── player.html                   # standalone fallback player (not used by the plugin)
├── modification.js               # Lampa plugin
├── setup.js                      # Lampa defaults (edit placeholders)
├── prepare-lampa.py              # generates setup.js from env/Jackett config
├── warm_indexer.py               # keeps a Jackett indexer's clearance warm
├── indexer_tool.py               # picks indexers from Jackett's catalogue
├── tui.py                        # arrow-key picker with checkboxes and search
├── health.sh                     # end-to-end health check
├── docker-compose.example.yml    # Docker stack example
├── compose.env.example           # variables for docker compose
├── lampa/
│   └── nginx.conf                # static nginx config for the Lampa container
├── torrserver-gst/
│   ├── Dockerfile                # Debian + GStreamer + TorrServer
│   └── docker-entrypoint.sh
├── media-api.service             # systemd unit for media-api
├── media-indexer-warm.service    # systemd unit for the warm script
├── media-indexer-warm.timer
├── .env.example
├── secrets.example.json
├── DISCLAIMER.md                 # disclaimer and acceptable use
├── DISCLAIMER_ru.md
├── PRIVACY.md                    # privacy and log policy
├── PRIVACY_ru.md
├── SECURITY.md                   # vulnerability reporting
├── THIRD_PARTY.md                # third-party components and licences
├── licenses/                     # licence texts
├── docs/screenshots/             # README screenshots
├── LICENSE
├── README.md                     # this file
└── README_ru.md                  # Russian translation
```

---

## Installation

### One-command installer (recommended)

The repository ships `install.sh`, an interactive installer that asks for the
language (Russian or English) and then walks through the whole stack. It
contains no indexer names or tracker domains: it reads the indexers that are
already configured in Jackett and lets you pick which ones to use.

```bash
curl -fsSL https://git.entitybtw.ru/entitybtw/lampa-media-stack/raw/main/install.sh | sudo sh
```

Or clone the repository and run it locally:

```bash
git clone https://git.entitybtw.ru/entitybtw/lampa-media-stack.git
cd lampa-media-stack
sudo sh install.sh
```

Every menu is a real terminal UI: move with the arrow keys (or `j`/`k`,
PageUp/PageDown, Home/End), confirm with Enter, tick items in a checklist with
Space, use `a`/`n`/`i` to select all/none/invert, press `/` to search a long
list, and `q` or Esc to cancel.  Screens are cleared between steps, so the
logo and menus do not pile up in the scrollback.  If Python or a real terminal
is unavailable, the installer falls back to plain numbered prompts, so
`curl | sudo sh` and unattended runs keep working.

The installer offers eight modes:

1. **Fresh install** — creates the directory tree, downloads Lampa and a
   GStreamer-enabled TorrServer build, writes `.env`, the qBittorrent
   configuration and the media-api environment, starts the Docker stack,
   waits for Jackett and then offers to add indexers either in Jackett's web
   UI (recommended for captcha and private trackers) or from a searchable
   arrow-key catalogue in the terminal, and runs the health check.  The
   Jackett admin password can be generated, typed by you, or turned off
   entirely, and an optional gateway/proxy can be configured (or disabled) in
   the same questionnaire.  media-api is started even with zero indexers and
   its `/health` endpoint is checked.
2. **Configure an existing instance** — reads the current ports, media
   directories, credentials and gateway settings, then offers full
   configuration, an **Advanced** step menu (server IP, ports, directories,
   qBittorrent, Jackett admin password, PIN, PIN protection, PIN session,
   meta-search, gateway, indexers) or
   "apply without changes".  Only the services whose settings changed are
   restarted; the TorrServer image is rebuilt only when its Dockerfile, entry
   script or binary changes, so changing a PIN or a path takes seconds.
3. **Change settings only** — opens the same Advanced step menu and applies
   the changes without reinstalling files or rebuilding images.  Use it to
   change the server IP address, the PIN, PIN policy or session lifetime,
   media paths, ports, the gateway (including turning it off) or the indexer
   list.
4. **Add an indexer from the Jackett catalogue** — opens the live catalogue
   in a searchable arrow-key list: move with the arrow keys, press `/` and
   type part of a name to filter, then press Enter.  Enter the
   login/password/key if needed, then add another one right away.  If the
   tracker shows a captcha, the tool prints a short local URL with the image
   and a code box, so you can enter the code from a phone or browser.  If
   Jackett does not expose the captcha image at all, the tool prints the
   Jackett web UI URL and waits for you to add the indexer there instead of
   asking for a code blindly.  The same action is in the Advanced menu
   (step 12); select the new indexer afterwards (menu option 3).
5. **Configure indexers in the Jackett web UI** — opens the same flow as the
   fresh install: prints `http://<server-ip>:9117/UI/Dashboard`, the Jackett
   admin password (or notes that no password is set), explains the exact
   steps, waits for you to add the indexer in the browser and then appends the
   new indexers to media-api's allowlist.  This is the recommended path for
   captcha and private trackers.
6. **Update software and plugin** — replaces `media_api.py`, the player,
   `modification.js`, `setup.js`, the scripts and the systemd units with the
   current versions, restarts only what changed and runs the health check.
   It keeps `.env`, secrets, qBittorrent, Jackett indexers and the media
   library untouched, so it is the quick way to pick up a plugin or player
   fix without reconfiguring the stack.
7. **Remove Lampa** — stops and removes the Lampa container without touching
   movies, series, music or downloads.  It also writes a Compose override so a
   later `docker compose up -d` does not recreate Lampa.  The Lampa files are
   kept unless you confirm their deletion; a fresh install into the same root
   brings Lampa back.
8. **Remove the stack** — opens an arrow-key checklist (Space toggles an
   item, Enter applies) and deletes only what you tick:
   this stack's containers and Docker network (other containers on the server
   are not touched), application files, Lampa, secrets and `.env`, the
   media-api systemd units, Jackett/qBittorrent/Jellyfin settings, the media
   library, unfinished downloads, Docker images, and empty directories.
   Containers, application files, Lampa, secrets and the systemd units are
   ticked by default; the media library, downloads and tracker/client settings
   are not.  Deleting the media library additionally requires typing
   `DELETE`.

The questionnaire asks for:

* the installation root and the server IP address — the address other
  devices use to reach this server. The detected address is offered by
  default: press Enter to keep it. A LAN, VPN or public address/DNS name
  works, and the step can be changed later without reinstalling;
* custom ports for Lampa, media-api, TorrServer, Jackett, qBittorrent,
  FlareSolverr and (optionally) Jellyfin;
* the media directories;
* a qBittorrent username/password (a password is generated when left empty);
* the Jackett admin password: generate a random one (default), type your own,
  or turn it off so the dashboard opens without a password.  It is printed in
  the summary, stored in `secrets/secrets.json` and copied to a readable
  credentials file (see below); it can be changed later from the Advanced
  menu;
* a numeric download PIN, its protection policy (attempt limit and lockout
  duration) and the PIN session lifetime (seconds, minutes, hours or days);
* an optional gateway/proxy (type, local or remote address, port, optional
  login) and whether it applies to all indexers, to TorrServer tracker
  traffic or to media-api requests.  For selected indexers the list is chosen
  after Jackett starts.  The gateway can be disabled completely from the same
  menu, and the Advanced section lets you set the connection timeout and
  hosts that must always go directly;
* which indexers from Jackett's catalogue to add and use.  The list is shown
  after Jackett starts; tick the indexers with Space, then enter the login,
  password or key only for public indexers that need one.  Private indexers
  and trackers with a captcha are added in Jackett's web UI instead, so their
  account password is never typed into the terminal.

At the end the installer prints a summary with the ready-to-open Lampa URL
and the status of every service (Lampa, media-api, Jackett, TorrServer,
qBittorrent, Jellyfin).  Everything it writes stays on the server: `.env`,
`secrets/secrets.json`, `/etc/default/media-api` and the generated `setup.js`.
A human-readable copy of the generated passwords is written to
`/opt/media/secrets/credentials.txt`, `/root/media-credentials.txt` and
`~/media-credentials.txt` of the SSH user who ran `sudo` (mode 600).
None of those files belong in the repository.

For automation, skip the questionnaire:

```bash
# Use defaults, install missing packages and Docker, start a fresh install.
curl -fsSL https://git.entitybtw.ru/entitybtw/lampa-media-stack/raw/main/install.sh \
  | sudo sh -s -- -y --lang en --mode fresh
```

`--non-interactive` uses the same defaults but never installs packages or
Docker; `LAMPA_YES=1` is the environment equivalent of `-y`.  `--lang`,
`--mode`, `--yes` and all environment variables are listed by
`sh install.sh --help`.

Downloads can be pinned and verified: set `TORRSERVER_VERSION` to a release
tag and provide `LAMPA_SHA256`, `TORRSERVER_SHA256` and
`REPO_ARCHIVE_SHA256`.  The installer refuses a file whose checksum does not
match.  For a fully reproducible install, keep those values next to your
deployment configuration.

### Manual installation

The examples below use `/opt/media` as the installation root and
`YOUR_SERVER_IP` as the host address. Replace both with your values.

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
sudo cp media_api.py player.html /opt/media/api/
sudo cp warm_indexer.py indexer_tool.py tui.py health.sh prepare-lampa.py /opt/media/scripts/
sudo cp modification.js /opt/media/lampa/html/plugins/
sudo cp setup.js /opt/media/lampa/html/
sudo cp lampa/nginx.conf /opt/media/lampa/nginx.conf
sudo cp media-api.service media-indexer-warm.service media-indexer-warm.timer /etc/systemd/system/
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
  "pin_max_attempts": 3,
  "pin_lockout_seconds": 18000,
  "pin_session_seconds": 43200,
  "qbittorrent_user": "admin",
  "qbittorrent_password": "CHANGE_ME"
}
```

* `download_pin` — digits only, used by the Lampa plugin.
* `pin_max_attempts` — failed PIN attempts before a lockout; `0` disables
  limiting.
* `pin_lockout_seconds` — lockout duration in seconds; `0` disables it.
* `pin_session_seconds` — how long an issued token stays valid, in seconds
  (default `43200`, i.e. 12 hours). The installer lets you enter the value in
  seconds, minutes, hours or days.
* `qbittorrent_user` / `qbittorrent_password` — qBittorrent WebUI account.
* `jackett_admin_password` — the Jackett admin password, when one is set.
  The installer sets it through Jackett's own API, so Jackett stores only its
  hash.  It is also copied to the readable credentials file described above.
  An empty value with `jackett_admin_password_mode` set to `none` means the
  dashboard has no password.
* `jackett_admin_password_mode` — `generated`, `manual` or `none`.
* Indexer credentials, if needed, are configured **inside Jackett**, not in
  this file.

### Gateway routing

Jackett supports only one global proxy.  When the gateway is enabled the
installer points Jackett at the bundled `gateway-proxy` service
(`gateway-proxy:8123`).  The dispatcher sends only the hosts of the selected
indexers through the upstream proxy and connects everything else directly.
Internal compose services always bypass the upstream.

The real upstream lives in `secrets/gateway.env` (gitignored, mode 600):

```bash
GATEWAY_LISTEN=0.0.0.0:8123
GATEWAY_MODE=selected
GATEWAY_HOSTS=example.org,example.net
GATEWAY_UPSTREAM=socks5://user:password@192.0.2.10:1080
GATEWAY_CONNECT_TIMEOUT=20
GATEWAY_BYPASS=
GATEWAY_KILL_SWITCH=0
```

* `GATEWAY_MODE=selected` — only `GATEWAY_HOSTS` use the upstream.
* `GATEWAY_MODE=all` — every Jackett request uses the upstream.
* `GATEWAY_CONNECT_TIMEOUT` — connection timeout in seconds.
* `GATEWAY_BYPASS` — extra hosts that always go directly (the internal
  compose services are always bypassed).
* `GATEWAY_KILL_SWITCH=1` — fail closed.  Every non-bypass connection must
  use the upstream; when it is missing or unreachable the connection is
  refused instead of falling back to a direct one.  The installer also
  points TorrServer (`TS_PROXYMODE=full`) and qBittorrent
  (`proxy_bittorrent`, DHT/PEX/LSD/UPnP disabled) at the same dispatcher, so
  a dropped gateway cannot leak the real address while streaming or
  downloading.  Turning the switch off restores the direct connection.
* Removing `secrets/gateway.env` (or choosing **Disable the gateway** in the
  installer) points Jackett back at a direct connection and stops the
  `gateway-proxy` container.
* A loopback upstream address is rewritten to the configured server IP
  address, because a container cannot reach the host's `127.0.0.1`.

### L3 kill switch (torrent traffic)

When the gateway is a VPN **router** rather than an HTTP/SOCKS proxy, the
installer can route torrent traffic at layer 3 instead.  qBittorrent and
TorrServer join a dedicated `torrent-network` and every packet from that
subnet is policy-routed through the gateway; the rest of the stack keeps the
normal route.

```bash
TORRENT_SUBNET=172.31.0.0/24
KILLSWITCH_ROUTE=1
KILLSWITCH_GATEWAY=192.168.2.53
KILLSWITCH_LAN_SUBNET=192.168.2.0/24
KILLSWITCH_PEER_PORT=6881
```

The installed script reads `secrets/killswitch-route.env` (mode 600).  The
systemd service applies it before Docker starts, and
`media-killswitch-route.timer` re-applies it every five minutes, so a reboot
or a network change cannot silently drop the rules.

* Traffic from `TORRENT_SUBNET` goes to table `100` (`default via
  KILLSWITCH_GATEWAY`).  A blackhole in table `101` catches anything that
  escapes, so a dead gateway **blocks** torrents instead of leaking through
  the home connection.
* LAN, Docker-internal and the gateway itself are reached directly.
* Replies to connections that arrived through a published port (Lampa,
  TorrServer, qBittorrent WebUI) are marked from conntrack and use the main
  table, so streaming and the web UI keep working with asymmetric routing.
* Incoming peer connections on `KILLSWITCH_PEER_PORT` are dropped: an
  inbound connection would expose the real address even though outgoing
  peers use the tunnel.  Outgoing peer traffic still works.
* The containers are attached **only** to `torrent-network`; that keeps their
  source address on the routed subnet and makes the default route
  unambiguous.  They reach media-api and Jackett through the host ports.
* `KILLSWITCH_ROUTE=1` turns off the proxy kill switch
  (`GATEWAY_KILL_SWITCH=0`), because the L3 route already covers tracker,
  peer and DHT traffic.  Indexer routing through `gateway-proxy` can stay
  enabled.
* Run `/opt/media/scripts/killswitch_route.sh apply|reset|off` to re-apply,
  recreate the rules after a gateway/subnet change, or remove them.  The
  installer does this automatically and installs the systemd units.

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
JACKETT_PUBLIC=http://YOUR_SERVER_IP:9117
TORRSERVER_BASE=http://127.0.0.1:8090
```

`JACKETT_PUBLIC` must be reachable from the TorrServer container. Do **not**
use `127.0.0.1` there. If it is unset (or still contains `YOUR_SERVER_IP`), the
service auto-detects the host's server IP address and uses
`http://<server-ip>:9117`. If the link is wrong, TorrServer cannot fetch the
`.torrent` and Lampa shows “Не удалось получить HASH, попробуйте перезагрузить
TorrServer”; `/health` reports the value actually in use as `jackett_public`.

Optional local-playback settings (defaults shown):

```bash
MEDIA_TRANSCODE_DIR=/opt/media/cache/transcode
MEDIA_SUBTITLE_DIR=/opt/media/cache/subtitles
MEDIA_TRANSCODE_WIDTH=1920
MEDIA_TRANSCODE_CRF=24
MEDIA_TRANSCODE_SEGMENT=4
MEDIA_TRANSCODE_CACHE_GB=12
MEDIA_TRANSCODE_MIN_FREE_GB=1.5
MEDIA_HLS_COPY_WINDOW=600
MEDIA_HLS_ENCODE_WINDOW=1800
MEDIA_HLS_VOD_JOB_SEGMENTS=30
MEDIA_HLS_VOD_JOB_AHEAD=8
MEDIA_PLAYER_HTML=/opt/media/api/player.html
MEDIA_HLSJS=/opt/media/lampa/html/vender/hls/hls.js
```

Native local playback needs no `player.html`: the plugin uses Lampa's own
player and hls.js. `player.html` and the vendored `hls.js` are only required
for the standalone `/player` fallback; `hls.js` ships with Lampa.

Start the service:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-api.service
sudo systemctl status media-api.service
curl -s http://127.0.0.1:8099/health | python3 -m json.tool
```

Expected: `"ok": true`, `"qbt": true` and your `jackett_public` address.
`torznab_indexers` is `0` until you add an indexer; that is normal on a fresh
install and does not mean media-api is broken.

### 6. Jackett

1. Open `http://YOUR_SERVER_IP:9117/`.
2. Add the indexers you need. The easiest way is from Jackett's own catalogue,
   so this repository stores no tracker list.

   ```bash
   sudo python3 /opt/media/scripts/indexer_tool.py browse
   sudo python3 /opt/media/scripts/indexer_tool.py list --search PART_OF_NAME
   sudo python3 /opt/media/scripts/indexer_tool.py add
   sudo python3 /opt/media/scripts/indexer_tool.py test PART_OF_NAME
   ```

   `browse` (and `add` with no name) opens the whole catalogue in an
   arrow-key list: move with the arrows, press `/` and type part of a name to
   filter, then press Enter and enter the login, password or key if it is
   actually required.  After configuring one indexer you can pick the next
   immediately.  Public indexers need no answers at all.  The
   catalogue is Jackett's own set of Cardigann parser definitions (read from
   `/api/v2.0/indexers`), so no tracker list is hardcoded here.  After a
   successful add, the installer also appends the indexer to media-api's
   allowlist and restarts media-api, so it appears in search immediately.
   The installer generates Jackett's admin password (or uses yours, or turns
   it off) and sets it through Jackett's own API; the password is printed in
   the summary and stored in `secrets/credentials.txt`.  The tool reads it
   from `secrets/secrets.json`, so a manual run does not prompt for it.
   `JACKETT_ADMIN_PASSWORD` can still override it.  Private indexers are never
   asked for their account password in the terminal: the tool prints
   `http://YOUR_SERVER_IP:9117/UI/Dashboard` and the admin password (or notes
   that no password is set), and you add the indexer in the browser.  For
   indexers with a captcha the tool starts a
   temporary local page with the image and a code box, prints its local URL, and
   continues as soon as you submit the code (the terminal prompt still works
   too).  Some trackers do not expose the captcha
   image through the API at all; for those the tool does not ask for a code,
   prints the dashboard URL and waits for you to add the indexer in the
   browser.  Menu option 5 does the same directly.
   The script never writes indexer passwords or keys anywhere; they go only
   into Jackett's own configuration.
3. Set the FlareSolverr URL to `http://YOUR_SERVER_IP:8191` (or
   `http://flaresolverr:8191` from inside the Docker network).
4. For indexers behind Cloudflare:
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

The example compose file mounts `lampa/nginx.conf` into the Lampa container.
It serves `setup.js` without caching and returns a real 404 for a missing
plugin instead of `index.html` (which the browser would try to parse as
JavaScript).

Make sure `index.html` loads `setup.js` before the app:

```html
<script src="setup.js"></script>
```

Then generate `setup.js` with your server IP address and Jackett key:

```bash
MEDIA_ROOT=/opt/media MEDIA_LAN_IP=YOUR_SERVER_IP \
  python3 /opt/media/scripts/prepare-lampa.py
```

Or edit `setup.js` manually:

```js
"jackett_url": "YOUR_SERVER_IP:9117",
"jackett_key": "YOUR_JACKETT_API_KEY",
"torrserver_url": "YOUR_SERVER_IP:8090",
```

The plugin uses `location.hostname`, so `modification.js` does not need an
IP address.

#### External addresses

To open Lampa through DuckDNS, keenDNS or your own domain, list the names in
the installer’s **External addresses** step, or pass them non-interactively:

```bash
MEDIA_ROOT=/opt/media MEDIA_LAN_IP=YOUR_SERVER_IP \
  MEDIA_EXTERNAL_ADDRESSES=lampa.example.org,media.example.org:8080 \
  python3 /opt/media/scripts/prepare-lampa.py
```

The installer stores them in `/opt/media/secrets/external-addresses.conf` and
gives every name its own entry in `setup.js`. A name may carry its own web port
(`host:8080`).

`setup.js` also reads `location.hostname` at runtime. Any dotted name the page
is opened through is used for media-api, TorrServer and Jackett automatically,
so a DDNS/tunnel name that publishes the same service ports works even when it
was not listed during installation. Single-label LAN names keep using
`MEDIA_LAN_IP`.

If a name publishes the services on different ports, set them per address:
the installer asks for `media-api, TorrServer, Jackett` when the address is
new, or edit the record in `external-addresses.conf` as
`host|web_port|forwarded|enabled|api_port|torrserver_port|jackett_port`.
For a manual run:

```bash
MEDIA_ROOT=/opt/media MEDIA_LAN_IP=YOUR_SERVER_IP \
  python3 /opt/media/scripts/prepare-lampa.py \
  --external lampa.example.org \
  --external-service lampa.example.org=8099,8090,9117
```

The installer does not configure the router. Forward TCP **80** (or
`LAMPA_PORT`), **8099** (`MEDIA_API_PORT`) and **8090** (`TORRSERVER_PORT`);
the Jackett and qBittorrent ports are only needed for their own web UIs. If
`ufw` is active, the installer can add per-address rules (source IP → required
ports) so the ports are not opened to the whole internet.

##### One external port with path prefixes

Instead of forwarding several ports, the installer can publish every service
through the Lampa address and port:

| Service | External path |
| --- | --- |
| media-api | `/api/` |
| TorrServer | `/torr/` |
| Jackett | `/jackett/` |

The Lampa nginx container proxies those prefixes to the LAN service ports, so
the router only needs the Lampa port. LAN access keeps using the direct ports.
The choice and the prefixes are stored in
`/opt/media/secrets/external-slugs.conf`; Lampa's generated `setup.js` uses
`location.host` and the prefixes automatically, and `modification.js` builds
the media API URL from `location.origin + media_api_path`.

Enable it interactively in the external-address step, or non-interactively:

```bash
LAMPA_EXTERNAL_ADDRESSES=lampa.example.org \
LAMPA_EXTERNAL_SLUGS=/api,/torr,/jackett \
  sh install.sh --yes
```

`LAMPA_EXTERNAL_SLUGS=1` uses the defaults and `LAMPA_EXTERNAL_SLUGS=0`
disables the mode. For a manual `prepare-lampa.py` run, pass
`--external-slugs /api,/torr,/jackett` (or `--no-external-slugs`) or let the
script read `secrets/external-slugs.conf`.

If the public port terminates on another host (for example a reverse proxy or
a separate web server), the installer writes
`/opt/media/secrets/external-proxy.conf`: a ready `server {}` block that
forwards the whole site to Lampa. Include it on that host, reload nginx, and
keep the domain pointing at its public address.

Restart/reload Lampa and open `http://YOUR_SERVER_IP/` or the external name.

### 8. Indexer warm timer (optional but recommended)

A Cloudflare challenge can take ~64 seconds on a cold start. The timer sends
a rotating real query every 10 minutes so the clearance stays warm.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-indexer-warm.timer
systemctl list-timers media-indexer-warm.timer
cat /opt/media/api/indexer-warm.json
```

### 9. Jellyfin (optional)

1. Open `http://YOUR_SERVER_IP:8096/`.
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
| `JACKETT_PUBLIC` | auto: `http://<server-ip>:9117` | Address returned to TorrServer/Lampa |
| `TORRSERVER_BASE` | `http://127.0.0.1:8090` | TorrServer API |
| `TORZNAB_TIMEOUT` | `9` | Per-indexer timeout, seconds |
| `TORZNAB_WORKERS` | `6` | Parallel indexer workers |
| `TORZNAB_EARLY_GRACE` | `0.9` | Extra wait before returning partial indexer results, seconds |
| `INDEXER_CACHE_TTL` | `180` | Per-indexer result cache, seconds |
| `INDEXER_ALLOWLIST` | empty (all) | Comma-separated Jackett indexer ids to use |
| `INDEXER_PRIORITY` | empty | Same ids, in query priority order |
| `INDEXER_TIMEOUTS` | empty | Per-indexer timeouts, e.g. `id1=4,id2=6` |
| `META_SEARCH_BASE` | empty | Optional public meta-search URL (empty = off) |
| `META_SEARCH_TIMEOUT` | `5` | Meta-search timeout, seconds |
| `TMDB_API_KEY` | empty | TMDB key for the offline harvest; empty = reuse the key bundled with Lampa |
| `OFFLINE_QUERY_CACHE_TTL` | `86400` | How long the TMDB title catalogue stays cached, seconds |

Additional tuning variables exist in `media_api.py`
(`INDEXER_FAIL_COOLDOWN`, `INDEXER_FAIL_THRESHOLD`, `TORZNAB_CACHE_TTL`,
`META_SEARCH_CACHE_TTL`).

### Optional indexer list for the installer

The installer ships no indexer names or domains. If you already maintain a
list, point the installer at it. The list is read at runtime and never written
into this repository:

| Variable | Meaning |
|---|---|
| `LAMPA_INDEXERS` | Comma- or space-separated ids |
| `LAMPA_INDEXERS_FILE` | Path to a file with one id per line (default: `/opt/media/secrets/indexers.txt` if it exists) |
| `LAMPA_INDEXERS_URL` | URL returning the same plain-text list |

Priority: `LAMPA_INDEXERS` → `LAMPA_INDEXERS_FILE` → `LAMPA_INDEXERS_URL`.
Lines starting with `#` are ignored. The installer shows which ids are already
present in Jackett and which are missing, then asks whether to use the list as
`INDEXER_ALLOWLIST`. Ids that are not configured in Jackett are skipped.

The fresh-install questionnaire does not ask for a URL: it shows Jackett's
live catalogue instead.  For automation, pass one of the variables above (or
place the file at the default path) before running the installer.

Use only indexers you are allowed to use. The project provides the plumbing,
not a catalogue, and is not responsible for third-party services.

### `/opt/media/secrets/secrets.json`

```json
{
  "download_pin": "1234",
  "pin_max_attempts": 3,
  "pin_lockout_seconds": 18000,
  "pin_session_seconds": 43200,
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
  "jackett_url": "YOUR_SERVER_IP:9117",
  "jackett_key": "YOUR_JACKETT_API_KEY",
  "torrserver_url": "YOUR_SERVER_IP:8090",
  "torrserver_use_link": "one",
  "torrserver_search_type": "both",
  "torrserver_auth": "false",
  "torrserver_gts": "true",
  "media_api_host": "YOUR_SERVER_IP",
  "media_api_port": "8099"
}
```

`setup.js` writes missing keys. It also stores a version hash of the
connection-critical keys (`parser_use`, `parser_torrent_type`, `jackett_url`,
`jackett_key`, `torrserver_url`, `media_api_host`, `media_api_port` and related
options): when the installer regenerates `setup.js` after the server IP address, port
or Jackett key change, those keys are re-applied on the next page load and
replace stale values in `localStorage`. This is what fixes "download server
unavailable", a missing **Torrents** tab or local playback after an update.

---

## Using the Lampa plugin

### Search and playback

1. Open `http://YOUR_SERVER_IP/`.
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
* the header shows disk total/used/free, a usage bar, and the summed size of
  Movies, Series and the whole library;
* `Enter` on a folder opens it; `Enter` on a video plays it;
* folders are visible poster tiles and can be nested; `Season NN` folders
  can be created from the series actions;
* long press (or right click) opens actions;
* a tile/file row can be moved into another folder from the long-press menu;
* create, rename, move, delete, cross-type move;
* rename to Jellyfin/Radarr/Sonarr-style templates with preview;
* “organize episodes into season folders” moves every episode into
  `Season 01`, `Season 02`, … inside the series folder;
* “merge into one folder” lets you tick several folders or episodes (for
  example separately downloaded seasons) and put the files directly into the
  current folder or a new common folder, without nested subfolders;
* the move picker lists the real library tree, including plain and nested
  folders; a folder can be moved whole or contents-only straight into the
  chosen folder;
* re-identify by TMDB/IMDB ID, link, catalogue search or manual form;
* attach subtitles;
* download a whole season;
* tiles show a progress bar and a **Continue** action from server-side watch
  progress.

### Folder browsing

* `Enter` on a folder navigates into it.
* The first rows are **Folder actions** and **Up**.
* `Back` goes to the parent folder; at the root it leaves the screen.
* Folders are visible tiles and can be nested; inside a series you can make a
  new folder or `Season NN`, and **organize episodes into season folders**
  moves `SxxExx` files into `Season 01`, `Season 02`, ….
* Move a folder or file into another folder from its long-press (right-click)
  menu.
* Subtitle files are hidden from the list but are offered when playing.

### Local playback

**Watch** on a local card, or **«Локальный»** in the source list of an online
card, starts Lampa's native player. Inside the local episode list, pressing a
row starts that episode directly (no source picker) and the whole season is
loaded as a Lampa playlist for the next/previous panel buttons. The plugin
probes the file with `/probe`:

* **direct** — `GET /stream?type=…&name=…&token=…` for MP4/M4V/WebM with
  audio and video the browser can decode. Range requests make seeking
  instant; a 4K H.264/AV1 MP4 plays natively at 2160p.
* **VOD HLS** — for MKV/HEVC/other codecs or several audio tracks. The plugin
  calls `/hls/prepare?vod=1`, then hands the full-duration playlist to
  Lampa's hls.js. A seek only asks for another fragment; the server starts a
  new ffmpeg window at that position.

The quality menu is built from the file's real size. The original file is the
top entry (`1080p`, `720p`, `400p`, …). For a 4K/1440p source that cannot be
direct-played, a full-resolution entry such as `2160p · полный` is added, so
the transcode is not capped at 1080p; narrower encodes (1280, 960, 640 and
480 px wide) remain available for weak hardware. Selecting a quality opens a
VOD session at that width, restores the position and re-applies the selected
subtitle. A 704×400 AVI is shown as `400p`; there is no hidden 720p source
behind it.

The first fragments are prepared before the player opens (“Готовлю видео…”).
Audio tracks are Lampa voiceovers: selecting one destroys the video element,
opens a VOD session with the new audio index and the current quality width,
restores the previous position and re-applies the selected subtitle. Closing
the player stops the Lampa player, not the whole app.

Subtitles:

* sidecar files are served by `/stream` and offered as `RU · name.srt`;
* embedded text tracks are extracted by `/subtitle` (SRT/ASS/WebVTT) and
  cached by source file, so switching audio or reopening does not scan the
  MKV again; `?warm=1` starts or checks extraction without holding a long
  request open. `mkvextract` is used for MKV when installed, with ffmpeg as
  the fallback;
* forced/signs tracks are returned with `forced: true`; the client keeps them
  in the subtitle menu but does not auto-select them while a full track exists;
* PGS/DVD image subtitles are skipped because browsers cannot render them.

The old standalone `/player` page still exists for diagnostics and uses the
legacy copy/encode windows described below; the plugin does not open it.

### Mini player and resume

The panel's PiP button calls `Lampa.PlayerVideo.pip()`, which the plugin
replaces. With browser picture-in-picture support the film moves into the
system PiP window; otherwise the Lampa layer shrinks into a 26×14.6 em window
in the bottom-right corner. In both cases the player layer is hidden, the
`.player` class is removed, and `Lampa.Player.close` is guarded during the
switch so `Controller.toContent()` cannot destroy the video.

`Back`/`Esc` no longer restore the player: they navigate the catalog while
the video keeps playing. If the system PiP window closes (`Esc`, the OS
button or the end of the video), `leavepictureinpicture` switches playback to
the in-page mini window, so navigation continues. A **Сейчас играет / Now
playing** panel appears bottom-left with the poster, title, season/episode and
a **Продолжить / Resume** action; it participates in controller focus and
restores the full player when activated.

Local history lives in `localStorage` under `media_dl_local_history_v1` and
supplements `Favorite.add('history', …)`. Position is written to
`Lampa.Timeline` by the TMDB original title, so a local episode and its
torrent share one resume point. In parallel the plugin posts the real video
time to `/library/progress` every 10 seconds and on pause/close; the server
copy is what powers the tile progress bar and the **Continue** action after a
cache clear or on another device.

### VOD HLS transcoding

* `GET /hls/prepare?vod=1&type=&name=&audio=&width=` creates or reuses a
  full-duration session and returns `key`, `duration`, `segment`,
  `audio_index`, `mode`, `width`, `audio`, `subtitles` and probe metadata.
  `width` selects an encode width (quality switching); it is clamped to the
  source width.
* `GET /hls/index.m3u8?key=&token=` returns a VOD playlist that lists every
  fragment up front with `#EXT-X-ENDLIST`, so hls.js knows the real duration
  and can seek anywhere immediately. The session duration follows the video
  stream, so a longer audio or subtitle track cannot advertise a final
  fragment past the last frame. A partial last segment is folded into the
  previous one, which keeps the final request inside the file.
* `GET /hls/segment?key=&index=&name=&token=` waits up to 60 seconds for a
  VOD fragment (18 seconds for windowed sessions) and supports Range. If it
  is missing, the server starts ffmpeg at that absolute segment index
  (`-start_number`), producing `MEDIA_HLS_VOD_JOB_SEGMENTS` segments (30 by
  default) and prefetching `MEDIA_HLS_VOD_JOB_AHEAD` (8) more. Fragments from
  earlier windows stay on disk, so seeking back is instant.
* `GET /hls/init?key=&token=` serves the fMP4 initialization segment.
* `GET /hls/status?key=&token=` reports ready fragments, produced duration and
  percent.
* `GET /hls/subtitle?key=&index=&token=` extracts an embedded track from the
  session's source file; `/subtitle?type=&name=&index=&token=` does the same
  for a file path. Both accept the token in the query string. Add `warm=1`
  to `/subtitle` to start or check extraction without waiting and receive
  `{"ready": bool, "failed": bool}` (the native player uses this for both
  direct and HLS playback); `/hls/subtitle` serves the track and waits a few
  seconds for a small file. Extracted tracks are cached under
  `MEDIA_SUBTITLE_DIR`, separately from the HLS session cache.
* Output is fMP4 HLS (`init.mp4` + `seg_*.m4s`): H.264 1920-wide (or the
  source width, or an explicit full-resolution 4K entry), `ultrafast` CRF 24,
  AAC 160k, 4-second segments. The Russian audio track is preferred, then an
  untagged track, then the first one.
* Cached jobs live in `MEDIA_TRANSCODE_DIR` and the oldest are removed when the
  cache passes `MEDIA_TRANSCODE_CACHE_GB` or free space drops below
  `MEDIA_TRANSCODE_MIN_FREE_GB`.

Because fragments are produced on demand, hls.js can briefly run out of buffer
while ffmpeg writes the next one. The plugin raises `maxBufferLength` to 60 s
(`maxMaxBufferLength` 600 s, 90 s back buffer) and the fragment
time-to-first-byte to 62 s (`hls_manifest_timeout` 65 s), so a seek into a
fresh ffmpeg window is not mistaken for a failed fragment. Non-fatal
`bufferStalledError` / `bufferSeekOverHole` / `bufferNudgeOnStall` and
`fragLoadError` / `fragLoadTimeOut` / `fragParsingError` events are kept away
from Lampa's error panel while hls.js retries; a fatal stall on a local URL
nudges the playhead past the hole instead of showing the error screen.

No GPU is required. On a 4-core box encode runs around 0.7–1.2× realtime for
4K HEVC depending on the scene; very high-bitrate 4K HDR/Dolby Vision remuxes
can be slower than realtime. A 4K H.264/AV1 MP4 the browser can decode plays
directly at 2160p; otherwise the `2160p · полный` HLS entry encodes at the
real width, and the 1080p entry is smoother on weak hardware.

### Re-identification

Use **Определить заново… / Re-identify** on a folder or file:

1. The first screen offers **Enter TMDB/IMDB ID or link**, **Search by
   title**, **Enter manually** and **Cancel**. Pasting `12345`,
   `tt1234567`, a `themoviedb.org/movie/…` / `tv/…` URL or an IMDb URL is
   enough: the plugin resolves the title, year and type through TMDB and
   renames the item in one step.
2. Catalogue search shows the localized title, original title, year,
   poster and movie/series type. The manual form asks for an ID first and
   only falls back to title/year when no ID was given.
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
* When playing, sidecars for that episode are offered in the local player
  (the whole folder is used only when names carry no episode marker). SRT,
  VTT and ASS/SSA are converted to WebVTT in the browser.

### Season download

From a series, a season folder or an episode:

* **Download whole season N** uses `scope: "season"`, `season: N`,
  `file: ""`;
* the plugin searches for a season pack, shows size/seeds/tracker and sends
  the magnet; when a release is open, packs from its tracker are considered
  first and other trackers only fill missing seasons;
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

All endpoints except `/health`, `/healthz`, `/auth`, `/torznab`, `/offline/results`, `/offline/torznab` and `/stream` require:

```
Authorization: Bearer <token>
```

`/stream` accepts the token as `?token=` so a `<video>` element can use it.

### Public

| Method | Path | Description |
|---|---|---|
| `GET` | `/health` | Service status, qBittorrent reachability, free space, indexer count |
| `GET` | `/healthz` | Fast liveness check that does not call qBittorrent |
| `POST` | `/auth` | `{"pin":"1234"}` → `{"ok":true,"token":"…","expires":…}` |
| `GET` | `/torznab/api?q=…` | Aggregated Torznab XML (also `/torznab`, `/api`) |
| `GET` | `/offline/results?q=&type=&limit=` | Offline base in Lampa result shape |
| `GET` | `/offline/torznab?q=&type=&limit=` | Offline base as Torznab XML |
| `GET`/`HEAD` | `/stream?type=&name=&token=` | Range-capable file stream |

### Offline release base

| Method | Path | Body / query |
|---|---|---|
| `GET` | `/offline` | status: counts, sizes, last run, next run, TMDB catalogue age, base trackers and online indexer count |
| `POST` | `/offline/config` | `enabled`, `interval_hours`, `mode`, `queries`, `queries_per_run`, `auto_dump`, `pages`, `limit` |
| `POST` | `/offline/import` | `{"path":"…"}` or `{"url":"…"}` |
| `POST` | `/offline/refresh` | `{"mode":"harvest\|category\|dump"}`; defaults to the configured mode |
| `POST` | `/offline/dump` | write the popularity-ordered XML snapshot |
| `GET` | `/offline/dump` | download the current XML snapshot |

Imports accept plain XML and `.gz`, `.xz`, `.bz2` archives. The scheduler
checks every minute and refreshes the base when `interval_hours` has passed.

The default `harvest` mode builds its own catalogue: it reads popular movie
and series titles from TMDB (the key bundled with the installed Lampa player
is reused, or set `TMDB_API_KEY`), caches them in `api/offline/queries.json`
for a day, and searches a rotating slice of that list through Jackett. Titles
already present in the local library and optional `queries` are added to the
rotation. Each run advances `query_index`, so the whole catalogue is covered
over several runs without repeating the same searches. `category` mode keeps
the older behaviour of sweeping the latest releases in the movie/series
categories. The XML snapshot is ordered by TMDB popularity, then seeders and
downloads.

### Downloads

| Method | Path | Body |
|---|---|---|
| `POST` | `/download` | `magnet`, `title`, `file`, `season`, `episode`, `scope`, `card` |
| `POST` | `/organize` | none; runs the organizer now |
| `GET` | `/jobs` | — |
| `POST` | `/jobs/control` | `{"hash":"…","action":"pause|resume|cancel|remove"}` |
| `POST` | `/jobs/type` | `{"hash":"…","media_type":"movie|series"}` |
| `POST` | `/jobs/move` | `{"hash":"…","target_folder":"…","mode":"folder\|contents"}` |

`scope` is one of `movie`, `episode`, `season`, `series`. For `season`,
`season` is required and `episode` is ignored.

### Library

| Method | Path | Body / query |
|---|---|---|
| `GET` | `/library?type=all|movies|series` | — |
| `GET` | `/library/browse?type=&path=` | — |
| `GET` | `/library/folders?type=&path=` | every real folder under the library |
| `GET` | `/library/subtitles?type=&name=` | — |
| `GET` | `/library/seasons?type=&path=` | season/episode metadata for a local series |
| `GET` | `/library/find?type=&title=&original_title=&year=&tmdbid=` | — |
| `GET` | `/library/formats?type=` | — |
| `POST` | `/library/move` | `type`, `name`, `target_type`, `target_folder`, `new_name` |
| `POST` | `/library/gather` | `type`, `target_folder`, `sources` — flatten contents into target |
| `POST` | `/library/rename` | `type`, `name`, `new_name` |
| `POST` | `/library/mkdir` | `type`, `name`, `parent` |
| `POST` | `/library/delete` | `type`, `name`, `confirm:"DELETE"` |
| `POST` | `/library/rename_media` | `type`, `name`, `template`, `dry_run` |
| `POST` | `/library/identify` | `type`, `name`, `target_type`, `title`, `year`, `tmdb_id`, `imdb_id` |
| `POST` | `/library/attach_subtitle` | `type`, `name`, `subtitle`, `lang` |

`GET /library` also returns `disk: {total, used, free, library}` and
`usage: {movies, series}`. Disk values come from `shutil.disk_usage` on the
content mount; usage values are the summed sizes of the scanned sections.

### Playback

| Method | Path | Body / query |
|---|---|---|
| `GET` | `/player?type=&name=&token=&start=&audio=&copy=` | HTML player page |
| `GET` | `/hls.js` | vendored hls.js |
| `GET` | `/probe?type=&name=` | — |
| `GET` | `/stream?type=&name=&token=` | Range supported |
| `GET` | `/hls/prepare?vod=1&type=&name=&audio=` | Bearer token |
| `GET` | `/hls/index.m3u8?key=&token=` | VOD playlist (all fragments listed) |
| `GET` | `/hls/init?key=&token=` | fMP4 init segment |
| `GET` | `/hls/segment?key=&index=&name=&token=` | Range supported |
| `GET` | `/hls/status?key=&token=` | Ready fragments and percent |
| `GET` | `/hls/subtitle?key=&index=&token=` | Embedded text track |
| `GET` | `/subtitle?type=&name=&index=&token=` | Embedded text track by file |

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

## Local playback limitations

* **direct** needs a browser-supported container and codec. MKV is not a
  direct-play container here even with H.264/AAC; it goes through VOD HLS.
* **VOD HLS** is software H.264. Very high-bitrate 4K HEVC can encode slower
  than realtime on a 4-core host, so the `2160p · полный` entry may buffer
  while the 1080p entry stays smoother. Direct playback is instant when the
  MP4 is browser-compatible.
* One audio track per HLS session. Switching audio starts a new session and
  keeps the current position; it cannot switch without a short re-buffer.
* Embedded PGS/DVD image subtitles are skipped. Embedded SRT/ASS/WebVTT and
  sidecar SRT/VTT/ASS/SSA are supported. The first extraction from a large 4K
  remux can take a few minutes because the server reads the whole file; a
  toast shows the wait and the result is cached for later playback.
* `/stream` is a plain HTTP file server; it does not remux or transcode.
* Range requests are supported, so direct seeking is instant.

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
* Indexers behind Cloudflare: check FlareSolverr and the 120000 ms timeout.
* Cyrillic titles: set `striprussianletters = false`.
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

### Local playback fails with `manifestLoadError`

The player shows this when `/hls/index.m3u8` loads but points at a source
that ffmpeg cannot read. On an older installation the usual cause is a
relative media path in `/etc/default/media-api`:

```sh
MOVIES_DIR=./content/movies
SERIES_DIR=./content/series
```

The API starts in the install root, so reading the library works, but ffmpeg
runs inside its own cache directory. A relative source path points at
nothing, the playlist stays empty and hls.js reports `manifestLoadError`.
Current `media_api.py` resolves every media path to an absolute path at
startup. Update it and restart:

```bash
sudo systemctl restart media-api
journalctl -u media-api -n 50 --no-pager
```

If the error appears only for torrents, it is TorrServer's manifest, not the
local HLS path: check `docker logs torrserver` and whether the torrent is
streamable.

### Local playback fails at the end with `fragLoadError`

A container often runs a little past its last video frame: the audio or a
subtitle track is longer than the picture. An older playlist used the
container length and advertised a final fragment that started at EOF; ffmpeg
produced nothing and `/hls/segment` returned 404, so hls.js raised
`fragLoadError` or `fragLoadTimeOut` at the end of the episode.

Current versions use the video-stream duration (or the last video packet when
the stream has no duration), fold a short final segment into the previous one,
and wait up to 60 seconds for an on-demand VOD fragment. The player also hides
non-fatal fragment errors while hls.js retries them. Update `media_api.py` and
`modification.js`, restart `media-api`, and reload Lampa. The `v3` cache key
means old playlists are not reused.

If it still happens, collect:

```bash
journalctl -u media-api -n 100 --no-pager | grep -E 'transcode|unavailable'
ffprobe -v error -show_entries format=duration \
  -show_entries stream=index,codec_type,duration:stream_tags=DURATION \
  -of json '/opt/media/content/series/.../S01E21.mkv'
```

The warning
`transcode: vod <key> segment <n> unavailable (count=…, duration=…)` shows
which fragment the server could not produce.

### Local playback does not start

* Check `journalctl -u media-api` for `transcode:` messages and whether
  `/probe` reports `compatible: true` (direct) or a VOD HLS session.
* `/hls/status?key=…` shows ready fragments, produced duration and percent.
* `/probe` results are cached on disk (`api/probe-cache.json`), so the first
  play of a file can be slow while later plays are instant. An active download
  on the same disk also slows the header read; `HTTP 0` used to mean a timeout,
  now the real reason is shown.
* A `Cannot redefine property: enabled` error would come from an old Lampa
  build; the plugin avoids the code path that triggers it. Update Lampa or
  report the version.
* VOD HLS encode can be slower than realtime for high-bitrate 4K HEVC;
  choose the 1080p entry rather than `2160p · полный` on a weak host.
* Confirm the file is reachable:
  `curl -I 'http://127.0.0.1:8099/stream?...'`.
* For subtitles, check that `/subtitle?...&index=…` returns 200. PGS/DVD
  tracks are intentionally skipped.

### Season download grabs the whole pack

* Check the server log for `episode scope` / priority messages.
* The pack may not contain parseable `SxxExx` names. Rename or use the
  current-episode scope.

### Rename says files already exist

* The target names collide. The API refuses to overwrite. Rename or remove
  the conflicting file first.

### An indexer's cold start is slow

* Enable `media-indexer-warm.timer`; the first search after a long idle may
  still take ~64 seconds.

### Lampa shows old settings

* Run **Update software and plugin** (menu option 6) and reload the page. The
  regenerated `setup.js` re-applies the connection-critical keys when its
  version hash changes. If a key was edited manually afterwards, clear the
  site data or change it in Lampa settings.

### Plugin is not loaded

* Confirm `http://YOUR_SERVER_IP/plugins/modification.js` returns JavaScript.
* Check the browser console for `media: helper loaded`.
* Do not delete the file when updating Lampa.

---

## Security

* `secrets.json` contains the download PIN, the qBittorrent password and the
  Jackett admin password. Keep it `chmod 600`, owned by root. Never commit it.
* The installer also writes a readable copy to `secrets/credentials.txt`,
  `/root/media-credentials.txt` and the SSH user's home as
  `media-credentials.txt` (mode 600). Delete those copies after you have
  stored the passwords in a password manager.
* The Jackett API key is a credential. It lives in Jackett’s
  `ServerConfig.json` and in `setup.js` (because the browser must query
  Jackett). Do not publish your real `setup.js`.
* Tokens are random 32-byte URL-safe strings, valid for a configurable time
  (default 12 hours), stored in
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
`plugins/modification.js`. Re-run `prepare-lampa.py` if the server IP address or
Jackett key changed.

### Updating this repository

Run the installer and choose **Update software and plugin** (menu option 6).
It replaces `media_api.py`, `player.html`, `modification.js`, `health.sh`, the
other scripts and the systemd units, regenerates `setup.js` and restarts only
what changed. It also points TorrServer's Torznab search at media-api without
touching the other TorrServer settings. If you prefer to do it by hand, replace
those files, run `prepare-lampa.py` again, restart `media-api` and reload Lampa.

### Backups

Back up at least:

* `/opt/media/secrets/secrets.json`
* `/opt/media/api/jobs.db`
* `/opt/media/jackett/config/`
* `/opt/media/qbittorrent/config/`
* `/opt/media/jellyfin/config/`
* `/opt/media/content/` (media files)

---

## Legal

- [Disclaimer and acceptable use](DISCLAIMER.md)
- [Privacy and log policy](PRIVACY.md)
- [Security policy](SECURITY.md)
- [Third-party components and licences](THIRD_PARTY.md), with licence texts in
  [`licenses/`](licenses/)

The project ships no media, tracker catalogue, indexer names or credentials.
You are responsible for the indexers and content you configure and for
complying with the law in your jurisdiction. Copyright or other complaints:
**me@entitybtw.ru**.

## License

The project is MIT-licensed. See [LICENSE](LICENSE). Third-party components
keep their own licences; see [THIRD_PARTY.md](THIRD_PARTY.md).

