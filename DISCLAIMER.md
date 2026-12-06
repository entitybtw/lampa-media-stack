# Disclaimer and Acceptable Use

**This is not legal advice.** Laws differ by country and change over time.
If you plan to publish, host or commercially use this project, have a local
lawyer review it.

## 1. What this project is

Lampa Media Stack is self-hosted infrastructure software. It installs and
connects independent services (a web UI, a search proxy, a torrent client and
optional media servers) so that a user can search, play and organise media on
their own hardware.

## 2. What this project is not

The repository does **not** contain, host, index, provide or distribute:

- media files or links to media files;
- a catalogue of trackers or indexers;
- tracker domains, indexer definitions or credentials;
- a curated list of sources for copyrighted content.

The installer ships no indexer names. An optional indexer list can be supplied
by the operator at runtime through `LAMPA_INDEXERS`, `LAMPA_INDEXERS_FILE` or
`LAMPA_INDEXERS_URL`. That list is created and controlled by the operator, not
by this project.

## 3. Your responsibility

You are responsible for:

- the indexers, trackers, accounts and credentials you configure;
- the content you search for, download, store, stream or share;
- complying with copyright law, database rights, contract law and the terms of
  any third-party service you use;
- complying with the laws of your country, including rules on circumvention of
  technical measures and on anonymous or proxied network traffic;
- securing your installation, secrets, logs and backups.

Downloading or sharing copyrighted material without permission may be illegal
in your jurisdiction. This project does not authorise or encourage it.

## 4. Acceptable use

You must not use this project to:

- infringe intellectual property rights or other rights of third parties;
- distribute malware, unlawful content or content that sexualises minors;
- harass, stalk, dox or threaten anyone;
- evade lawful sanctions or access controls where doing so is illegal;
- operate a public service that knowingly facilitates the above.

## 5. Third-party software and services

Jackett, qBittorrent, Jellyfin, TorrServer, Lampa, FlareSolverr, nginx,
Python, FFmpeg, GStreamer and other components are independent projects. They
have their own licences, terms of service and privacy policies. See
[`THIRD_PARTY.md`](THIRD_PARTY.md) and the [`licenses/`](licenses/) directory.

This project is not affiliated with, endorsed by or sponsored by any of those
projects, any tracker, indexer or media provider. Trademarks belong to their
owners.

## 6. Copyright and other complaints

If you believe that material in this repository infringes your rights, or that
the project is being used in a way that infringes them, contact:

**me@entitybtw.ru**

Please include:

- your name and contact details;
- the right you claim and the material concerned;
- the exact URL or repository path;
- a statement that you have a good-faith belief that the use is unauthorised;
- a statement that the information is accurate and that you are authorised to
  act for the rights holder.

We will review the request and, where appropriate, remove or modify the
material or ask the operator of the deployment to do so. We may ask for
clarification and may keep a record of the complaint for legal purposes.

## 7. No warranty

The software is provided "as is", without warranty of any kind, express or
implied, including but not limited to the warranties of merchantability,
fitness for a particular purpose and non-infringement. See [`LICENSE`](LICENSE).

## 8. Limitation of liability

To the maximum extent permitted by law, the authors and contributors are not
liable for any claim, damage or other liability arising from the use of the
software or from the content, services or indexers configured by the operator.

## 9. Changes

This document may be updated. The current version is always in the repository.
Continued use after a change means you accept the updated document.
