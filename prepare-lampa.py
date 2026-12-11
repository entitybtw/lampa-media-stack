#!/usr/bin/env python3
"""Generate Lampa's setup.js from the LAN address and Jackett API key.

Environment:
  MEDIA_ROOT              installation root (default: /opt/media)
  MEDIA_LAN_IP            host address reachable from the TV/browser (required)
  MEDIA_EXTERNAL_ADDRESSES
                          comma-separated external hosts, optionally with the
                          Lampa web port (``host`` or ``host:port``).  Each
                          host gets its own entry in setup.js, so opening
                          Lampa through a DDNS name uses that name for the
                          API, TorrServer and Jackett instead of the LAN IP.

The script reads the API key from Jackett's ServerConfig.json, so the key is
never hard-coded in this repository.
"""
import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(os.environ.get("MEDIA_ROOT", "/opt/media"))
HTML = ROOT / "lampa" / "html"
INDEX = HTML / "index.html"
SETUP = HTML / "setup.js"
JACKETT_CONFIG = ROOT / "jackett" / "config" / "Jackett" / "ServerConfig.json"
LAN_IP = os.environ.get("MEDIA_LAN_IP", "").strip()
EXTERNAL_ADDRESSES = os.environ.get("MEDIA_EXTERNAL_ADDRESSES", "").strip()
JACKETT_PORT = os.environ.get("JACKETT_PORT", "9117").strip() or "9117"
TORRSERVER_PORT = os.environ.get("TORRSERVER_PORT", "8090").strip() or "8090"
MEDIA_API_PORT = os.environ.get("MEDIA_API_PORT", "8099").strip() or "8099"

HOST_RE = re.compile(r"^[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?$")


def valid_host(host):
    if not HOST_RE.match(host) or ".." in host:
        return False
    return all(
        0 < len(label) <= 63 and not label.startswith("-") and not label.endswith("-")
        for label in host.split(".")
    )


def parse_address(value, default_port=80):
    """Return (host, web_port) for ``host`` / ``host:port`` / a URL."""
    value = str(value or "").strip()
    value = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://", "", value)
    value = value.split("/", 1)[0].strip().lower()
    if not value or value.startswith("["):
        return None
    port = default_port
    host = value
    if ":" in value:
        host, raw_port = value.rsplit(":", 1)
        if not raw_port.isdigit():
            return None
        port = int(raw_port)
    if not valid_host(host) or not 1 <= port <= 65535:
        return None
    return host, port


def build_hosts():
    """Map every known hostname to the ports Lampa must use there."""
    hosts = {}

    def add(value, default_port=80):
        parsed = parse_address(value, default_port)
        if not parsed:
            return
        host, web_port = parsed
        hosts[host] = {
            "lampa_port": web_port,
            "jackett_port": int(JACKETT_PORT),
            "torrserver_port": int(TORRSERVER_PORT),
            "api_port": int(MEDIA_API_PORT),
        }

    add(LAN_IP)
    for item in re.split(r"[,;\s]+", EXTERNAL_ADDRESSES):
        add(item)
    return hosts



def ensure_loader():
    if not INDEX.exists():
        raise SystemExit("missing %s" % INDEX)
    text = INDEX.read_text(encoding="utf-8")
    if "setup.js" in text:
        return
    match = re.search(r"<body([^>]*)>", text, re.IGNORECASE)
    if not match:
        raise SystemExit("could not find <body> in index.html")
    tag = match.group(0)
    text = text.replace(tag, tag + '\n    <script src="setup.js"></script>', 1)
    INDEX.write_text(text, encoding="utf-8")
    print("index.html: setup.js loader added")


def read_api_key():
    if not JACKETT_CONFIG.exists():
        raise SystemExit("missing %s" % JACKETT_CONFIG)
    with JACKETT_CONFIG.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    key = data.get("APIKey") or data.get("ApiKey") or data.get("api_key")
    if not key:
        raise SystemExit("API key not found in Jackett ServerConfig.json")
    return key


# These keys decide whether the browser can find Jackett, TorrServer and
# media-api.  They are applied again whenever the generated configuration
# changes, because a stale value left in localStorage by an earlier install is
# the usual reason Lampa shows "download server unavailable", loses the
# Torrents tab or cannot play local files.
CRITICAL_KEYS = (
    "parser_use",
    "parser_torrent_type",
    "parser_use_link",
    "jackett_url",
    "jackett_key",
    "torrserver_url",
    "torrserver_use_link",
    "torrserver_search_type",
    "torrserver_auth",
    "torrserver_gts",
    "media_api_host",
    "media_api_port",
)


def config_version(values, hosts):
    payload = {
        "critical": {key: values.get(key, "") for key in CRITICAL_KEYS},
        "hosts": hosts,
    }
    raw = json.dumps(payload, ensure_ascii=False, sort_keys=True)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


def write_setup(key):
    if not LAN_IP:
        raise SystemExit("set MEDIA_LAN_IP to the host address, e.g. YOUR_LAN_IP")
    values = {
        "language": "ru",
        "parser_use": "true",
        "parser_torrent_type": "torrserver",
        "parser_use_link": "one",
        "jackett_url": "%s:%s" % (LAN_IP, JACKETT_PORT),
        "jackett_key": key,
        "torrserver_url": "%s:%s" % (LAN_IP, TORRSERVER_PORT),
        "torrserver_use_link": "one",
        "torrserver_search_type": "both",
        "torrserver_auth": "false",
        "torrserver_gts": "true",
        "media_api_host": LAN_IP,
        "media_api_port": MEDIA_API_PORT,
    }
    hosts = build_hosts()
    body = json.dumps(values, ensure_ascii=False, indent=2)
    hosts_body = json.dumps(hosts, ensure_ascii=False, indent=2, sort_keys=True)
    critical = json.dumps(CRITICAL_KEYS, ensure_ascii=False)
    version = config_version(values, hosts)
    content = """/* Auto-generated by media-stack. Re-run prepare-lampa.py after changing the IP, external addresses or Jackett key. */
(function () {
  var configVersion = "%s";
  var versionKey = "media_stack_config_version";
  var defaults = %s;
  var hosts = %s;
  var critical = %s;
  var here = "";
  try {
    here = String(window.location.hostname || "").toLowerCase();
  } catch (e) {}
  var host = here && Object.prototype.hasOwnProperty.call(hosts, here) ? hosts[here] : null;
  if (host) {
    defaults.jackett_url = here + ":" + host.jackett_port;
    defaults.torrserver_url = here + ":" + host.torrserver_port;
    defaults.media_api_host = here;
    defaults.media_api_port = String(host.api_port);
  }
  try {
    var force = window.localStorage.getItem(versionKey) !== configVersion;
    for (var key in defaults) {
      if ((force && critical.indexOf(key) !== -1) || window.localStorage.getItem(key) === null) {
        window.localStorage.setItem(key, defaults[key]);
      }
    }
    if (force) {
      window.localStorage.setItem(versionKey, configVersion);
    }
  } catch (e) {}
})();
""" % (version, body, hosts_body, critical)
    SETUP.write_text(content, encoding="utf-8")
    os.chmod(SETUP, 0o644)
    print("setup.js written: %s" % SETUP)
    for host in sorted(hosts):
        print("  host %s -> api :%s, TorrServer :%s, Jackett :%s" %
              (host, hosts[host]["api_port"], hosts[host]["torrserver_port"],
               hosts[host]["jackett_port"]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ensure-script-only", action="store_true")
    args = parser.parse_args()

    ensure_loader()
    if args.ensure_script_only:
        if not SETUP.exists():
            write_setup("")
        return

    write_setup(read_api_key())
    print("Lampa preconfigured for %s" % LAN_IP)
    if EXTERNAL_ADDRESSES:
        print("External addresses: %s" % EXTERNAL_ADDRESSES)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        raise
