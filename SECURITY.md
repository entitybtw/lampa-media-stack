# Security Policy

## Supported versions

Security fixes are applied to the `main` branch. Older commits, forks and
third-party images are not supported by this project.

## Reporting a vulnerability

Please email **me@entitybtw.ru** with:

- a short description and the affected file or component;
- steps to reproduce, or a proof of concept;
- the impact you believe it has;
- your name or handle, if you want credit.

Do not open a public issue for a vulnerability that could put users at risk.
We will try to acknowledge the report, investigate it and coordinate a fix and
disclosure timeline with you. This is a volunteer project, so response times
are best effort and no bug bounty is offered.

## Scope

In scope:

- `install.sh`, `health.sh` and the systemd units;
- `media_api.py`, `gateway_proxy.py`, `prepare-lampa.py`, `warm_indexer.py`;
- `modification.js` and `player.html`;
- the Compose file and the TorrServer build files.

Out of scope:

- vulnerabilities in Jackett, qBittorrent, Jellyfin, TorrServer, Lampa,
  FlareSolverr, nginx, Python, FFmpeg, GStreamer or the base images - report
  those upstream;
- misconfiguration of a particular deployment;
- legal or copyright complaints - see [`DISCLAIMER.md`](DISCLAIMER.md).

## Good-faith research

We will not pursue legal action against researchers who act in good faith,
avoid privacy violations and data destruction, and give us reasonable time to
fix an issue before public disclosure.
