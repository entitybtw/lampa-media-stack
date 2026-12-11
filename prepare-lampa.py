#!/usr/bin/env python3
"""Generate Lampa's setup.js from the LAN address and Jackett API key.

Environment:
  MEDIA_ROOT              installation root (default: /opt/media)
  MEDIA_LAN_IP            host address reachable from the TV/browser (required)
  MEDIA_EXTERNAL_ADDRESSES
                          comma-separated external hosts, optionally with the
                          Lampa web port (``host`` or ``host:port``).

The generated setup.js also reads ``location.hostname`` at runtime.  Any
dotted name the page is opened through is used for media-api, TorrServer and
Jackett automatically, so a DDNS/tunnel name that publishes the same service
ports works even when it is not listed here.  Known names and per-name service
ports come from ``<root>/secrets/external-addresses.conf`` (written by the
installer) or from the CLI:

  prepare-lampa.py --external lampa.example.org \\
      --external-service lampa.example.org=8099,8090,9117

With ``--external-slugs /api,/torr,/jackett`` (or the
``secrets/external-slugs.conf`` file written by the installer) every external
hostname uses the Lampa web port for all services and reaches them through
path prefixes.  The bundled Lampa nginx then proxies ``/api`` to media-api,
``/torr`` to TorrServer and ``/jackett`` to Jackett, so no extra ports have to
be forwarded.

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
EXTERNAL_CONF = ROOT / "secrets" / "external-addresses.conf"
EXTERNAL_SLUGS_CONF = ROOT / "secrets" / "external-slugs.conf"
JACKETT_CONFIG = ROOT / "jackett" / "config" / "Jackett" / "ServerConfig.json"
LAN_IP = os.environ.get("MEDIA_LAN_IP", "").strip()
EXTERNAL_ADDRESSES = os.environ.get("MEDIA_EXTERNAL_ADDRESSES", "").strip()
JACKETT_PORT = os.environ.get("JACKETT_PORT", "9117").strip() or "9117"
TORRSERVER_PORT = os.environ.get("TORRSERVER_PORT", "8090").strip() or "8090"
MEDIA_API_PORT = os.environ.get("MEDIA_API_PORT", "8099").strip() or "8099"

DEFAULT_SLUGS = ("/api", "/torr", "/jackett")
EXTERNAL_SLUG_MODE = False
EXTERNAL_SLUGS = DEFAULT_SLUGS

HOST_RE = re.compile(r"^[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?$")
SLUG_RE = re.compile(r"^/[A-Za-z0-9._~/-]+$")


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


def default_service_ports():
    return int(MEDIA_API_PORT), int(TORRSERVER_PORT), int(JACKETT_PORT)


def parse_service_ports(value):
    """Accept ``api,torrserver,jackett`` in any of , ; : / space form."""
    parts = [part for part in re.split(r"[,;:/\s]+", str(value or "").strip()) if part]
    if not parts:
        return None
    if len(parts) != 3:
        return None
    try:
        ports = tuple(int(part) for part in parts)
    except ValueError:
        return None
    if any(port < 1 or port > 65535 for port in ports):
        return None
    return ports


def normalize_slug(value):
    text = str(value or "").strip()
    if not text:
        return None
    if not text.startswith("/"):
        text = "/" + text
    text = text.rstrip("/")
    if not text or text == "/":
        return None
    if not SLUG_RE.match(text):
        return None
    if ".." in text.replace("//", "/"):
        return None
    return text


def parse_slugs(value):
    """Return (api, torrserver, jackett) path prefixes or None.

    Accepts ``/api,/torr,/jackett`` and ``api=/api,torr=/torr,jackett=/jackett``.
    """
    text = str(value or "").strip()
    if not text:
        return None
    if "=" in text:
        mapping = {}
        for item in re.split(r"[,;|\s]+", text):
            if not item:
                continue
            name, sep, path = item.partition("=")
            if not sep:
                return None
            name = name.strip().lower()
            if name in ("api", "media", "media_api"):
                mapping["api"] = path
            elif name in ("torr", "torrserver", "ts"):
                mapping["torrserver"] = path
            elif name in ("jackett", "jack", "indexer"):
                mapping["jackett"] = path
            else:
                return None
        parts = [mapping.get("api"), mapping.get("torrserver"), mapping.get("jackett")]
    else:
        parts = [part for part in re.split(r"[,;|\s]+", text) if part]
        if len(parts) != 3:
            return None
    slugs = tuple(normalize_slug(part) for part in parts)
    if any(not slug for slug in slugs) or len(set(slugs)) != 3:
        return None
    return slugs


def read_slugs_conf():
    """Read secrets/external-slugs.conf written by install.sh.

    Format: ``enabled|api|torrserver|jackett`` (comments allowed).  A plain
    ``/api|/torr|/jackett`` line is accepted as well.
    """
    if not EXTERNAL_SLUGS_CONF.exists():
        return None
    try:
        lines = EXTERNAL_SLUGS_CONF.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = [part.strip() for part in line.split("|")]
        if len(parts) == 4 and parts[0] in ("0", "1"):
            if parts[0] != "1":
                return None
            return parse_slugs(",".join(parts[1:]))
        return parse_slugs("|".join(parts))
    return None


def read_external_conf():
    """Read enabled records from secrets/external-addresses.conf.

    The file is written by install.sh as ``host|web_port|forwarded|enabled``
    or, when a name publishes the services on different ports,
    ``host|web_port|forwarded|enabled|api_port|torrserver_port|jackett_port``.
    """
    records = {}
    if not EXTERNAL_CONF.exists():
        return records
    try:
        lines = EXTERNAL_CONF.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return records
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [part.strip() for part in line.split("|")]
        if len(parts) not in (4, 7):
            continue
        host = parts[0].lower()
        if not valid_host(host):
            continue
        if parts[3] != "1":
            continue
        try:
            web_port = int(parts[1]) if parts[1] else 80
        except ValueError:
            continue
        if not 1 <= web_port <= 65535:
            continue
        ports = parse_service_ports(",".join(parts[4:7])) if len(parts) == 7 else None
        if ports is None:
            ports = default_service_ports()
        records[host] = {"web_port": web_port, "ports": ports}
    return records


def build_hosts(cli_external=None, cli_services=None):
    """Map every known hostname to the ports Lampa must use there.

    The file written by the installer wins for its hosts, so an address with
    custom service ports keeps them.  Environment and CLI values only add
    hosts or update the web port.
    """
    hosts = {}

    def add(host, web_port, ports):
        hosts[host] = {
            "lampa_port": web_port,
            "api_port": ports[0],
            "torrserver_port": ports[1],
            "jackett_port": ports[2],
        }

    for host, meta in read_external_conf().items():
        add(host, meta["web_port"], meta["ports"])

    def add_value(value):
        parsed = parse_address(value, 80)
        if not parsed:
            return
        host, web_port = parsed
        current = hosts.get(host)
        if current:
            ports = (
                current["api_port"],
                current["torrserver_port"],
                current["jackett_port"],
            )
        else:
            ports = default_service_ports()
        add(host, web_port, ports)

    add_value(LAN_IP)
    for item in re.split(r"[,;\s]+", EXTERNAL_ADDRESSES):
        add_value(item)
    for item in cli_external or []:
        add_value(item)

    for item in cli_services or []:
        host, _, value = str(item).partition("=")
        host = host.strip().lower()
        ports = parse_service_ports(value)
        if not valid_host(host) or not ports:
            continue
        current = hosts.get(host)
        web_port = current["lampa_port"] if current else 80
        add(host, web_port, ports)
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
    "media_api_path",
)


def config_version(values, hosts):
    payload = {
        # Bump when the generated runtime logic changes.  It forces one
        # refresh of the critical keys in browsers that already stored the
        # previous (LAN-only) values.
        "schema": 3,
        "critical": {key: values.get(key, "") for key in CRITICAL_KEYS},
        "hosts": hosts,
        "slug_mode": EXTERNAL_SLUG_MODE,
        "slugs": list(EXTERNAL_SLUGS) if EXTERNAL_SLUG_MODE else [],
    }
    raw = json.dumps(payload, ensure_ascii=False, sort_keys=True)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


def write_setup(key, hosts=None):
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
        "media_api_path": "",
    }
    if hosts is None:
        hosts = build_hosts()
    api_port, torrserver_port, jackett_port = default_service_ports()
    body = json.dumps(values, ensure_ascii=False, indent=2)
    hosts_body = json.dumps(hosts, ensure_ascii=False, indent=2, sort_keys=True)
    critical = json.dumps(CRITICAL_KEYS, ensure_ascii=False)
    slugs = json.dumps(
        {
            "api": EXTERNAL_SLUGS[0] if EXTERNAL_SLUG_MODE else "",
            "torrserver": EXTERNAL_SLUGS[1] if EXTERNAL_SLUG_MODE else "",
            "jackett": EXTERNAL_SLUGS[2] if EXTERNAL_SLUG_MODE else "",
        },
        ensure_ascii=False,
    )
    version = config_version(values, hosts)
    content = """/* Auto-generated by media-stack. Re-run prepare-lampa.py after changing the IP, external addresses or Jackett key. */
(function () {
  var configVersion = "%s";
  var versionKey = "media_stack_config_version";
  var defaults = %s;
  var hosts = %s;
  var critical = %s;
  var defaultPorts = { api: %d, torrserver: %d, jackett: %d };
  var slugMode = %s;
  var slugs = %s;
  var lanHost = %s;
  var here = "";
  var pageHost = "";
  var pagePort = "80";
  try {
    here = String(window.location.hostname || "").toLowerCase();
    pageHost = String(window.location.host || here);
    pagePort = String(window.location.port ||
      (window.location.protocol === "https:" ? "443" : "80"));
  } catch (e) {}
  var host = here && Object.prototype.hasOwnProperty.call(hosts, here) ? hosts[here] : null;
  // Use the address the page was opened through.  A DDNS/tunnel name that
  // publishes the same service ports then works without re-running the
  // installer.  Single-label LAN names keep using MEDIA_LAN_IP.
  var dynamicHost = here &&
    (here.indexOf(".") !== -1 || here.indexOf(":") !== -1) &&
    here !== "localhost" && here !== "127.0.0.1" &&
    here !== "::1" && here !== "[::1]";
  var isLan = here && here === lanHost;
  if (slugMode && !isLan) {
    // One external address and port: nginx in the Lampa container proxies
    // every service under a path prefix, so no service ports are exposed.
    defaults.jackett_url = pageHost + slugs.jackett;
    defaults.torrserver_url = pageHost + slugs.torrserver;
    defaults.media_api_host = here;
    defaults.media_api_port = pagePort;
    defaults.media_api_path = slugs.api;
  } else if (host) {
    defaults.jackett_url = here + ":" + host.jackett_port;
    defaults.torrserver_url = here + ":" + host.torrserver_port;
    defaults.media_api_host = here;
    defaults.media_api_port = String(host.api_port);
    defaults.media_api_path = "";
  } else if (dynamicHost) {
    defaults.jackett_url = here + ":" + defaultPorts.jackett;
    defaults.torrserver_url = here + ":" + defaultPorts.torrserver;
    defaults.media_api_host = here;
    defaults.media_api_port = String(defaultPorts.api);
    defaults.media_api_path = "";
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
""" % (version, body, hosts_body, critical, api_port, torrserver_port, jackett_port,
       json.dumps(EXTERNAL_SLUG_MODE), slugs, json.dumps(LAN_IP))
    SETUP.write_text(content, encoding="utf-8")
    os.chmod(SETUP, 0o644)
    print("setup.js written: %s" % SETUP)
    for host in sorted(hosts):
        print("  host %s -> api :%s, TorrServer :%s, Jackett :%s" %
              (host, hosts[host]["api_port"], hosts[host]["torrserver_port"],
               hosts[host]["jackett_port"]))
    if EXTERNAL_SLUG_MODE:
        print("  external slug mode: api %s, TorrServer %s, Jackett %s" %
              EXTERNAL_SLUGS)


def main():
    global MEDIA_API_PORT, TORRSERVER_PORT, JACKETT_PORT
    global EXTERNAL_SLUG_MODE, EXTERNAL_SLUGS
    parser = argparse.ArgumentParser()
    parser.add_argument("--ensure-script-only", action="store_true")
    parser.add_argument(
        "--external",
        action="append",
        default=[],
        metavar="HOST[:WEB_PORT]",
        help="extra external Lampa address (repeatable)",
    )
    parser.add_argument(
        "--external-service",
        action="append",
        default=[],
        metavar="HOST=API,TORRSERVER,JACKETT",
        help="service ports published under an external host (repeatable)",
    )
    parser.add_argument(
        "--external-slugs",
        nargs="?",
        const=",".join(DEFAULT_SLUGS),
        default=None,
        metavar="API,TORRSERVER,JACKETT",
        help="serve external services through path prefixes on the Lampa port",
    )
    parser.add_argument(
        "--no-external-slugs",
        action="store_true",
        help="disable path-prefix mode even if secrets/external-slugs.conf enables it",
    )
    parser.add_argument("--api-port", type=int, help="media-api port")
    parser.add_argument("--torrserver-port", type=int, help="TorrServer port")
    parser.add_argument("--jackett-port", type=int, help="Jackett port")
    args = parser.parse_args()

    if args.api_port:
        MEDIA_API_PORT = str(args.api_port)
    if args.torrserver_port:
        TORRSERVER_PORT = str(args.torrserver_port)
    if args.jackett_port:
        JACKETT_PORT = str(args.jackett_port)

    slugs = None
    if args.no_external_slugs:
        slugs = None
    elif args.external_slugs is not None:
        slugs = parse_slugs(args.external_slugs)
        if slugs is None:
            parser.error("invalid --external-slugs, use e.g. /api,/torr,/jackett")
    else:
        env_slugs = os.environ.get("MEDIA_EXTERNAL_SLUGS", "").strip()
        if env_slugs:
            lowered = env_slugs.lower()
            if lowered in ("0", "off", "no", "false", "disable", "disabled"):
                slugs = None
            elif lowered in ("1", "on", "yes", "true", "enable", "enabled"):
                slugs = DEFAULT_SLUGS
            else:
                slugs = parse_slugs(env_slugs)
                if slugs is None:
                    parser.error("invalid MEDIA_EXTERNAL_SLUGS, use e.g. /api,/torr,/jackett")
        else:
            slugs = read_slugs_conf()
    EXTERNAL_SLUG_MODE = slugs is not None
    EXTERNAL_SLUGS = slugs or DEFAULT_SLUGS

    ensure_loader()
    if args.ensure_script_only:
        if not SETUP.exists():
            write_setup("")
        return

    hosts = build_hosts(args.external, args.external_service)
    write_setup(read_api_key(), hosts)
    print("Lampa preconfigured for %s" % LAN_IP)
    external = sorted(host for host in hosts if host != LAN_IP)
    if external:
        print("External addresses: %s" % ", ".join(external))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        raise
