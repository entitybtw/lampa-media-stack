#!/bin/sh
# Route only the torrent containers through a gateway (L3 kill switch).
#
# The media stack puts qBittorrent and TorrServer on a dedicated Docker
# network.  This script policy-routes that subnet through KILLSWITCH_GATEWAY
# and keeps every other container, the API and the LAN on the normal route.
# When the gateway is down the packets have nowhere to go, so torrent traffic
# fails closed instead of leaking through the home connection.
#
# It is idempotent: run it on boot, from a timer, or by hand.  ``--reset``
# recreates the rules (use it when the gateway or subnet changes), ``--off``
# removes them.
#
# Configuration (environment or an env file):
#   KILLSWITCH_GATEWAY        gateway IPv4 address (default 192.168.2.53)
#   KILLSWITCH_SUBNET         torrent Docker subnet (default 172.31.0.0/24)
#   KILLSWITCH_LAN_SUBNET     local LAN subnet (default 192.168.2.0/24)
#   KILLSWITCH_TABLE          routing table for the tunnel (default 100)
#   KILLSWITCH_BLACKHOLE_TABLE  fallback table (default 101)
#   KILLSWITCH_MARK           firewall mark for DNAT replies (default 0x1)
#   KILLSWITCH_PEER_PORT      qBittorrent peer port to block (default 6881)

set -eu

CONF="${KILLSWITCH_CONF:-}"
if [ -n "$CONF" ] && [ -r "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF"
fi

GATEWAY="${KILLSWITCH_GATEWAY:-192.168.2.53}"
SUBNET="${KILLSWITCH_SUBNET:-172.31.0.0/24}"
LAN_SUBNET="${KILLSWITCH_LAN_SUBNET:-192.168.2.0/24}"
TABLE="${KILLSWITCH_TABLE:-100}"
BLACKHOLE_TABLE="${KILLSWITCH_BLACKHOLE_TABLE:-101}"
MARK="${KILLSWITCH_MARK:-0x1}"
PEER_PORT="${KILLSWITCH_PEER_PORT:-6881}"
MODE="${1:-apply}"

CHAIN_ROUTE=MEDIA_KILLSWITCH
CHAIN_IN=MEDIA_KILLSWITCH_IN
PRIO_MARK=500
PRIO_LAN=900
PRIO_DOCKER=901
PRIO_GW=902
PRIO_ROUTE=1000
PRIO_BLACKHOLE=1100

log() {
  printf 'killswitch-route: %s\n' "$*" >&2
}

die() {
  log "$*"
  exit 1
}

valid_ipv4() {
  case "$1" in
    ''|.*|*.|*..*|*[!0-9.]*) return 1 ;;
  esac
  _old_ifs=$IFS
  IFS=.
  # shellcheck disable=SC2086
  set -- $1
  IFS=$_old_ifs
  [ "$#" -eq 4 ] || return 1
  for _octet in "$@"; do
    case "$_octet" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_octet" -le 255 ] || return 1
  done
  return 0
}

valid_cidr() {
  case "$1" in
    */*) ;;
    *) return 1 ;;
  esac
  _addr=${1%/*}
  _bits=${1#*/}
  valid_ipv4 "$_addr" || return 1
  case "$_bits" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$_bits" -ge 0 ] && [ "$_bits" -le 32 ]
}

command -v ip >/dev/null 2>&1 || die "ip command not found"
valid_ipv4 "$GATEWAY" || die "invalid gateway: $GATEWAY"
valid_cidr "$SUBNET" || die "invalid torrent subnet: $SUBNET"
valid_cidr "$LAN_SUBNET" || die "invalid LAN subnet: $LAN_SUBNET"
case "$TABLE" in ''|*[!0-9]*) die "invalid table: $TABLE" ;; esac
case "$BLACKHOLE_TABLE" in ''|*[!0-9]*) die "invalid table: $BLACKHOLE_TABLE" ;; esac

del_rule_prio() {
  while ip rule del priority "$1" 2>/dev/null; do :; done
}

remove_rules() {
  del_rule_prio "$PRIO_MARK"
  del_rule_prio "$PRIO_LAN"
  del_rule_prio "$PRIO_DOCKER"
  del_rule_prio "$PRIO_GW"
  del_rule_prio "$PRIO_ROUTE"
  del_rule_prio "$PRIO_BLACKHOLE"
  ip route flush table "$TABLE" 2>/dev/null || true
  ip route flush table "$BLACKHOLE_TABLE" 2>/dev/null || true
}

remove_iptables() {
  if command -v iptables >/dev/null 2>&1; then
    while iptables -w -D INPUT -j "$CHAIN_IN" 2>/dev/null; do :; done
    iptables -w -F "$CHAIN_IN" 2>/dev/null || true
    iptables -w -X "$CHAIN_IN" 2>/dev/null || true
    while iptables -w -t mangle -D PREROUTING -j "$CHAIN_ROUTE" 2>/dev/null; do :; done
    iptables -w -t mangle -F "$CHAIN_ROUTE" 2>/dev/null || true
    iptables -w -t mangle -X "$CHAIN_ROUTE" 2>/dev/null || true
  fi
}

add_rule() {
  _prio=$1
  shift
  if ip rule show | grep -q "^${_prio}:"; then
    return 0
  fi
  ip rule add "$@" priority "$_prio"
}

apply_routes() {
  ip route replace default via "$GATEWAY" table "$TABLE"
  ip route replace blackhole default table "$BLACKHOLE_TABLE"
}

apply_iptables() {
  if ! command -v iptables >/dev/null 2>&1; then
    log "iptables not found; DNAT replies and inbound peer ports are not protected"
    return 0
  fi

  # Replies to connections that arrived through a published port (Lampa,
  # TorrServer, qBittorrent WebUI) must leave through the normal route.
  # Mark them from conntrack and give the mark its own routing rule.
  iptables -w -t mangle -N "$CHAIN_ROUTE" 2>/dev/null || true
  iptables -w -t mangle -C "$CHAIN_ROUTE" -m conntrack --ctstate DNAT \
    -j CONNMARK --set-mark "${MARK}/${MARK}" 2>/dev/null || \
    iptables -w -t mangle -A "$CHAIN_ROUTE" -m conntrack --ctstate DNAT \
      -j CONNMARK --set-mark "${MARK}/${MARK}"
  iptables -w -t mangle -C "$CHAIN_ROUTE" -j CONNMARK --restore-mark 2>/dev/null || \
    iptables -w -t mangle -A "$CHAIN_ROUTE" -j CONNMARK --restore-mark
  iptables -w -t mangle -C PREROUTING -j "$CHAIN_ROUTE" 2>/dev/null || \
    iptables -w -t mangle -I PREROUTING 1 -j "$CHAIN_ROUTE"

  # Do not accept incoming peer connections on the home IP.  Outgoing peers
  # still connect through the gateway, but an inbound connection would show
  # the real address and bypass the tunnel.
  if [ -n "$PEER_PORT" ] && [ "$PEER_PORT" != "0" ]; then
    iptables -w -N "$CHAIN_IN" 2>/dev/null || true
    iptables -w -C "$CHAIN_IN" -p tcp --dport "$PEER_PORT" -j DROP 2>/dev/null || \
      iptables -w -A "$CHAIN_IN" -p tcp --dport "$PEER_PORT" -j DROP
    iptables -w -C "$CHAIN_IN" -p udp --dport "$PEER_PORT" -j DROP 2>/dev/null || \
      iptables -w -A "$CHAIN_IN" -p udp --dport "$PEER_PORT" -j DROP
    iptables -w -C INPUT -j "$CHAIN_IN" 2>/dev/null || \
      iptables -w -I INPUT 1 -j "$CHAIN_IN"
  fi
}

case "$MODE" in
  off|disable|remove)
    remove_iptables
    remove_rules
    log "disabled"
    exit 0
    ;;
  reset)
    remove_iptables
    remove_rules
    ;;
  apply|"")
    ;;
  *)
    die "unknown mode: $MODE (expected apply, reset or off)"
    ;;
esac

command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

apply_routes

# Replies to published-port connections go through the normal route.
add_rule "$PRIO_MARK" fwmark "$MARK" lookup main
# LAN, Docker-internal and the gateway itself stay reachable directly.
add_rule "$PRIO_LAN" from "$SUBNET" to "$LAN_SUBNET" lookup main
add_rule "$PRIO_DOCKER" from "$SUBNET" to 172.16.0.0/12 lookup main
add_rule "$PRIO_GW" from "$SUBNET" to "$GATEWAY/32" lookup main
# Torrent traffic: through the gateway, with a blackhole fallback so a
# missing tunnel route can never fall back to the direct connection.
add_rule "$PRIO_ROUTE" from "$SUBNET" lookup "$TABLE"
add_rule "$PRIO_BLACKHOLE" from "$SUBNET" lookup "$BLACKHOLE_TABLE"

apply_iptables

log "enabled: $SUBNET -> $GATEWAY (table $TABLE), LAN $LAN_SUBNET direct"
