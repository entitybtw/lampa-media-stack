#!/usr/bin/env python3
"""Route selected indexers through an upstream gateway for Jackett.

Jackett supports only one global proxy.  This small HTTP proxy sits in front of
it: Jackett sends every request here, and the proxy decides per destination
whether to use the configured upstream gateway or connect directly.

Configuration comes from the environment (see ``secrets/gateway.env``):

  GATEWAY_LISTEN   host:port to listen on (default 0.0.0.0:8123)
  GATEWAY_MODE     ``selected`` (only GATEWAY_HOSTS) or ``all``
  GATEWAY_HOSTS    comma-separated host suffixes that use the upstream
  GATEWAY_UPSTREAM proxy URL: http://, socks5://, socks5h://, socks4://,
                   socks4a://; user:password@ is supported
  GATEWAY_CONNECT_TIMEOUT  seconds (default 20)
  GATEWAY_BYPASS   comma-separated internal hosts that always go direct
  GATEWAY_KILL_SWITCH  ``1`` makes every non-bypass connection use the
                   upstream and fail closed: if the upstream is not
                   configured or cannot be reached, the connection is denied
                   instead of falling back to a direct one.  This is what
                   keeps torrent streaming/downloads from leaking the real IP
                   when the VPN/gateway goes down.

The service is dependency-free and is meant to run only on the private Docker
network, so it does not require its own authentication.
"""

import base64
import os
import select
import socket
import socketserver
import struct
import sys
import urllib.parse

LISTEN = os.environ.get("GATEWAY_LISTEN", "0.0.0.0:8123").strip()
MODE = (os.environ.get("GATEWAY_MODE") or "selected").strip().lower()
HOSTS = [
    part.strip().lower().lstrip(".")
    for part in (os.environ.get("GATEWAY_HOSTS") or "").split(",")
    if part.strip()
]
UPSTREAM_RAW = (os.environ.get("GATEWAY_UPSTREAM") or "").strip()
CONNECT_TIMEOUT = float(os.environ.get("GATEWAY_CONNECT_TIMEOUT", "20"))
# Fail closed instead of connecting directly when the upstream is missing or
# down.  Used for torrent streaming/downloads so a VPN drop cannot leak.
KILL_SWITCH = (os.environ.get("GATEWAY_KILL_SWITCH") or "").strip().lower() in (
    "1", "true", "yes", "on",
)
# Internal compose services must never be sent to an external gateway.
BYPASS = [
    part.strip().lower().lstrip(".")
    for part in (
        os.environ.get("GATEWAY_BYPASS")
        or "flaresolverr,jackett,torrserver,qbittorrent,lampa,gateway-proxy,localhost,127.0.0.1,::1"
    ).split(",")
    if part.strip()
]


def parse_upstream(value):
    if not value:
        return None
    if "://" not in value:
        value = "http://" + value
    parsed = urllib.parse.urlparse(value)
    scheme = (parsed.scheme or "http").lower()
    host = parsed.hostname
    if not host:
        return None
    if parsed.port:
        port = parsed.port
    elif scheme.startswith("socks"):
        port = 1080
    else:
        port = 8080
    return {
        "scheme": scheme,
        "host": host,
        "port": port,
        "user": urllib.parse.unquote(parsed.username) if parsed.username else "",
        "password": urllib.parse.unquote(parsed.password) if parsed.password else "",
    }


UPSTREAM = parse_upstream(UPSTREAM_RAW)


def log(message):
    print("gateway-proxy: %s" % message, flush=True)


def is_bypass(host):
    host = (host or "").lower().rstrip(".")
    for item in BYPASS:
        if host == item or host.endswith("." + item):
            return True
    return False


def uses_upstream(host):
    if is_bypass(host):
        return False
    # In kill-switch mode every external destination must go through the
    # upstream, even if it was not explicitly listed in GATEWAY_HOSTS.  This
    # covers peer/tracker addresses that TorrServer and qBittorrent resolve at
    # runtime and that the installer cannot enumerate in advance.
    if KILL_SWITCH:
        return True
    if not UPSTREAM:
        return False
    host = (host or "").lower().rstrip(".")
    if MODE == "all":
        return True
    for item in HOSTS:
        if host == item or host.endswith("." + item):
            return True
    return False


def recv_exact(sock, size):
    data = b""
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise OSError("unexpected EOF")
        data += chunk
    return data


def connect_direct(host, port):
    return socket.create_connection((host, port), timeout=CONNECT_TIMEOUT)


def connect_http(host, port):
    sock = socket.create_connection(
        (UPSTREAM["host"], UPSTREAM["port"]), timeout=CONNECT_TIMEOUT
    )
    lines = ["CONNECT %s:%d HTTP/1.1" % (host, port), "Host: %s:%d" % (host, port)]
    if UPSTREAM["user"]:
        token = base64.b64encode(
            ("%s:%s" % (UPSTREAM["user"], UPSTREAM["password"])).encode("utf-8")
        ).decode("ascii")
        lines.append("Proxy-Authorization: Basic " + token)
    sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1"))
    response = b""
    while b"\r\n\r\n" not in response:
        chunk = sock.recv(4096)
        if not chunk:
            break
        response += chunk
        if len(response) > 65536:
            break
    first = response.split(b"\r\n", 1)[0]
    if b" 200" not in first:
        sock.close()
        raise OSError("upstream HTTP proxy refused CONNECT")
    return sock


def connect_socks5(host, port):
    sock = socket.create_connection(
        (UPSTREAM["host"], UPSTREAM["port"]), timeout=CONNECT_TIMEOUT
    )
    if UPSTREAM["user"]:
        methods = b"\x00\x02"
    else:
        methods = b"\x00"
    sock.sendall(b"\x05" + bytes([len(methods)]) + methods)
    version, method = recv_exact(sock, 2)
    if version != 5:
        sock.close()
        raise OSError("bad SOCKS5 version")
    if method == 2:
        user = UPSTREAM["user"].encode("utf-8")
        password = UPSTREAM["password"].encode("utf-8")
        sock.sendall(
            b"\x01"
            + bytes([len(user)])
            + user
            + bytes([len(password)])
            + password
        )
        version, status = recv_exact(sock, 2)
        if status != 0:
            sock.close()
            raise OSError("SOCKS5 authentication failed")
    elif method != 0:
        sock.close()
        raise OSError("SOCKS5: no acceptable authentication method")

    try:
        address = socket.inet_aton(host)
        request = b"\x05\x01\x00\x01" + address
    except OSError:
        address = host.encode("idna")
        request = b"\x05\x01\x00\x03" + bytes([len(address)]) + address
    request += struct.pack(">H", port)
    sock.sendall(request)
    version, status, _, address_type = recv_exact(sock, 4)
    if status != 0:
        sock.close()
        raise OSError("SOCKS5 connect failed: %d" % status)
    if address_type == 1:
        recv_exact(sock, 4)
    elif address_type == 3:
        recv_exact(sock, recv_exact(sock, 1)[0])
    elif address_type == 4:
        recv_exact(sock, 16)
    return sock


def connect_socks4(host, port):
    sock = socket.create_connection(
        (UPSTREAM["host"], UPSTREAM["port"]), timeout=CONNECT_TIMEOUT
    )
    user = UPSTREAM["user"].encode("utf-8")
    try:
        address = socket.inet_aton(host)
        request = (
            b"\x04\x01" + struct.pack(">H", port) + address + user + b"\x00"
        )
    except OSError:
        # SOCKS4a: let the proxy resolve the hostname.
        request = (
            b"\x04\x01"
            + struct.pack(">H", port)
            + b"\x00\x00\x00\x01"
            + user
            + b"\x00"
            + host.encode("idna")
            + b"\x00"
        )
    sock.sendall(request)
    reply = recv_exact(sock, 8)
    if reply[1] != 90:
        sock.close()
        raise OSError("SOCKS4 connect failed: %d" % reply[1])
    return sock


def connect_upstream(host, port):
    scheme = UPSTREAM["scheme"]
    if scheme in ("http", "https"):
        return connect_http(host, port)
    if scheme in ("socks5", "socks5h"):
        return connect_socks5(host, port)
    if scheme in ("socks4", "socks4a"):
        return connect_socks4(host, port)
    raise OSError("unsupported upstream scheme: %s" % scheme)


def open_outbound(host, port):
    if uses_upstream(host):
        if KILL_SWITCH and not UPSTREAM:
            raise OSError(
                "kill switch: no upstream configured for %s:%s" % (host, port)
            )
        return connect_upstream(host, port)
    return connect_direct(host, port)


def relay(left, right):
    sockets = [left, right]
    try:
        while True:
            readable, _, _ = select.select(sockets, [], [], 300)
            if not readable:
                return
            for source in readable:
                data = source.recv(65536)
                if not data:
                    return
                target = right if source is left else left
                target.sendall(data)
    except OSError:
        pass


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            self._handle()
        except Exception as exc:
            log("request failed: %s" % exc)

    def _handle(self):
        line = self.rfile.readline(65536).decode("latin-1").strip()
        if not line:
            return
        parts = line.split()
        if len(parts) < 2:
            return
        method = parts[0].upper()
        target = parts[1]
        headers = []
        header_map = {}
        while True:
            raw = self.rfile.readline(65536)
            if raw in (b"\r\n", b"\n", b""):
                break
            text = raw.decode("latin-1").rstrip("\r\n")
            name, _, value = text.partition(":")
            header_map[name.strip().lower()] = value.strip()
            headers.append((name, value.strip()))

        if method == "CONNECT":
            host, _, port_text = target.rpartition(":")
            port = int(port_text or "443")
            self._tunnel(host.strip("[]"), port)
            return

        # A plain HTTP proxy request carries an absolute URI.  Rewrite it to
        # origin form and send it over the chosen outbound socket.
        parsed = urllib.parse.urlsplit(target)
        if not parsed.hostname:
            host_header = header_map.get("host", "")
            host, _, port_text = host_header.rpartition(":")
            if not host:
                host, port_text = host_header, ""
            port = int(port_text or "80")
            path = target
        else:
            host = parsed.hostname
            port = parsed.port or (443 if parsed.scheme == "https" else 80)
            path = parsed.path or "/"
            if parsed.query:
                path += "?" + parsed.query

        outbound = None
        try:
            outbound = open_outbound(host, port)
        except OSError as exc:
            log("denied %s %s:%d (%s)" % (method, host, port, exc))
            body = b"gateway denied the connection\n"
            try:
                self.connection.sendall(
                    b"HTTP/1.1 403 Forbidden\r\n"
                    b"Content-Type: text/plain\r\n"
                    b"Connection: close\r\n"
                    b"Content-Length: " + str(len(body)).encode("ascii") +
                    b"\r\n\r\n" + body
                )
            except OSError:
                pass
            return
        try:
            filtered = [
                (name, value)
                for name, value in headers
                if name.lower() not in ("proxy-authorization", "proxy-connection")
            ]
            head = ["%s %s HTTP/1.1" % (method, path)]
            head.extend("%s: %s" % (name, value) for name, value in filtered)
            outbound.sendall(("\r\n".join(head) + "\r\n\r\n").encode("latin-1"))
            relay(self.connection, outbound)
        finally:
            try:
                outbound.close()
            except OSError:
                pass

    def _tunnel(self, host, port):
        try:
            outbound = open_outbound(host, port)
        except OSError as exc:
            log("denied CONNECT %s:%d (%s)" % (host, port, exc))
            body = b"gateway denied connection"
            try:
                self.connection.sendall(
                    b"HTTP/1.1 403 Forbidden\r\n"
                    b"Content-Type: text/plain\r\n"
                    b"Connection: close\r\n"
                    b"Content-Length: " + str(len(body)).encode("ascii") +
                    b"\r\n\r\n" + body
                )
            except OSError:
                pass
            return
        try:
            self.connection.sendall(
                b"HTTP/1.1 200 Connection established\r\n\r\n"
            )
            relay(self.connection, outbound)
        finally:
            try:
                outbound.close()
            except OSError:
                pass


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main():
    host, _, port_text = LISTEN.rpartition(":")
    if not host:
        host, port_text = "0.0.0.0", LISTEN
    port = int(port_text)
    if UPSTREAM:
        log(
            "listening on %s:%d mode=%s upstream=%s://%s:%d hosts=%d kill_switch=%s"
            % (
                host,
                port,
                MODE,
                UPSTREAM["scheme"],
                UPSTREAM["host"],
                UPSTREAM["port"],
                len(HOSTS),
                "on" if KILL_SWITCH else "off",
            )
        )
    else:
        log(
            "listening on %s:%d without an upstream (direct only, kill_switch=%s)"
            % (host, port, "on" if KILL_SWITCH else "off")
        )
    server = Server((host, port), Handler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    sys.exit(main())
