# Privacy and Log Policy

This project does not include telemetry, analytics, advertising or a remote
account system. The authors do not receive data from your installation.

## 1. Network connections

The installer and the running stack connect only to endpoints that are needed
for the installation or that the operator configures:

- the repository and archive URLs in `install.sh`;
- the Lampa release URL;
- the TorrServer release URL;
- Docker registries when images are pulled;
- the optional indexer list URL (`LAMPA_INDEXERS_URL`), if set;
- Jackett, qBittorrent, TorrServer and other services you configure.

Those third-party services have their own privacy policies. The project does
not control them.

## 2. Data stored locally

Depending on the features you enable, the installation stores:

- `secrets/secrets.json` and `/etc/default/media-api` (PIN, qBittorrent
  credentials, indexer allowlist, paths, ports);
- `secrets/gateway.env` (proxy settings);
- Jackett, qBittorrent and Jellyfin configuration and databases;
- `api/jobs.db` (download/transcode job history);
- `probe-cache.json` (local playback probe cache);
- service logs;
- the media files themselves.

These files stay on your machine unless you copy or publish them. The
repository's `.gitignore` excludes runtime data and secrets.

## 3. Logs

Service logs may contain personal data, for example IP addresses, user agents,
search queries, torrent names, tracker URLs and timestamps. The example Compose
file limits container logs to 10 MB × 3 files, but you control the real
retention.

Recommendations:

- do not publish logs or attach them to public issues without redaction;
- keep retention as short as your debugging needs allow;
- restrict access to the host and to the log directory;
- rotate and delete logs you no longer need.

## 4. Legal basis and your role

If you run an installation that other people use, you are normally the data
controller for the data it processes. You are responsible for providing a
privacy notice, answering data-subject requests and complying with applicable
law (for example the GDPR, where it applies).

## 5. Data-subject and privacy requests

For privacy questions about this repository itself, contact:

**me@entitybtw.ru**

For data held by a particular installation, contact the operator of that
installation. The authors do not have access to it.

## 6. Changes

This policy may be updated. The current version is always in the repository.
