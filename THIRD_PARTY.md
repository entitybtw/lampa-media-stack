# Third-Party Components and Licences

This project is licensed under the MIT License (see [`LICENSE`](LICENSE)).
It installs, pulls or downloads independent third-party components. They are
not linked into this project's code and keep their own licences.

| Component | Used as | Licence | Licence text |
|---|---|---|---|
| Jackett | indexer proxy (container) | GPL-2.0-only | [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| qBittorrent | torrent client (container) | GPL-2.0-or-later (source); GPL-3.0-or-later (binary) with a special exception | [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt), [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt) |
| Jellyfin | optional media server (container) | GPL-2.0-only | [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| TorrServer | torrent streaming server (downloaded binary) | GPL-3.0-only | [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt) |
| Lampa | web UI (downloaded archive) | GPL-2.0-only | [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| FlareSolverr | optional challenge solver (container) | MIT | [`licenses/MIT.txt`](licenses/MIT.txt) |
| hls.js | HLS playback (shipped with Lampa) | Apache-2.0 | [`licenses/Apache-2.0.txt`](licenses/Apache-2.0.txt) |
| nginx | static web server (container) | BSD-2-Clause | [`licenses/BSD-2-Clause.txt`](licenses/BSD-2-Clause.txt) |
| Python | runtime for `gateway_proxy.py` and media-api | PSF-2.0 | [`licenses/PSF-2.0.txt`](licenses/PSF-2.0.txt) |
| GStreamer | transcoding inside the TorrServer image | LGPL-2.1-or-later | [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| FFmpeg | transcoding inside the TorrServer image | LGPL-2.1-or-later or GPL-2.0-or-later, depending on the build | [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt), [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| Debian base image | base for the TorrServer image | multiple free-software licences | see `/usr/share/doc/*/copyright` in the image |
| LinuxServer.io images | Jackett, qBittorrent and Jellyfin containers | GPL-3.0 for the image build scripts; the applications keep their own licences | [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt) |

## Notes

- The repository does not redistribute the third-party binaries or container
  images. They are pulled from their registries or downloaded from their
  upstream release pages at install time.
- The full copyright notices and any additional terms are in the upstream
  projects and in the images you pull. If you redistribute a built image or a
  binary, keep the upstream notices and comply with the corresponding licence.
- GPL components run as separate services or processes. This project does not
  combine them with its MIT-licensed code into a single work.
- Nothing in this file changes the licence of this project or grants rights to
  third-party trademarks.
