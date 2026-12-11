#!/usr/bin/env sh
# Lampa media stack installer.
#
#   curl -fsSL https://git.entitybtw.ru/entitybtw/lampa-media-stack/raw/main/install.sh | sudo sh
#   sudo sh install.sh
#
# The script contains no indexer names or tracker domains.  It discovers the
# indexers that are already configured in Jackett and lets the user choose
# them, or adds one by name through Jackett's live catalogue.  Optionally the
# operator can supply their own list through LAMPA_INDEXERS,
# LAMPA_INDEXERS_FILE or LAMPA_INDEXERS_URL; that list stays outside this
# repository.  Secrets are written only to the install root and
# /etc/default/media-api, never into this repository.

set -eu

REPO_URL="${REPO_URL:-https://git.entitybtw.ru/entitybtw/lampa-media-stack.git}"
# Leave empty to derive archive URLs from REPO_URL.  Some Gitea instances
# return 404 on the web /archive path and only serve the API endpoint.
REPO_ARCHIVE="${REPO_ARCHIVE:-}"
REPO_ARCHIVE_SHA256="${REPO_ARCHIVE_SHA256:-}"
LAMPA_URL="${LAMPA_URL:-https://github.com/yumata/lampa/archive/refs/heads/main.tar.gz}"
LAMPA_SHA256="${LAMPA_SHA256:-}"
TORRSERVER_VERSION="${TORRSERVER_VERSION:-latest}"
if [ "$TORRSERVER_VERSION" = "latest" ]; then
  TORRSERVER_RELEASE="${TORRSERVER_RELEASE:-https://github.com/YouROK/TorrServer/releases/latest/download}"
else
  TORRSERVER_RELEASE="${TORRSERVER_RELEASE:-https://github.com/YouROK/TorrServer/releases/download/$TORRSERVER_VERSION}"
fi
TORRSERVER_SHA256="${TORRSERVER_SHA256:-}"
DEFAULT_ROOT="/opt/media"
DEFAULT_PIN="1234"
TZ_DEFAULT="${TZ:-Europe/Moscow}"

MODE=""
ROOT="$DEFAULT_ROOT"
LAN_IP=""
LAMPA_PORT="80"
MEDIA_API_PORT="8099"
TORRSERVER_PORT="8090"
JACKETT_PORT="9117"
QBITTORRENT_PORT="8080"
FLARESOLVERR_PORT="8191"
JELLYFIN_PORT="8096"
# External Lampa addresses: one "host|web_port|forwarded|enabled" record per
# line.  Persisted under <root>/secrets/external-addresses.conf.
EXTERNAL_RECORDS=""
EXTERNAL_FIREWALL="0"
EXTERNAL_ADDRESSES_INPUT="${LAMPA_EXTERNAL_ADDRESSES:-}"
# When every external service is published through the Lampa port (nginx
# proxies /api, /torr and /jackett), the installer only needs one forwarded
# port.  Persisted under <root>/secrets/external-slugs.conf.
EXTERNAL_SLUG_MODE="0"
EXTERNAL_SLUG_API="/api"
EXTERNAL_SLUG_TORRSERVER="/torr"
EXTERNAL_SLUG_JACKETT="/jackett"
EXTERNAL_SLUGS_INPUT="${LAMPA_EXTERNAL_SLUGS:-}"
INSTALL_JELLYFIN="0"
MOVIES_DIR=""
SERIES_DIR=""
MUSIC_DIR=""
INCOMING_DIR=""
QBT_USER="admin"
QBT_PASS=""
QBT_USER_OLD=""
QBT_PASS_OLD=""
JACKETT_ADMIN_PASS=""
JACKETT_ADMIN_PASS_OLD=""
JACKETT_ADMIN_MODE=""
QBT_CSRF="${QBT_CSRF:-1}"
QBT_HOST_HEADER_VALIDATION="${QBT_HOST_HEADER_VALIDATION:-0}"
QBT_SERVER_DOMAINS="${QBT_SERVER_DOMAINS:-}"
DOWNLOAD_PIN=""
PIN_MAX_ATTEMPTS="3"
PIN_LOCKOUT_SECONDS="18000"
PIN_SESSION_SECONDS="43200"
GATEWAY_ENABLED="0"
GATEWAY_MODE="selected"
GATEWAY_INDEXERS=""
GATEWAY_HOSTS=""
GATEWAY_UPSTREAM=""
GATEWAY_TYPE="http"
GATEWAY_HOST=""
GATEWAY_PORT=""
GATEWAY_USER=""
GATEWAY_PASS=""
GATEWAY_TORRSERVER="0"
GATEWAY_MEDIA_API="0"
GATEWAY_TIMEOUT="${GATEWAY_TIMEOUT:-20}"
GATEWAY_BYPASS="${GATEWAY_BYPASS:-}"
# L3 kill switch: only the torrent containers are policy-routed through a
# gateway.  It does not need a proxy and works with a VPN router.
KILLSWITCH_ROUTE="${KILLSWITCH_ROUTE:-0}"
KILLSWITCH_GATEWAY="${KILLSWITCH_GATEWAY:-192.168.2.53}"
TORRENT_SUBNET="${TORRENT_SUBNET:-172.31.0.0/24}"
KILLSWITCH_LAN_SUBNET="${KILLSWITCH_LAN_SUBNET:-}"
KILLSWITCH_PEER_PORT="${KILLSWITCH_PEER_PORT:-6881}"
META_SEARCH_BASE=""
META_SEARCH_NAME="Meta"
INDEXER_ALLOWLIST=""
INDEXER_PRIORITY=""
# Optional operator-supplied indexer list.  The repository itself never stores
# indexer names or domains; these variables only point at a list the operator
# controls (environment, local file or URL).
INDEXERS_INLINE="${LAMPA_INDEXERS:-}"
INDEXERS_FILE="${LAMPA_INDEXERS_FILE:-}"
INDEXERS_URL="${LAMPA_INDEXERS_URL:-}"
TS_ARCH=""
TORRSERVER_BINARY=""
WORKDIR=""
SRC=""
COMPOSE=""

# Unattended mode.  NONINTERACTIVE uses the default answer for every prompt;
# ASSUME_YES additionally approves installing missing packages and Docker.
NONINTERACTIVE="${LAMPA_NONINTERACTIVE:-0}"
ASSUME_YES="${LAMPA_YES:-0}"
case "$ASSUME_YES" in
  1|y|Y|yes|YES|true|TRUE) ASSUME_YES=1; NONINTERACTIVE=1 ;;
  *) ASSUME_YES=0 ;;
esac
case "$NONINTERACTIVE" in
  1|y|Y|yes|YES|true|TRUE) NONINTERACTIVE=1 ;;
  *) NONINTERACTIVE=0 ;;
esac
LAMPA_MODE="${LAMPA_MODE:-}"
LAMPA_LANG="${LAMPA_LANG:-}"

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------

TTY=""
if ( : </dev/tty ) 2>/dev/null; then
  TTY="/dev/tty"
fi

UI_LANG="ru"
case "$LAMPA_LANG" in
  en|EN|English|english) UI_LANG="en" ;;
  ru|RU|Russian|russian) UI_LANG="ru" ;;
esac

# --------------------------------------------------------------------------
# Colours and little UI helpers
# --------------------------------------------------------------------------

if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ] && [ -z "${NO_COLOR:-}" ]; then
  USE_COLOR=1
else
  USE_COLOR=0
fi

if [ "$USE_COLOR" = "1" ]; then
  C_RESET=$(printf '\033[0m')
  C_BOLD=$(printf '\033[1m')
  C_DIM=$(printf '\033[2m')
  C_RED=$(printf '\033[31m')
  C_GREEN=$(printf '\033[32m')
  C_YELLOW=$(printf '\033[33m')
  C_BLUE=$(printf '\033[34m')
  C_MAGENTA=$(printf '\033[35m')
  C_CYAN=$(printf '\033[36m')
  C_WHITE=$(printf '\033[37m')
  C_BRED=$(printf '\033[91m')
  C_BGREEN=$(printf '\033[92m')
  C_BCYAN=$(printf '\033[96m')
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""
  C_YELLOW=""; C_BLUE=""; C_MAGENTA=""; C_CYAN=""; C_WHITE=""
  C_BRED=""; C_BGREEN=""; C_BCYAN=""
fi

# Pick the Russian or English string without printing a newline.
pick() {
  if [ "$UI_LANG" = "en" ]; then
    printf '%s' "$2"
  else
    printf '%s' "$1"
  fi
}

hr() {
  printf '  %s%s%s\n' "$C_DIM" "────────────────────────────────────────────────────────" "$C_RESET"
}

# Clear the terminal before a new screen so the logo and menus do not pile up
# in the scrollback.  Only when the installer is actually drawing to a
# terminal: piped output and unattended runs keep their plain log.
clear_screen() {
  [ "${LAMPA_NO_CLEAR:-0}" = "1" ] && return 0
  [ "${NONINTERACTIVE:-0}" = "1" ] && return 0
  [ -t 1 ] || return 0
  [ -n "${TTY:-}" ] || return 0
  printf '\033[H\033[2J\033[3J' >"$TTY" 2>/dev/null || true
}

section() {
  printf '\n  %s%s%s\n' "$C_BOLD$C_CYAN" "$(pick "$1" "$2")" "$C_RESET"
  hr
}

ok_line() {
  printf '  %s✔%s %s\n' "$C_GREEN" "$C_RESET" "$(pick "$1" "$2")"
}

kv2() {
  if [ "$UI_LANG" = "en" ]; then
    printf '  %s%-19s%s %s\n' "$C_DIM" "$2" "$C_RESET" "$3"
  else
    printf '  %s%-19s%s %s\n' "$C_DIM" "$1" "$C_RESET" "$3"
  fi
}

# Run a long command with a small spinner.  Output is captured and shown only
# when the command fails, so the installer stays quiet and smooth.
spin() {
  _spin_msg=$1
  shift
  if [ "$USE_COLOR" != "1" ] || [ -z "$TTY" ]; then
    printf '  %s…%s %s\n' "$C_DIM" "$C_RESET" "$_spin_msg"
    if "$@"; then return 0; else return $?; fi
  fi
  _spin_log=$(mktemp "${TMPDIR:-/tmp}/lampa-spin.XXXXXX" 2>/dev/null || printf '%s' "/tmp/lampa-spin.$$")
  _spin_rcfile="${_spin_log}.rc"
  ( if "$@" >"$_spin_log" 2>&1; then _rc=0; else _rc=$?; fi; printf '%s' "$_rc" >"$_spin_rcfile" ) &
  _spin_pid=$!
  _spin_i=0
  while [ ! -f "$_spin_rcfile" ]; do
    case $((_spin_i % 4)) in
      0) _spin_sym='|' ;;
      1) _spin_sym='/' ;;
      2) _spin_sym='-' ;;
      *) _spin_sym='\' ;;
    esac
    printf '\r  %s%s%s %s%s%s' "$C_BCYAN" "$_spin_sym" "$C_RESET" "$C_DIM" "$_spin_msg" "$C_RESET"
    _spin_i=$((_spin_i + 1))
    sleep 0.12 2>/dev/null || sleep 1
  done
  wait "$_spin_pid" 2>/dev/null || true
  _spin_rc=$(cat "$_spin_rcfile" 2>/dev/null || true)
  [ -n "$_spin_rc" ] || _spin_rc=1
  printf '\r\033[K'
  if [ "$_spin_rc" -eq 0 ]; then
    printf '  %s✔%s %s\n' "$C_GREEN" "$C_RESET" "$_spin_msg"
  else
    printf '  %s✖%s %s\n' "$C_RED" "$C_RESET" "$_spin_msg"
    tail -n 40 "$_spin_log" 2>/dev/null | sed 's/^/    /'
  fi
  rm -f "$_spin_log" "$_spin_rcfile" 2>/dev/null || true
  return "$_spin_rc"
}

banner() {
  clear_screen
  _cols=$(tput cols 2>/dev/null || printf '80')
  case "$_cols" in ''|*[!0-9]*) _cols=80 ;; esac
  printf '\n'
  if [ "$_cols" -ge 66 ]; then
    printf '  %s██╗      █████╗ ███╗   ███╗██████╗  █████╗   ███╗   ███╗███████╗%s\n' "$C_MAGENTA" "$C_RESET"
    printf '  %s██║     ██╔══██╗████╗ ████║██╔══██╗██╔══██╗  ████╗ ████║██╔════╝%s\n' "$C_BLUE" "$C_RESET"
    printf '  %s██║     ███████║██╔████╔██║██████╔╝███████║  ██╔████╔██║███████╗%s\n' "$C_CYAN" "$C_RESET"
    printf '  %s██║     ██╔══██║██║╚██╔╝██║██╔═══╝ ██╔══██║  ██║╚██╔╝██║╚════██║%s\n' "$C_BGREEN" "$C_RESET"
    printf '  %s███████╗██║  ██║██║ ╚═╝ ██║██║     ██║  ██║  ██║ ╚═╝ ██║███████║%s\n' "$C_YELLOW" "$C_RESET"
    printf '  %s╚══════╝╚═╝  ╚═╝╚═╝     ╚═╝╚═╝     ╚═╝  ╚═╝  ╚═╝     ╚═╝╚══════╝%s\n' "$C_MAGENTA" "$C_RESET"
  elif [ "$_cols" -ge 48 ]; then
    printf '  %s██╗      █████╗ ███╗   ███╗██████╗  █████╗%s\n' "$C_MAGENTA" "$C_RESET"
    printf '  %s██║     ██╔══██╗████╗ ████║██╔══██╗██╔══██╗%s\n' "$C_BLUE" "$C_RESET"
    printf '  %s███████╗██║  ██║██║ ╚═╝ ██║██████╔╝███████║%s\n' "$C_CYAN" "$C_RESET"
    printf '  %s╚══════╝╚═╝  ╚═╝╚═╝     ╚═╝╚═════╝ ╚═╝  ╚═╝%s  %sMS%s\n' "$C_BGREEN" "$C_RESET" "$C_BOLD$C_YELLOW" "$C_RESET"
  else
    printf '  %s%sLAMPA MS%s\n' "$C_BOLD" "$C_MAGENTA" "$C_RESET"
  fi
  if [ "${1:-}" = "prelang" ]; then
    _banner_tag='media stack · выберите язык / choose language'
  else
    _banner_tag=$(pick 'media stack · установка и настройка' 'media stack · installation and configuration')
  fi
  printf '  %s%s%s\n' "$C_DIM" "$_banner_tag" "$C_RESET"
  hr
}

log() {
  printf '  %s›%s %s\n' "$C_CYAN" "$C_RESET" "$*"
}

warn() {
  printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

die() {
  if [ "$UI_LANG" = "en" ]; then
    printf '\n  %s✖ Error:%s %s\n' "$C_BRED" "$C_RESET" "$*" >&2
  else
    printf '\n  %s✖ Ошибка:%s %s\n' "$C_BRED" "$C_RESET" "$*" >&2
  fi
  exit 1
}

ask() {
  _prompt=$1
  _default=${2-}
  if [ "$NONINTERACTIVE" = "1" ]; then
    ANSWER="$_default"
    return 0
  fi
  if [ -n "$TTY" ]; then
    printf '%s%s%s' "$C_CYAN" "$_prompt" "$C_RESET" >"$TTY"
    IFS= read -r ANSWER <"$TTY" || ANSWER=""
  else
    printf '%s%s%s' "$C_CYAN" "$_prompt" "$C_RESET"
    IFS= read -r ANSWER || ANSWER=""
  fi
  if [ -z "$ANSWER" ]; then
    ANSWER="$_default"
  fi
  return 0
}

ask_secret() {
  _prompt=$1
  _default=${2-}
  if [ "$NONINTERACTIVE" = "1" ]; then
    ANSWER="$_default"
    return 0
  fi
  if [ -n "$TTY" ]; then
    printf '%s%s%s' "$C_CYAN" "$_prompt" "$C_RESET" >"$TTY"
    if command -v stty >/dev/null 2>&1; then
      stty -echo <"$TTY" 2>/dev/null || true
      IFS= read -r ANSWER <"$TTY" || ANSWER=""
      stty echo <"$TTY" 2>/dev/null || true
      printf '\n' >"$TTY"
    else
      IFS= read -r ANSWER <"$TTY" || ANSWER=""
    fi
  else
    printf '%s%s%s' "$C_CYAN" "$_prompt" "$C_RESET"
    IFS= read -r ANSWER || ANSWER=""
  fi
  if [ -z "$ANSWER" ]; then
    ANSWER="$_default"
  fi
  return 0
}

confirm() {
  _prompt=$1
  _default=${2:-n}
  if [ "$NONINTERACTIVE" = "1" ]; then
    case "$_default" in
      y|Y|yes|YES|Yes|да|Да|д|Д) return 0 ;;
      *) return 1 ;;
    esac
  fi
  if [ "$_default" = "y" ]; then
    ask "$_prompt [Y/n]: " "y"
    case "$ANSWER" in
      n|N|no|NO|No|нет|Нет|н|Н) return 1 ;;
      *) return 0 ;;
    esac
  fi
  ask "$_prompt [y/N]: " "n"
  case "$ANSWER" in
    y|Y|yes|YES|Yes|да|Да|д|Д) return 0 ;;
    *) return 1 ;;
  esac
}

say() {
  if [ "$UI_LANG" = "en" ]; then
    printf '%s\n' "$2"
  else
    printf '%s\n' "$1"
  fi
}

say2() {
  say "$@"
}

# Print a bilingual printf format: lprintf "<ru format>" "<en format>" [args...]
lprintf() {
  _ru=$1
  _en=$2
  shift 2
  if [ "$UI_LANG" = "en" ]; then
    printf "$_en" "$@"
  else
    printf "$_ru" "$@"
  fi
}

log2() {
  if [ "$UI_LANG" = "en" ]; then
    log "$2"
  else
    log "$1"
  fi
}

warn2() {
  if [ "$UI_LANG" = "en" ]; then
    warn "$2"
  else
    warn "$1"
  fi
}

die2() {
  if [ "$UI_LANG" = "en" ]; then
    die "$2"
  else
    die "$1"
  fi
}

ask2() {
  if [ "$UI_LANG" = "en" ]; then
    ask "$2" "$3"
  else
    ask "$1" "$3"
  fi
}

ask_secret2() {
  if [ "$UI_LANG" = "en" ]; then
    ask_secret "$2" "$3"
  else
    ask_secret "$1" "$3"
  fi
}

confirm2() {
  if [ "$NONINTERACTIVE" = "1" ]; then
    case "${3:-n}" in
      y|Y|yes|YES|Yes|да|Да|д|Д) return 0 ;;
      *) return 1 ;;
    esac
  fi
  if ensure_tui; then
    if tui_confirm "$1" "$2" "${3:-n}"; then
      return 0
    fi
    return 1
  fi
  if [ "$UI_LANG" = "en" ]; then
    confirm "$2" "${3:-n}"
  else
    confirm "$1" "${3:-n}"
  fi
}

# --------------------------------------------------------------------------
# Interactive picker (arrow keys, checkboxes, search)
# --------------------------------------------------------------------------
# The Python source is embedded so the first menu works even when the
# installer itself was piped from curl and the project archive has not been
# downloaded yet.  It is written to the work directory on first use.  If
# Python or a real terminal is unavailable, tui_pick falls back to a plain
# numbered prompt so unattended and minimal systems keep working.
TUI_FILE=""
TUI_READY=0
TUI_RESULT=""

ensure_tui() {
  [ "$TUI_READY" = "1" ] && [ -f "$TUI_FILE" ] && return 0
  [ "${LAMPA_NO_TUI:-0}" = "1" ] && return 1
  command -v python3 >/dev/null 2>&1 || return 1
  [ -n "$TTY" ] || return 1
  case "${TERM:-dumb}" in
    dumb|"") return 1 ;;
  esac
  _et_dir=${WORKDIR:-${TMPDIR:-/tmp}}
  [ -d "$_et_dir" ] || _et_dir=${TMPDIR:-/tmp}
  TUI_FILE="$_et_dir/lampa-tui.py"
  cat >"$TUI_FILE" <<'LAMPA_TUI_EOF'
#!/usr/bin/env python3
"""Interactive arrow-key picker used by the Lampa installer.

Items are read from stdin, one per line:

    key|label|description|checked

``checked`` is ``1`` or ``0``.  The menu is drawn on /dev/tty (so it also
works when the installer itself comes from ``curl | sh``) and the chosen
keys are printed to stdout:

* ``select``  - one key
* ``multi``   - comma-separated keys

Exit codes: 0 ok, 130 cancelled, 2 no usable terminal (the shell falls back
to a plain numbered prompt).

Only the Python standard library is used.  This file is also embedded in
install.sh, because the first menu is shown before the project archive is
downloaded; keep both copies in sync.
"""

import argparse
import os
import select
import shutil
import sys
import termios
import tty
import unicodedata

ESC = "\x1b"
CSI = ESC + "["
RESET = CSI + "0m"
BOLD = CSI + "1m"
DIM = CSI + "2m"
REVERSE = CSI + "7m"
CYAN = CSI + "36m"
YELLOW = CSI + "33m"

FOOTERS = {
    "select": {
        "ru": "↑/↓ — выбор · Enter — подтвердить · / — поиск · q — отмена",
        "en": "↑/↓ move · Enter select · / search · q cancel",
    },
    "multi": {
        "ru": "↑/↓ — выбор · Пробел — отметить · Enter — готово · a — все · n — снять · / — поиск · q — отмена",
        "en": "↑/↓ move · Space toggle · Enter confirm · a all · n none · / search · q cancel",
    },
}

SEARCH_FOOTERS = {
    "ru": "Введите текст · Enter — применить · Esc — очистить · ←/→ — курсор",
    "en": "Type to filter · Enter apply · Esc clear · ←/→ move",
}

HINTS = {
    "ru": "Пробел отмечает пункт, Enter сохраняет выбор.",
    "en": "Space toggles an item, Enter saves the selection.",
}


def _width(text):
    width = 0
    for char in text:
        if unicodedata.combining(char):
            continue
        width += 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
    return width


def _fit(text, width):
    if width <= 0:
        return ""
    if _width(text) <= width:
        return text
    out = []
    used = 0
    for char in text:
        char_width = 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
        if used + char_width > width - 1:
            break
        out.append(char)
        used += char_width
    return "".join(out) + "…"


def _pad(text, width):
    return text + " " * max(0, width - _width(text))


def _read_items():
    items = []
    for raw in sys.stdin:
        line = raw.rstrip("\n")
        if not line:
            continue
        parts = line.split("|", 3)
        key = parts[0]
        label = parts[1] if len(parts) > 1 else key
        description = parts[2] if len(parts) > 2 else ""
        checked = len(parts) > 3 and parts[3].strip() == "1"
        items.append({
            "key": key,
            "label": label,
            "description": description,
            "checked": checked,
        })
    return items


def _matches(item, query):
    if not query:
        return True
    haystack = " ".join(
        (item["key"], item["label"], item["description"])
    ).lower()
    return all(part in haystack for part in query.lower().split())


def _read_char(fd, first):
    """Read one complete UTF-8 character (Cyrillic is two bytes)."""
    if not first:
        return ""
    lead = first[0]
    if lead < 0x80:
        need = 0
    elif lead >> 5 == 0b110:
        need = 1
    elif lead >> 4 == 0b1110:
        need = 2
    elif lead >> 3 == 0b11110:
        need = 3
    else:
        return ""
    data = first
    for _ in range(need):
        ready, _, _ = select.select([fd], [], [], 0.05)
        if not ready:
            return ""
        data += os.read(fd, 1)
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return ""


def _read_key(fd):
    data = os.read(fd, 1)
    if not data:
        return "eof"
    if data == b"\x03":
        return "cancel"
    if data in (b"\r", b"\n"):
        return "enter"
    if data in (b"\x7f", b"\x08"):
        return "backspace"
    if data == b"\t":
        return "down"
    if data == b"\x1b":
        ready, _, _ = select.select([fd], [], [], 0.035)
        if not ready:
            return "cancel"
        second = os.read(fd, 1)
        if second not in (b"[", b"O"):
            return "cancel"
        sequence = b""
        while True:
            ready, _, _ = select.select([fd], [], [], 0.035)
            if not ready:
                break
            char = os.read(fd, 1)
            sequence += char
            if char.isalpha() or char in (b"~",):
                break
        code = sequence.decode("ascii", "ignore")
        return {
            "A": "up", "B": "down", "C": "right", "D": "left",
            "H": "home", "F": "end",
            "1~": "home", "7~": "home", "4~": "end", "8~": "end",
            "5~": "pageup", "6~": "pagedown",
        }.get(code, "none")
    try:
        char = _read_char(fd, data)
    except OSError:
        return "none"
    return char or "none"


class Screen:
    def __init__(self, stream):
        self.stream = stream
        self.lines = 0

    def draw(self, lines):
        if self.lines:
            self.stream.write(CSI + "%dA" % self.lines)
        for line in lines:
            self.stream.write("\r" + CSI + "K" + line + "\n")
        if len(lines) < self.lines:
            for _ in range(self.lines - len(lines)):
                self.stream.write("\r" + CSI + "K\n")
            self.stream.write(CSI + "%dA" % (self.lines - len(lines)))
        self.lines = len(lines)
        self.stream.flush()

    def clear(self):
        if self.lines:
            self.stream.write(CSI + "%dA" % self.lines)
            for _ in range(self.lines):
                self.stream.write("\r" + CSI + "K\n")
            self.stream.write(CSI + "%dA" % self.lines)
            self.lines = 0
            self.stream.flush()


def _render(args, items, cursor, top, query, searching, cursor_pos, width):
    term = shutil.get_terminal_size((80, 24))
    height = max(8, term.lines)
    search_line = bool(query or searching)
    body_rows = max(3, height - (6 if search_line else 5))
    view = [item for item in items if _matches(item, query)]
    rows = min(body_rows, max(1, len(view)))
    if view:
        cursor = min(cursor, len(view) - 1)
        if cursor < top:
            top = cursor
        if cursor >= top + rows:
            top = cursor - rows + 1
        top = max(0, min(top, max(0, len(view) - rows)))
    else:
        cursor = 0
        top = 0

    lines = []
    status = "%d/%d" % (cursor + 1, len(view)) if view else "0/0"
    title = args.title or ""
    if args.mode == "multi":
        selected = sum(1 for item in view if item["checked"])
        status += " · " + ("выбрано %d" % selected if args.lang == "ru"
                            else "%d selected" % selected)
    lines.append("  " + BOLD + CYAN + _fit(title, max(1, width - 4)) + RESET
                 + "  " + DIM + status + RESET)
    hint = args.hint
    if hint:
        lines.append("  " + DIM + _fit(hint, width - 2) + RESET)
    else:
        lines.append("")

    if search_line:
        visible_query = query
        visible_cursor = cursor_pos
        limit = max(4, width - 6)
        if _width(visible_query) > limit:
            visible_query = visible_query[-limit:]
            visible_cursor = max(0, cursor_pos - (len(query) - len(visible_query)))
        if searching:
            before = visible_query[:visible_cursor]
            at = visible_query[visible_cursor:visible_cursor + 1] or " "
            after = visible_query[visible_cursor + 1:] if visible_cursor < len(visible_query) else ""
            shown = before + REVERSE + at + RESET + after
            lines.append("  " + CYAN + "/ " + RESET + shown)
        else:
            lines.append("  " + DIM + "/ " + visible_query + RESET)

    if not view:
        lines.append("  " + YELLOW + ("ничего не найдено" if args.lang == "ru"
                                       else "nothing found") + RESET)
    else:
        for offset in range(rows):
            index = top + offset
            if index >= len(view):
                lines.append("")
                continue
            item = view[index]
            marker = "[x] " if item["checked"] else "[ ] "
            if args.mode == "select":
                marker = ""
            text = "  " + marker + item["label"]
            if item["description"]:
                text += "  " + item["description"]
            text = _fit(text, width - 1)
            if index == cursor:
                text = REVERSE + _pad(text, width - 1) + RESET
            lines.append(text)

    can_search = args.search or len(items) > 12
    footer = SEARCH_FOOTERS[args.lang] if searching else FOOTERS[args.mode][args.lang]
    if not can_search and not searching:
        footer = footer.replace(" · / — поиск", "").replace(" · / search", "")
    lines.append("  " + DIM + _fit(footer, width - 2) + RESET)
    return lines, view, cursor, top


def _read_line(prompt):
    try:
        with open("/dev/tty", "r", encoding="utf-8", errors="replace") as tty_in:
            print(prompt, end="", file=sys.stderr, flush=True)
            return tty_in.readline().strip()
    except OSError:
        try:
            return input(prompt).strip()
        except (EOFError, OSError):
            return ""


def _fallback(args, items):
    """Plain numbered prompt for terminals without arrow-key support."""
    if not items:
        return 130
    checked = {item["key"] for item in items if item["checked"]}
    default = [key for key in args.default.split(",") if key]
    if default:
        checked = set(default)
    print("", file=sys.stderr)
    for index, item in enumerate(items, 1):
        mark = "[x]" if item["key"] in checked else "[ ]"
        line = "  %2d) %s %s" % (index, mark, item["label"])
        if item["description"]:
            line += "  " + item["description"]
        print(line, file=sys.stderr)
    if args.mode == "select":
        prompt = "  Номер [1]: " if args.lang == "ru" else "  Number [1]: "
    else:
        prompt = ("  Номера через запятую (Enter — оставить): " if args.lang == "ru"
                  else "  Numbers separated by commas (Enter to keep): ")
    answer = _read_line(prompt)
    if answer.lower() in ("q", "quit", "exit", "отмена"):
        return 130
    if not answer:
        if args.mode == "select":
            chosen = [default[0] if default else items[0]["key"]]
        else:
            chosen = [item["key"] for item in items if item["key"] in checked]
    else:
        chosen = []
        for part in answer.replace(",", " ").split():
            if part.isdigit():
                number = int(part)
                if 1 <= number <= len(items):
                    chosen.append(items[number - 1]["key"])
            else:
                for item in items:
                    if item["key"] == part:
                        chosen.append(item["key"])
                        break
    if args.mode == "select":
        if not chosen:
            chosen = [items[0]["key"]]
        print(chosen[0])
    else:
        print(",".join(chosen))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--mode", choices=("select", "multi"), default="select")
    parser.add_argument("--title", default="")
    parser.add_argument("--hint", default="")
    parser.add_argument("--default", default="")
    parser.add_argument("--lang", choices=("ru", "en"), default="ru")
    parser.add_argument("--min", type=int, default=0)
    parser.add_argument("--max", type=int, default=0)
    parser.add_argument("--search", action="store_true")
    parser.add_argument("--no-cancel", action="store_true")
    parser.add_argument("--fallback", action="store_true")
    args = parser.parse_args(argv)

    items = _read_items()
    if not items:
        return 2

    default_keys = [key for key in args.default.split(",") if key]
    if default_keys:
        for item in items:
            item["checked"] = item["key"] in default_keys

    if args.fallback:
        return _fallback(args, items)

    try:
        tty_fd = os.open("/dev/tty", os.O_RDWR)
    except OSError:
        return 2
    try:
        tty_out = os.fdopen(os.dup(tty_fd), "w", encoding="utf-8", errors="replace")
    except OSError:
        os.close(tty_fd)
        return 2

    term = shutil.get_terminal_size((80, 24))
    width = max(24, term.columns)
    screen = Screen(tty_out)
    old_settings = None

    def restore():
        if old_settings is not None:
            try:
                termios.tcsetattr(tty_fd, termios.TCSADRAIN, old_settings)
            except OSError:
                pass
        try:
            tty_out.write(CSI + "?25h")
            tty_out.flush()
        except OSError:
            pass

    try:
        try:
            old_settings = termios.tcgetattr(tty_fd)
            tty.setraw(tty_fd)
        except (OSError, termios.error):
            return 2
        tty_out.write(CSI + "?25l")
        tty_out.flush()

        cursor = 0
        if args.mode == "select" and default_keys:
            for index, item in enumerate(items):
                if item["key"] == default_keys[0]:
                    cursor = index
                    break
        top = 0
        query = ""
        cursor_pos = 0
        searching = False
        output = None
        while True:
            term = shutil.get_terminal_size((80, 24))
            width = max(24, term.columns)
            lines, view, cursor, top = _render(
                args, items, cursor, top, query, searching, cursor_pos, width
            )
            screen.draw(lines)
            key = _read_key(tty_fd)

            if key in ("cancel", "eof"):
                if searching:
                    searching = False
                    query = ""
                    cursor_pos = 0
                    cursor = 0
                    continue
                if args.no_cancel:
                    continue
                screen.clear()
                return 130
            if searching:
                if key == "enter":
                    searching = False
                    cursor = 0
                    top = 0
                    continue
                if key == "backspace":
                    if cursor_pos > 0:
                        query = query[:cursor_pos - 1] + query[cursor_pos:]
                        cursor_pos -= 1
                    cursor = 0
                    top = 0
                    continue
                if key == "left":
                    cursor_pos = max(0, cursor_pos - 1)
                    continue
                if key == "right":
                    cursor_pos = min(len(query), cursor_pos + 1)
                    continue
                if key == "home":
                    cursor_pos = 0
                    continue
                if key == "end":
                    cursor_pos = len(query)
                    continue
                if key in ("up", "down"):
                    # Let the list scroll while the search box stays open.
                    if view:
                        if key == "up":
                            cursor = max(0, cursor - 1)
                        else:
                            cursor = min(len(view) - 1, cursor + 1)
                    continue
                if len(key) == 1 and key.isprintable():
                    query = query[:cursor_pos] + key + query[cursor_pos:]
                    cursor_pos += 1
                    cursor = 0
                    top = 0
                    continue
                continue

            if key == "up":
                cursor = max(0, cursor - 1)
            elif key == "down":
                cursor = min(max(0, len(view) - 1), cursor + 1)
            elif key == "pageup":
                cursor = max(0, cursor - max(1, len(lines) - 6))
            elif key == "pagedown":
                cursor = min(max(0, len(view) - 1), cursor + max(1, len(lines) - 6))
            elif key == "home":
                cursor = 0
            elif key == "end":
                cursor = max(0, len(view) - 1)
            elif key == "enter":
                if args.mode == "select":
                    if view:
                        output = view[cursor]["key"]
                    break
                chosen = [item["key"] for item in items if item["checked"]]
                if args.min and len(chosen) < args.min:
                    continue
                if args.max and len(chosen) > args.max:
                    continue
                output = ",".join(chosen)
                break
            elif key == " ":
                if args.mode == "multi" and view:
                    item = view[cursor]
                    if args.max and not item["checked"]:
                        selected = sum(1 for entry in items if entry["checked"])
                        if selected >= args.max:
                            continue
                    item["checked"] = not item["checked"]
            elif key in ("a", "A", "ф", "Ф"):
                if args.mode == "multi":
                    for item in view:
                        item["checked"] = True
            elif key in ("n", "N", "т", "Т"):
                if args.mode == "multi":
                    for item in view:
                        item["checked"] = False
            elif key in ("i", "I", "ш", "Ш"):
                if args.mode == "multi":
                    for item in view:
                        item["checked"] = not item["checked"]
            elif key == "/":
                if args.search or len(items) > 12:
                    searching = True
                    cursor_pos = len(query)
            elif key in ("j", "J"):
                cursor = min(max(0, len(view) - 1), cursor + 1)
            elif key in ("k", "K"):
                cursor = max(0, cursor - 1)
            elif key in ("q", "Q", "й", "Й"):
                if args.no_cancel:
                    continue
                screen.clear()
                return 130

        if output is not None:
            screen.clear()
            print(output)
        return 0
    except KeyboardInterrupt:
        screen.clear()
        return 130
    finally:
        restore()
        try:
            tty_out.close()
        except OSError:
            pass
        try:
            os.close(tty_fd)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
LAMPA_TUI_EOF
  TUI_READY=1
  return 0
}

# Plain numbered fallback.  $1 is select/multi, $2 is the item file, $3 is
# the default key list.  The result goes to TUI_RESULT.
tui_shell_pick() {
  _tsp_mode=$1
  _tsp_file=$2
  _tsp_default=${3-}
  if [ "$_tsp_mode" = "select" ]; then
    lprintf '\n  Выберите пункт:\n' '\n  Choose an item:\n'
  else
    lprintf '\n  Отметьте пункты (номера через запятую):\n' '\n  Choose items (comma-separated numbers):\n'
  fi
  awk -F '|' '{printf "    %2d) %s%s\n", NR, ($4 == "1" ? "[x] " : "[ ] "), $2}' "$_tsp_file"
  if [ "$_tsp_mode" = "select" ]; then
    ask2 "  Номер [1]: " "  Number [1]: " "1"
  else
    ask2 "  Номера (Enter — оставить отмеченные): " "  Numbers (Enter to keep the checked ones): " ""
  fi
  _tsp_answer=$ANSWER
  case "$_tsp_answer" in
    q|Q|quit|exit|отмена|Отмена) return 130 ;;
  esac
  if [ -z "$_tsp_answer" ]; then
    if [ "$_tsp_mode" = "select" ]; then
      if [ -n "$_tsp_default" ]; then
        TUI_RESULT=${_tsp_default%%,*}
      else
        TUI_RESULT=$(sed -n '1s/|.*//p' "$_tsp_file")
      fi
    else
      TUI_RESULT=$(awk -F '|' '$4 == "1" {printf "%s%s", (n++ ? "," : ""), $1}' "$_tsp_file")
    fi
    return 0
  fi
  _tsp_result=""
  for _tsp_part in $(printf '%s' "$_tsp_answer" | tr ',' ' '); do
    case "$_tsp_part" in
      *[!0-9]*) _tsp_key=$_tsp_part ;;
      *) _tsp_key=$(sed -n "${_tsp_part}s/|.*//p" "$_tsp_file") ;;
    esac
    [ -n "$_tsp_key" ] || continue
    if [ -z "$_tsp_result" ]; then
      _tsp_result=$_tsp_key
    else
      _tsp_result="$_tsp_result,$_tsp_key"
    fi
  done
  if [ -z "$_tsp_result" ] && [ "$_tsp_mode" = "select" ]; then
    _tsp_result=$(sed -n '1s/|.*//p' "$_tsp_file")
  fi
  TUI_RESULT=$_tsp_result
  return 0
}

# tui_pick select|multi "title" "hint" "default keys" < items
# Items are lines: key|label|description|checked
tui_pick() {
  _tp_mode=$1
  _tp_title=$2
  _tp_hint=${3-}
  _tp_default=${4-}
  TUI_RESULT=""
  if [ "$NONINTERACTIVE" = "1" ]; then
    # Unattended mode: return the default selection.
    TUI_RESULT=$_tp_default
    return 0
  fi
  _tp_items=$(mktemp "${TMPDIR:-/tmp}/lampa-tui-items.XXXXXX" 2>/dev/null || printf '%s' "${TMPDIR:-/tmp}/lampa-tui-items.$$")
  cat >"$_tp_items"
  _tp_rc=2
  if ensure_tui; then
    _tp_rc=0
    TUI_RESULT=$(python3 "$TUI_FILE" --mode "$_tp_mode" --lang "$UI_LANG" \
      --title "$_tp_title" --hint "$_tp_hint" --default "$_tp_default" \
      <"$_tp_items") || _tp_rc=$?
  fi
  if [ "$_tp_rc" = "2" ]; then
    _tp_rc=0
    tui_shell_pick "$_tp_mode" "$_tp_items" "$_tp_default" || _tp_rc=$?
  fi
  rm -f "$_tp_items" 2>/dev/null || true
  [ "$_tp_rc" = "0" ] || return "$_tp_rc"
  return 0
}

tui_select() {
  tui_pick select "$1" "${2-}" "${3-}"
}

tui_multi() {
  tui_pick multi "$1" "${2-}" "${3-}"
}

# Arrow-key yes/no prompt.  Cancel and Esc mean "no".
tui_confirm() {
  _tc_ru=$1
  _tc_en=$2
  _tc_default=${3:-n}
  _tc_key="2"
  case "$_tc_default" in y|Y|yes|YES|да|Да|д|Д) _tc_key="1" ;; esac
  tui_select "$(pick "$_tc_ru" "$_tc_en")" "" "$_tc_key" <<EOF
1|$(pick 'Да' 'Yes')||0
2|$(pick 'Нет' 'No')||0
EOF
  case "${TUI_RESULT:-}" in
    1) return 0 ;;
    *) return 1 ;;
  esac
}

rand_hex() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16
  else
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

rand_pin() {
  _n=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -dc '0-9')
  [ -n "$_n" ] || _n=1234
  printf '%04d\n' "$((_n % 10000))"
}

valid_port() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_pin() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -ge 4 ] && [ "${#1}" -le 12 ]
}

detect_ip() {
  _ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')
  if [ -z "$_ip" ]; then
    _ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  fi
  if [ -z "$_ip" ]; then
    _ip="127.0.0.1"
  fi
  printf '%s\n' "$_ip"
}

env_get() {
  _file=$1
  _key=$2
  [ -f "$_file" ] || return 0
  sed -n "s/^${_key}=//p" "$_file" 2>/dev/null | tail -n 1 | sed 's/^"//; s/"$//'
}

backup_file() {
  [ -f "$1" ] || return 0
  cp -a "$1" "$1.bak.$(date +%s)" 2>/dev/null || true
}

file_hash() {
  [ -f "$1" ] || { printf '%s' 'missing'; return 0; }
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  else
    cksum "$1" 2>/dev/null | awk '{print $1 "-" $2}'
  fi
}

verify_sha256() {
  _file=$1
  _expected=$2
  _label=$3
  [ -n "$_expected" ] || return 0
  if ! command -v sha256sum >/dev/null 2>&1; then
    die2 "sha256sum не найден: невозможно проверить $_label" "sha256sum is missing: cannot verify $_label"
  fi
  _actual=$(sha256sum "$_file" 2>/dev/null | awk '{print $1}')
  if [ "$_actual" != "$_expected" ]; then
    die2 "Контрольная сумма $_label не совпадает" "Checksum mismatch for $_label"
  fi
  ok_line "$_label: SHA-256 OK" "$_label: SHA-256 OK"
}

check_platform() {
  case "$(uname -s 2>/dev/null || printf unknown)" in
    Linux) ;;
    *) die2 "Поддерживается только Linux" "Only Linux is supported" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) TS_ARCH="amd64" ;;
    aarch64|arm64) TS_ARCH="arm64" ;;
    armv7l|armv7) TS_ARCH="arm7" ;;
    i386|i686) TS_ARCH="386" ;;
    *) die2 "Неизвестная архитектура: $(uname -m)" "Unknown architecture: $(uname -m)" ;;
  esac
}

check_python_version() {
  _pyver=$(python3 -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null || true)
  if [ -z "$_pyver" ] || ! python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' 2>/dev/null; then
    die2 "Нужен Python 3.8+ (найден ${_pyver:-нет})" "Python 3.8+ is required (found ${_pyver:-none})"
  fi
}

check_root_path() {
  case "$ROOT" in
    /|/bin|/boot|/dev|/etc|/lib|/lib64|/proc|/run|/sbin|/sys|/usr|/var|/opt)
      die2 "Нельзя устанавливать прямо в $ROOT" "Refusing to install directly into $ROOT" ;;
  esac
  if [ -f "$ROOT" ]; then
    die2 "$ROOT — это файл, нужен каталог" "$ROOT is a file, a directory is required"
  fi
}

check_disk_space() {
  _mode=${1:-warn}
  _probe=$ROOT
  while [ ! -d "$_probe" ] && [ "$_probe" != "/" ]; do
    _next=$(dirname "$_probe")
    [ "$_next" = "$_probe" ] && break
    _probe=$_next
  done
  _free=$(df -Pk "$_probe" 2>/dev/null | awk 'NR==2 {print $4}')
  case "$_free" in
    ''|*[!0-9]*) return 0 ;;
  esac
  _mb=$((_free / 1024))
  if [ "$_mode" = "strict" ] && [ "$_mb" -lt 2048 ]; then
    die2 "Мало места в $_probe: ${_mb} МБ (нужно минимум 2048 МБ)" "Not enough space in $_probe: ${_mb} MB (need at least 2048 MB)"
  fi
  if [ "$_mb" -lt 10240 ]; then
    warn2 "Мало места в $_probe: ${_mb} МБ. Медиатеке нужно значительно больше." "Low space in $_probe: ${_mb} MB. A media library needs much more."
  fi
}

check_ports_unique() {
  _seen=""
  _ports="$LAMPA_PORT $MEDIA_API_PORT $TORRSERVER_PORT $JACKETT_PORT $QBITTORRENT_PORT $FLARESOLVERR_PORT"
  [ "$INSTALL_JELLYFIN" = "1" ] && _ports="$_ports $JELLYFIN_PORT"
  for _p in $_ports; do
    [ -n "$_p" ] || continue
    case " $_seen " in
      *" $_p "*) die2 "Порт $_p назначен нескольким сервисам" "Port $_p is assigned to more than one service" ;;
    esac
    _seen="$_seen $_p"
  done
  case " $_seen " in
    *" 6881 "*) die2 "Порт 6881 занят торрент-клиентом; выберите другой порт сервиса" "Port 6881 belongs to the torrent client; choose another service port" ;;
  esac
}

port_in_use_tcp() {
  _p=$1
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk -v p=":$_p" 'NR > 1 && substr($4, length($4) - length(p) + 1) == p { found = 1 } END { exit found ? 0 : 1 }'
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$_p" -sTCP:LISTEN >/dev/null 2>&1
  elif command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | awk -v p=":$_p" 'NR > 2 && substr($4, length($4) - length(p) + 1) == p { found = 1 } END { exit found ? 0 : 1 }'
  else
    return 1
  fi
}

port_in_use_udp() {
  _p=$1
  if command -v ss >/dev/null 2>&1; then
    ss -lun 2>/dev/null | awk -v p=":$_p" 'NR > 1 && substr($4, length($4) - length(p) + 1) == p { found = 1 } END { exit found ? 0 : 1 }'
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iUDP:"$_p" >/dev/null 2>&1
  elif command -v netstat >/dev/null 2>&1; then
    netstat -lun 2>/dev/null | awk -v p=":$_p" 'NR > 2 && substr($4, length($4) - length(p) + 1) == p { found = 1 } END { exit found ? 0 : 1 }'
  else
    return 1
  fi
}

check_ports_free() {
  [ "${LAMPA_SKIP_PORT_CHECK:-0}" = "1" ] && return 0
  _busy=""
  _ports="$LAMPA_PORT $MEDIA_API_PORT $TORRSERVER_PORT $JACKETT_PORT $QBITTORRENT_PORT $FLARESOLVERR_PORT"
  [ "$INSTALL_JELLYFIN" = "1" ] && _ports="$_ports $JELLYFIN_PORT"
  for _p in $_ports; do
    port_in_use_tcp "$_p" && _busy="$_busy $_p/tcp"
  done
  port_in_use_tcp 6881 && _busy="$_busy 6881/tcp"
  port_in_use_udp 6881 && _busy="$_busy 6881/udp"
  if [ -n "$_busy" ]; then
    die2 "Порты уже заняты:$_busy. Остановите старый стек или выберите другие порты. Пропустить проверку: LAMPA_SKIP_PORT_CHECK=1" \
      "Ports already in use:$_busy. Stop the old stack or choose other ports. Skip the check: LAMPA_SKIP_PORT_CHECK=1"
  fi
}

check_preflight() {
  _mode=${1:-warn}
  check_root_path
  check_ports_unique
  [ "$_mode" = "fresh" ] && check_ports_free
  check_disk_space "$([ "$_mode" = "fresh" ] && printf strict || printf warn)"
}

# --------------------------------------------------------------------------
# Prerequisites
# --------------------------------------------------------------------------

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    say2 "Запустите установщик от root:" "Run the installer as root:"
    printf '  curl -fsSL <install.sh URL> | sudo sh\n\n'
    exit 1
  fi
}

install_pkgs() {
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y "$@" >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y "$@" >/dev/null 2>&1
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "$@"
  else
    return 1
  fi
}

# Pick an available Compose v2 command.  A v1 docker-compose binary is
# rejected because the stack uses profiles.
compose_set() {
  if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
    return 0
  fi
  if command -v docker-compose >/dev/null 2>&1; then
    _cv=$(docker-compose version --short 2>/dev/null | head -n 1 | sed 's/^v//')
    case "$_cv" in
      2.*) COMPOSE="docker-compose"; return 0 ;;
    esac
  fi
  return 1
}

# Install the Compose plugin when Docker itself is already present but the
# plugin is missing (common with distro-packaged Docker).  Try the distro
# packages first and fall back to Docker's official CLI plugin binary.
ensure_compose() {
  compose_set && return 0

  for _pkg in docker-compose-plugin docker-compose-v2 docker-compose; do
    install_pkgs "$_pkg" >/dev/null 2>&1 || true
    compose_set && return 0
  done

  _arch=$(uname -m 2>/dev/null || echo x86_64)
  case "$_arch" in
    x86_64|amd64) _arch=x86_64 ;;
    aarch64|arm64) _arch=aarch64 ;;
    armv7l|armv7) _arch=armv7 ;;
    *) return 1 ;;
  esac
  _dir="/usr/local/lib/docker/cli-plugins"
  mkdir -p "$_dir" || return 1
  _tmp="$_dir/docker-compose.tmp.$$"
  if curl -fsSL --max-time 180 \
      "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$_arch" \
      -o "$_tmp" 2>/dev/null; then
    chmod +x "$_tmp" && mv "$_tmp" "$_dir/docker-compose"
    compose_set && return 0
  fi
  rm -f "$_tmp" 2>/dev/null || true
  return 1
}

check_prerequisites() {
  check_platform

  _missing=""
  for _cmd in curl tar python3 ffmpeg ffprobe; do
    command -v "$_cmd" >/dev/null 2>&1 || _missing="$_missing $_cmd"
  done
  if [ -n "$_missing" ]; then
    log2 "Не найдены:$_missing" "Missing:$_missing"
    if [ "$ASSUME_YES" = "1" ] || confirm2 "Установить недостающие пакеты (python3, ffmpeg, curl, tar)?" "Install the missing packages (python3, ffmpeg, curl, tar)?"; then
      install_pkgs python3 ffmpeg curl tar || die2 "Не удалось установить пакеты:$_missing" "Could not install packages:$_missing"
    else
      die2 "Установите вручную:$_missing" "Install them manually:$_missing"
    fi
  fi

  if ! command -v docker >/dev/null 2>&1; then
    if [ "$ASSUME_YES" = "1" ] || confirm2 "Docker не найден. Установить Docker?" "Docker was not found. Install Docker?"; then
      curl -fsSL https://get.docker.com | sh || die2 "Не удалось установить Docker" "Could not install Docker"
      systemctl enable --now docker >/dev/null 2>&1 || true
    else
      die2 "Docker обязателен" "Docker is required"
    fi
  fi

  check_python_version

  if compose_set; then
    :
  else
    if [ "$ASSUME_YES" = "1" ] || confirm2 "Docker Compose не найден. Установить Docker Compose?" "Docker Compose was not found. Install Docker Compose?"; then
      ensure_compose || die2 "Не удалось установить Docker Compose. Установите пакет docker-compose-plugin (или docker-compose) и повторите." "Could not install Docker Compose. Install the docker-compose-plugin (or docker-compose) package and try again."
    else
      die2 "Docker Compose обязателен: установите docker-compose-plugin или docker-compose" "Docker Compose is required: install docker-compose-plugin or docker-compose"
    fi
  fi

  if ! command -v systemctl >/dev/null 2>&1; then
    warn2 "systemd не найден: media-api не будет установлен как служба" "systemd was not found: media-api will not be installed as a service"
  fi
}

# --------------------------------------------------------------------------
# Source files
# --------------------------------------------------------------------------

# Print candidate archive URLs, most likely first.  Gitea and Forgejo serve
# repository archives under /api/v1/repos/<owner>/<repo>/archive/<ref>; the
# web /archive path is disabled on some instances and returns 404.  GitHub and
# GitLab keep their own layout.
repo_archive_urls() {
  case "$REPO_URL" in
    http://*|https://*) ;;
    *) return 0 ;;
  esac
  _ra_repo=${REPO_URL%.git}
  _ra_scheme=${_ra_repo%%://*}
  _ra_rest=${_ra_repo#*://}
  _ra_host=${_ra_rest%%/*}
  _ra_path=${_ra_rest#*/}
  case "$_ra_host" in
    github.com|gitlab.com)
      printf '%s\n' "$_ra_repo/archive/refs/heads/main.tar.gz"
      ;;
    *)
      printf '%s\n' "$_ra_scheme://$_ra_host/api/v1/repos/$_ra_path/archive/main.tar.gz"
      printf '%s\n' "$_ra_repo/archive/refs/heads/main.tar.gz"
      printf '%s\n' "$_ra_repo/archive/main.tar.gz"
      ;;
  esac
}

prepare_source() {
  _dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || pwd)
  if [ -f "$_dir/media_api.py" ] && [ -f "$_dir/modification.js" ]; then
    SRC="$_dir"
    return 0
  fi
  if command -v git >/dev/null 2>&1; then
    if spin "$(pick 'Скачиваю файлы проекта...' 'Downloading project files...')" \
         git clone --depth 1 "$REPO_URL" "$WORKDIR/repo"; then
      SRC="$WORKDIR/repo"
      return 0
    fi
  fi
  _urls="${WORKDIR:-${TMPDIR:-/tmp}}/archive-urls.$$"
  : > "$_urls"
  if [ -n "$REPO_ARCHIVE" ]; then
    printf '%s\n' "$REPO_ARCHIVE" >> "$_urls"
  fi
  repo_archive_urls >> "$_urls"
  while IFS= read -r _url; do
    [ -n "$_url" ] || continue
    if spin "$(pick 'Скачиваю архив проекта...' 'Downloading the project archive...')" \
         curl -fsSL "$_url" -o "$WORKDIR/repo.tar.gz"; then
      verify_sha256 "$WORKDIR/repo.tar.gz" "$REPO_ARCHIVE_SHA256" "$(pick 'архив проекта' 'project archive')"
      mkdir -p "$WORKDIR/repo"
      tar -xzf "$WORKDIR/repo.tar.gz" -C "$WORKDIR/repo" --strip-components=1 2>/dev/null || continue
      rm -f "$_urls"
      SRC="$WORKDIR/repo"
      return 0
    fi
  done < "$_urls"
  rm -f "$_urls"
  die2 "Не удалось скачать файлы проекта" "Could not download the project files"
}

install_lampa_files() {
  _html="$ROOT/lampa/html"
  mkdir -p "$_html/plugins"
  if [ -f "$_html/index.html" ]; then
    if ! confirm2 "Lampa уже установлена в $_html. Обновить её файлы?" "Lampa is already installed in $_html. Update its files?"; then
      log2 "Lampa: оставляю существующие файлы" "Lampa: keeping the existing files"
      return 0
    fi
  fi
  _tmp="$WORKDIR/lampa"
  mkdir -p "$_tmp"
  if ! spin "$(pick 'Скачиваю Lampa...' 'Downloading Lampa...')" \
       curl -fsSL "$LAMPA_URL" -o "$_tmp/lampa.tar.gz"; then
    die2 "Не удалось скачать Lampa" "Could not download Lampa"
  fi
  verify_sha256 "$_tmp/lampa.tar.gz" "$LAMPA_SHA256" "Lampa"
  tar -xzf "$_tmp/lampa.tar.gz" -C "$_tmp" --strip-components=1 || die2 "Не удалось распаковать Lampa" "Could not unpack Lampa"
  cp -a "$_tmp/." "$_html/"
  ok_line "Lampa: файлы установлены" "Lampa: files installed"
}

install_lampa_nginx() {
  mkdir -p "$ROOT/lampa"
  if [ -f "$SRC/lampa/nginx.conf" ]; then
    cp "$SRC/lampa/nginx.conf" "$ROOT/lampa/nginx.conf"
  else
    cat >"$ROOT/lampa/nginx.conf" <<'EOF'
server {
    listen 80;
    server_name _;

    root /usr/share/nginx/html;
    index index.html;

    charset utf-8;
    charset_types text/css application/javascript application/json image/svg+xml;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/javascript application/json image/svg+xml;

    location = /setup.js {
        add_header Cache-Control "no-store, no-cache, must-revalidate";
        try_files $uri =404;
    }

    location ^~ /plugins/ {
        add_header Cache-Control "no-cache";
        try_files $uri =404;
    }

    location ~* \.js$ {
        try_files $uri =404;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }
}
EOF
  fi
  update_lampa_nginx_slugs
  write_external_proxy_snippet
  reload_lampa_nginx
}

LAMPA_OVERRIDE_MARKER="# Managed by install.sh: Lampa was removed."

# Stop and remove the Lampa container and keep Compose from recreating it.
# Media, downloads and the library are not touched.
uninstall_lampa() {
  clear_screen
  _lr_root=${ROOT:-$DEFAULT_ROOT}
  ask2 "Корень установки [$_lr_root]: " "Install root [$_lr_root]: " "$_lr_root"
  _lr_root=$ANSWER
  [ -d "$_lr_root" ] || { warn2 "Каталог не найден: $_lr_root" "Directory not found: $_lr_root"; return 0; }

  lprintf '\n  Lampa — это веб-интерфейс. Её удаление не трогает фильмы,\n' \
    '\n  Lampa is the web UI. Removing it does not touch movies,\n'
  lprintf '  сериалы, музыку и скачанные файлы.\n' \
    '  series, music or downloaded files.\n\n'
  if ! confirm2 "Удалить Lampa?" "Remove Lampa?" "n"; then
    log2 "Lampa: отменено" "Lampa: cancelled"
    return 0
  fi

  [ -n "$COMPOSE" ] || compose_set || true
  if [ -n "$COMPOSE" ] && [ -f "$_lr_root/docker-compose.yml" ]; then
    spin "$(pick 'Останавливаю Lampa...' 'Stopping Lampa...')" \
      sh -c 'cd "$1" && shift && exec "$@"' sh "$_lr_root" $COMPOSE stop lampa || true
    ( cd "$_lr_root" && $COMPOSE rm -sf lampa ) >/dev/null 2>&1 || true
  fi
  if command -v docker >/dev/null 2>&1; then
    docker rm -f lampa >/dev/null 2>&1 || true
  fi

  # An override keeps the service definition but puts it behind a profile, so
  # a later "docker compose up -d" does not bring Lampa back.  Updates
  # overwrite docker-compose.yml, but this file survives them.
  if [ -f "$_lr_root/docker-compose.yml" ] && \
     grep -qE '^[[:space:]]+lampa:' "$_lr_root/docker-compose.yml"; then
    _lr_override="$_lr_root/docker-compose.override.yml"
    if [ -f "$_lr_override" ] && ! grep -qF "$LAMPA_OVERRIDE_MARKER" "$_lr_override"; then
      backup_file "$_lr_override"
      warn2 "Существующий docker-compose.override.yml сохранён как копия .bak" \
        "The existing docker-compose.override.yml was saved as a .bak copy"
    fi
    cat >"$_lr_override" <<EOF
$LAMPA_OVERRIDE_MARKER
services:
  lampa:
    profiles: ["lampa-removed"]
EOF
  fi

  ok_line "Lampa остановлена и удалена" "Lampa has been stopped and removed"
  if confirm2 "Удалить и файлы Lampa ($_lr_root/lampa)?" "Also delete the Lampa files ($_lr_root/lampa)?" "n"; then
    rm -rf "$_lr_root/lampa"
    ok_line "Файлы Lampa удалены" "Lampa files deleted"
  else
    lprintf '  Файлы оставлены: %s/lampa\n' '  Files kept: %s/lampa\n' "$_lr_root"
  fi
  lprintf '  Вернуть Lampa можно установкой с нуля в тот же каталог.\n' \
    '  To bring Lampa back, run a fresh install into the same directory.\n\n'
}

# --------------------------------------------------------------------------
# Full stack removal
# --------------------------------------------------------------------------

STACK_DEL_CONTAINERS=1
STACK_DEL_APP=1
STACK_DEL_LAMPA=1
STACK_DEL_SECRETS=1
STACK_DEL_SYSTEMD=1
STACK_DEL_JACKETT=0
STACK_DEL_QBT=0
STACK_DEL_JELLYFIN=0
STACK_DEL_MEDIA=0
STACK_DEL_DOWNLOADS=0
STACK_DEL_IMAGES=0
STACK_DEL_EMPTY=1

# Item lines for the arrow-key removal checklist.
stack_menu_items() {
  printf '1|%s|%s|%s\n' "$(pick 'Контейнеры и сеть этого стека (не все Docker)' 'Containers and network of this stack (not all Docker)')" \
    "$(pick 'Только сервисы media: lampa, jackett, qbittorrent, torrserver, flaresolverr, jellyfin, gateway-proxy.' 'Only media services: lampa, jackett, qbittorrent, torrserver, flaresolverr, jellyfin, gateway-proxy.')" "$STACK_DEL_CONTAINERS"
  printf '2|%s|%s|%s\n' "$(pick 'Файлы приложения' 'Application files')" "$(pick 'api, scripts, torrserver, torrserver-gst, compose' 'api, scripts, torrserver, torrserver-gst, compose')" "$STACK_DEL_APP"
  printf '3|%s|%s|%s\n' "$(pick 'Lampa и её файлы' 'Lampa and its files')" "" "$STACK_DEL_LAMPA"
  printf '4|%s|%s|%s\n' "$(pick 'Секреты и .env' 'Secrets and .env')" "$(pick 'Пароли, PIN и настройки окружения' 'Passwords, PIN and environment settings')" "$STACK_DEL_SECRETS"
  printf '5|%s|%s|%s\n' "$(pick 'Службы media-api (systemd)' 'media-api services (systemd)')" "" "$STACK_DEL_SYSTEMD"
  printf '6|%s|%s|%s\n' "$(pick 'Настройки Jackett' 'Jackett settings')" "$(pick 'Индексы и аккаунты' 'Indexers and accounts')" "$STACK_DEL_JACKETT"
  printf '7|%s|%s|%s\n' "$(pick 'Настройки qBittorrent' 'qBittorrent settings')" "$(pick 'Торренты и сессии' 'Torrents and sessions')" "$STACK_DEL_QBT"
  printf '8|%s|%s|%s\n' "$(pick 'Настройки Jellyfin' 'Jellyfin settings')" "" "$STACK_DEL_JELLYFIN"
  printf '9|%s|%s; %s; %s|%s\n' "$(pick 'Медиатека' 'Media library')" "$STACK_MOVIES" "$STACK_SERIES" "$STACK_MUSIC" "$STACK_DEL_MEDIA"
  printf '10|%s|%s|%s\n' "$(pick 'Недокачанные загрузки' 'Unfinished downloads')" "$STACK_DOWNLOADS" "$STACK_DEL_DOWNLOADS"
  printf '11|%s|%s|%s\n' "$(pick 'Docker-образы стека' 'Stack Docker images')" "" "$STACK_DEL_IMAGES"
  printf '12|%s|%s|%s\n' "$(pick 'Удалить опустевшие каталоги' 'Remove empty directories')" "" "$STACK_DEL_EMPTY"
}

stack_set_from_keys() {
  STACK_DEL_CONTAINERS=0
  STACK_DEL_APP=0
  STACK_DEL_LAMPA=0
  STACK_DEL_SECRETS=0
  STACK_DEL_SYSTEMD=0
  STACK_DEL_JACKETT=0
  STACK_DEL_QBT=0
  STACK_DEL_JELLYFIN=0
  STACK_DEL_MEDIA=0
  STACK_DEL_DOWNLOADS=0
  STACK_DEL_IMAGES=0
  STACK_DEL_EMPTY=0
  for _ssk_key in $(printf '%s' "$1" | tr ',' ' '); do
    case "$_ssk_key" in
      1) STACK_DEL_CONTAINERS=1 ;;
      2) STACK_DEL_APP=1 ;;
      3) STACK_DEL_LAMPA=1 ;;
      4) STACK_DEL_SECRETS=1 ;;
      5) STACK_DEL_SYSTEMD=1 ;;
      6) STACK_DEL_JACKETT=1 ;;
      7) STACK_DEL_QBT=1 ;;
      8) STACK_DEL_JELLYFIN=1 ;;
      9) STACK_DEL_MEDIA=1 ;;
      10) STACK_DEL_DOWNLOADS=1 ;;
      11) STACK_DEL_IMAGES=1 ;;
      12) STACK_DEL_EMPTY=1 ;;
    esac
  done
}

stack_checked_keys() {
  _sck=""
  for _sck_pair in \
    "1:$STACK_DEL_CONTAINERS" "2:$STACK_DEL_APP" "3:$STACK_DEL_LAMPA" \
    "4:$STACK_DEL_SECRETS" "5:$STACK_DEL_SYSTEMD" "6:$STACK_DEL_JACKETT" \
    "7:$STACK_DEL_QBT" "8:$STACK_DEL_JELLYFIN" "9:$STACK_DEL_MEDIA" \
    "10:$STACK_DEL_DOWNLOADS" "11:$STACK_DEL_IMAGES" "12:$STACK_DEL_EMPTY"; do
    case "$_sck_pair" in
      *:1)
        _sck="${_sck}${_sck:+,}${_sck_pair%%:*}"
        ;;
    esac
  done
  printf '%s' "$_sck"
}

# Refuse the paths where a mistaken rm -rf would destroy the system.
stack_safe_path() {
  case "$1" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *"/../"*|*"/.."|*"/./"*|*"/.") return 1 ;;
  esac
  case "$1" in
    ""|"/"|"/root"|"/home"|"/opt"|"/usr"|"/etc"|"/var"|"/bin"|"/sbin"| \
    "/boot"|"/dev"|"/proc"|"/sys"|"/tmp"|"/mnt"|"/media"|"/srv"|"/data")
      return 1 ;;
  esac
  [ "${#1}" -ge 5 ] || return 1
  return 0
}

stack_apply() {
  _sr=$STACK_ROOT

  if [ "$STACK_DEL_MEDIA" = "1" ]; then
    lprintf '\n  ВНИМАНИЕ: будут удалены фильмы, сериалы и музыка:\n' \
      '\n  WARNING: movies, series and music will be deleted:\n'
    printf '    %s\n    %s\n    %s\n' "$STACK_MOVIES" "$STACK_SERIES" "$STACK_MUSIC"
    ask2 "  Введите DELETE, чтобы разрешить удаление медиатеки: " \
      "  Type DELETE to allow deleting the media library: " ""
    if [ "$ANSWER" != "DELETE" ]; then
      warn2 "Медиатека не будет удалена. Снимите галочку 9, если передумали." \
        "The media library will not be deleted. Untick item 9 if you changed your mind."
      return 0
    fi
  fi

  if ! confirm2 "  Удалить выбранное? Это необратимо." \
      "  Delete the selected items? This cannot be undone." "n"; then
    log2 "Удаление стека отменено" "Stack removal cancelled"
    return 0
  fi

  if { [ "$STACK_DEL_MEDIA" = "1" ] || [ "$STACK_DEL_DOWNLOADS" = "1" ]; } && \
     [ "$STACK_DEL_CONTAINERS" != "1" ] && \
     confirm2 "  Остановить контейнеры перед удалением файлов?" \
       "  Stop the containers before deleting files?" "y"; then
    STACK_DEL_CONTAINERS=1
  fi

  if [ "$STACK_DEL_SYSTEMD" = "1" ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl disable --now media-api.service >/dev/null 2>&1 || true
      systemctl stop media-api.service >/dev/null 2>&1 || true
      systemctl disable --now media-indexer-warm.timer >/dev/null 2>&1 || true
      systemctl stop media-indexer-warm.timer >/dev/null 2>&1 || true
    fi
    rm -f /etc/systemd/system/media-api.service /etc/default/media-api
    rm -f /etc/systemd/system/media-indexer-warm.service \
      /etc/systemd/system/media-indexer-warm.timer
    rm -rf /etc/systemd/system/media-api.service.d
    if command -v systemctl >/dev/null 2>&1; then
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    ok_line "Службы media-api удалены" "The media-api services were removed"
  fi

  if [ "$STACK_DEL_CONTAINERS" = "1" ]; then
    _project=$(sed -n 's/^name:[[:space:]]*//p' "$_sr/docker-compose.yml" 2>/dev/null | head -n 1 | tr -d "\"'")
    [ -n "$_project" ] || _project=$(basename "$_sr" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g')
    [ -n "$COMPOSE" ] || compose_set || true
    if [ -n "$COMPOSE" ] && [ -f "$_sr/docker-compose.yml" ]; then
      spin "$(pick 'Останавливаю и удаляю контейнеры...' 'Stopping and removing containers...')" \
        sh -c 'cd "$1" && shift && exec "$@"' sh "$_sr" \
        $COMPOSE --profile "*" down --remove-orphans || true
    fi
    if command -v docker >/dev/null 2>&1; then
      # Remove only containers that belong to this Compose project.  Other
      # stacks and manually started containers are left alone.
      _ids=$(docker ps -aq --filter "label=com.docker.compose.project=$_project" 2>/dev/null || true)
      for _cid in $_ids; do
        docker rm -f "$_cid" >/dev/null 2>&1 || true
      done
      docker network rm "${_project}_media-network" >/dev/null 2>&1 || true
    fi
    ok_line "Контейнеры и сеть этого стека удалены" "This stack's containers and network were removed"
  fi

  if [ "$STACK_DEL_IMAGES" = "1" ] && command -v docker >/dev/null 2>&1; then
    _imgs="local/torrserver-gst:latest"
    if [ -f "$_sr/docker-compose.yml" ]; then
      _imgs="$_imgs
$(sed -n 's/^[[:space:]]*image:[[:space:]]*//p' "$_sr/docker-compose.yml" | sed 's/[[:space:]]*$//' | sort -u)"
    fi
    for _img in $_imgs; do
      [ -n "$_img" ] || continue
      docker rmi "$_img" >/dev/null 2>&1 || true
    done
    ok_line "Docker-образы удалены (если не используются другими)" \
      "Docker images removed (unless used by other containers)"
  fi

  if [ "$STACK_DEL_APP" = "1" ]; then
    rm -rf "$_sr/api" "$_sr/scripts" "$_sr/torrserver-gst" "$_sr/torrserver"
    rm -f "$_sr/docker-compose.yml" "$_sr/docker-compose.override.yml" \
      "$_sr/README.md" "$_sr/README_ru.md" "$_sr/DISCLAIMER.md" \
      "$_sr/DISCLAIMER_ru.md" "$_sr/PRIVACY.md" "$_sr/PRIVACY_ru.md" \
      "$_sr/SECURITY.md" "$_sr/THIRD_PARTY.md" "$_sr/LICENSE" \
      "$_sr/compose.env.example" "$_sr/.env.example"
    rm -rf "$_sr/licenses"
    ok_line "Файлы приложения удалены" "Application files were removed"
  fi

  if [ "$STACK_DEL_LAMPA" = "1" ]; then
    rm -rf "$_sr/lampa"
    ok_line "Файлы Lampa удалены" "Lampa files were removed"
  fi

  if [ "$STACK_DEL_SECRETS" = "1" ]; then
    rm -rf "$_sr/secrets"
    rm -f "$_sr/.env"
    ok_line "Секреты и .env удалены" "Secrets and .env were removed"
  fi

  if [ "$STACK_DEL_JACKETT" = "1" ]; then
    rm -rf "$_sr/jackett"
    ok_line "Настройки Jackett удалены" "Jackett settings were removed"
  fi

  if [ "$STACK_DEL_QBT" = "1" ]; then
    rm -rf "$_sr/qbittorrent"
    ok_line "Настройки qBittorrent удалены" "qBittorrent settings were removed"
  fi

  if [ "$STACK_DEL_JELLYFIN" = "1" ]; then
    rm -rf "$_sr/jellyfin"
    ok_line "Настройки Jellyfin удалены" "Jellyfin settings were removed"
  fi

  if [ "$STACK_DEL_MEDIA" = "1" ]; then
    for _p in "$STACK_MOVIES" "$STACK_SERIES" "$STACK_MUSIC"; do
      if stack_safe_path "$_p" && [ "$_p" != "$_sr" ]; then
        rm -rf -- "$_p"
        ok_line "Удалено: $_p" "Deleted: $_p"
      else
        warn2 "Пропускаю небезопасный путь: $_p" "Skipping an unsafe path: $_p"
      fi
    done
  fi

  if [ "$STACK_DEL_DOWNLOADS" = "1" ]; then
    if stack_safe_path "$STACK_DOWNLOADS"; then
      rm -rf -- "$STACK_DOWNLOADS"
      ok_line "Загрузки удалены: $STACK_DOWNLOADS" "Downloads deleted: $STACK_DOWNLOADS"
    else
      warn2 "Пропускаю небезопасный путь: $STACK_DOWNLOADS" \
        "Skipping an unsafe path: $STACK_DOWNLOADS"
    fi
  fi

  if [ "$STACK_DEL_EMPTY" = "1" ]; then
    for _d in "$_sr/content/.incoming" "$_sr/content" "$_sr"; do
      [ -d "$_d" ] && rmdir "$_d" 2>/dev/null || true
    done
    ok_line "Пустые каталоги убраны" "Empty directories were removed"
  fi

  printf '\n'
  lprintf '  Готово. Если что-то осталось, его можно удалить вручную.\n' \
    '  Done. Anything left can be removed manually.\n\n'
}

uninstall_stack() {
  clear_screen
  _us_root=${ROOT:-$DEFAULT_ROOT}
  ask2 "Корень установки [$_us_root]: " "Install root [$_us_root]: " "$_us_root"
  _us_root=$ANSWER
  [ -d "$_us_root" ] || { warn2 "Каталог не найден: $_us_root" "Directory not found: $_us_root"; return 0; }

  STACK_ROOT=$_us_root
  STACK_MOVIES=$(env_get "$_us_root/.env" MOVIES_PATH 2>/dev/null || true)
  STACK_SERIES=$(env_get "$_us_root/.env" SERIES_PATH 2>/dev/null || true)
  STACK_MUSIC=$(env_get "$_us_root/.env" MUSIC_PATH 2>/dev/null || true)
  [ -n "$STACK_MOVIES" ] || STACK_MOVIES="$_us_root/content/movies"
  [ -n "$STACK_SERIES" ] || STACK_SERIES="$_us_root/content/series"
  [ -n "$STACK_MUSIC" ] || STACK_MUSIC="$_us_root/content/music"
  STACK_DOWNLOADS="$_us_root/content/.incoming"

  STACK_DEL_CONTAINERS=1
  STACK_DEL_APP=1
  STACK_DEL_LAMPA=1
  STACK_DEL_SECRETS=1
  STACK_DEL_SYSTEMD=1
  STACK_DEL_JACKETT=0
  STACK_DEL_QBT=0
  STACK_DEL_JELLYFIN=0
  STACK_DEL_MEDIA=0
  STACK_DEL_DOWNLOADS=0
  STACK_DEL_IMAGES=0
  STACK_DEL_EMPTY=1

  lprintf '\n  Удаление стека из %s.\n' '\n  Removing the stack from %s.\n' "$_us_root"
  lprintf '  Медиатека, загрузки и настройки Jackett/qBittorrent по умолчанию остаются.\n' \
    '  The media library, downloads and Jackett/qBittorrent settings are kept by default.\n'
  if ! confirm2 "  Настроить удаление?" "  Configure the removal?" "y"; then
    log2 "Удаление стека отменено" "Stack removal cancelled"
    return 0
  fi

  if ! tui_multi "$(pick 'Что удалить?' 'What should be deleted?')" \
      "$(pick 'Пробел — галочка. Enter — применить. Медиатека требует отдельного подтверждения.' 'Space toggles. Enter applies. The media library needs a separate confirmation.')" \
      "$(stack_checked_keys)" <<EOF
$(stack_menu_items)
EOF
  then
    log2 "Удаление стека отменено" "Stack removal cancelled"
    return 0
  fi
  stack_set_from_keys "${TUI_RESULT:-}"
  stack_apply
  return 0
}

install_legal_docs() {
  for _doc in DISCLAIMER.md DISCLAIMER_ru.md PRIVACY.md PRIVACY_ru.md \
              SECURITY.md THIRD_PARTY.md LICENSE; do
    if [ -f "$SRC/$_doc" ]; then
      cp "$SRC/$_doc" "$ROOT/$_doc"
    fi
  done
  if [ -d "$SRC/licenses" ]; then
    mkdir -p "$ROOT/licenses"
    cp -a "$SRC/licenses/." "$ROOT/licenses/"
  fi
}

install_torrserver_binary() {
  [ -n "$TS_ARCH" ] || check_platform
  TORRSERVER_BINARY="TorrServer-gst-linux-$TS_ARCH"
  _bin="$ROOT/torrserver-gst/$TORRSERVER_BINARY"
  mkdir -p "$ROOT/torrserver-gst"
  if [ -x "$_bin" ]; then
    verify_sha256 "$_bin" "$TORRSERVER_SHA256" "TorrServer"
    ok_line "TorrServer: бинарник уже на месте" "TorrServer: binary already present"
    return 0
  fi
  if ! spin "$(pick "Скачиваю TorrServer ($TS_ARCH)..." "Downloading TorrServer ($TS_ARCH)...")" \
       curl -fL "$TORRSERVER_RELEASE/$TORRSERVER_BINARY" -o "$_bin"; then
    die2 "Не удалось скачать TorrServer" "Could not download TorrServer"
  fi
  verify_sha256 "$_bin" "$TORRSERVER_SHA256" "TorrServer"
  chmod +x "$_bin"
}

# --------------------------------------------------------------------------
# Configuration writers
# --------------------------------------------------------------------------

write_compose_env() {
  if [ "${KILLSWITCH_ROUTE:-0}" = "1" ]; then
    # The L3 route already covers tracker, peer and DHT traffic; a proxy on
    # top of it would only add another failure point.
    TS_PROXYURL=""
    TS_PROXYMODE="tracker"
  fi
  cat >"$ROOT/.env" <<EOF
MOVIES_PATH="$MOVIES_DIR"
SERIES_PATH="$SERIES_DIR"
MUSIC_PATH="$MUSIC_DIR"
TZ="$TZ_DEFAULT"
LAN_HOST="$LAN_IP"

LAMPA_PORT="$LAMPA_PORT"
TORRSERVER_PORT="$TORRSERVER_PORT"
JACKETT_PORT="$JACKETT_PORT"
QBITTORRENT_PORT="$QBITTORRENT_PORT"
FLARESOLVERR_PORT="$FLARESOLVERR_PORT"
JELLYFIN_PORT="$JELLYFIN_PORT"

TORRSERVER_BINARY="$TORRSERVER_BINARY"
TS_PROXYURL="${TS_PROXYURL:-}"
TS_PROXYMODE="${TS_PROXYMODE:-tracker}"
GATEWAY_KILL_SWITCH="${GATEWAY_KILL_SWITCH:-0}"

TORRENT_SUBNET="${TORRENT_SUBNET:-172.31.0.0/24}"
KILLSWITCH_ROUTE="${KILLSWITCH_ROUTE:-0}"
KILLSWITCH_GATEWAY="${KILLSWITCH_GATEWAY:-}"
KILLSWITCH_LAN_SUBNET="${KILLSWITCH_LAN_SUBNET:-}"
KILLSWITCH_PEER_PORT="${KILLSWITCH_PEER_PORT:-6881}"
EOF
  chmod 600 "$ROOT/.env"
}

json_escape() {
  python3 -c 'import json,sys; sys.stdout.write(json.dumps(sys.argv[1], ensure_ascii=False)[1:-1])' "$1"
}

write_secrets() {
  mkdir -p "$ROOT/secrets"
  cat >"$ROOT/secrets/secrets.json" <<EOF
{
  "download_pin": "$(json_escape "$DOWNLOAD_PIN")",
  "pin_max_attempts": $PIN_MAX_ATTEMPTS,
  "pin_lockout_seconds": $PIN_LOCKOUT_SECONDS,
  "pin_session_seconds": $PIN_SESSION_SECONDS,
  "qbittorrent_user": "$(json_escape "$QBT_USER")",
  "qbittorrent_password": "$(json_escape "$QBT_PASS")",
  "jackett_admin_password": "$(json_escape "$JACKETT_ADMIN_PASS")",
  "jackett_admin_password_mode": "$(json_escape "$JACKETT_ADMIN_MODE")"
}
EOF
  chmod 600 "$ROOT/secrets/secrets.json"
}

# Merge the Jackett admin password into an existing secrets.json without
# touching the other keys.  Used by modes that must not rewrite every secret
# (for example an upgrade that only adds the password).
save_jackett_admin_password() {
  _sjap_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  _sjap_file="$_sjap_root/secrets/secrets.json"
  [ -n "${JACKETT_ADMIN_PASS:-}" ] || return 0
  mkdir -p "$_sjap_root/secrets"
  python3 - "$_sjap_file" "$JACKETT_ADMIN_PASS" "${JACKETT_ADMIN_MODE:-generated}" <<'PY' 2>/dev/null || return 1
import json
import os
import sys

path, value, mode = sys.argv[1], sys.argv[2], sys.argv[3]
data = {}
if os.path.exists(path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        data = {}
data["jackett_admin_password"] = value
data["jackett_admin_password_mode"] = mode
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as handle:
    json.dump(data, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
}

load_jackett_admin_password() {
  _ljap_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  _ljap_file="$_ljap_root/secrets/secrets.json"
  [ -f "$_ljap_file" ] || return 0
  _ljap_value=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("jackett_admin_password") or "")' "$_ljap_file" 2>/dev/null || true)
  _ljap_mode=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("jackett_admin_password_mode") or "")' "$_ljap_file" 2>/dev/null || true)
  if [ -n "$_ljap_mode" ]; then
    JACKETT_ADMIN_MODE="$_ljap_mode"
  elif [ -n "$_ljap_value" ]; then
    JACKETT_ADMIN_MODE="generated"
  fi
  if [ -n "$_ljap_value" ]; then
    JACKETT_ADMIN_PASS="$_ljap_value"
    [ -n "${JACKETT_ADMIN_PASS_OLD:-}" ] || JACKETT_ADMIN_PASS_OLD="$_ljap_value"
    export JACKETT_ADMIN_PASSWORD="$_ljap_value"
  elif [ "$JACKETT_ADMIN_MODE" = "none" ]; then
    JACKETT_ADMIN_PASS=""
    export JACKETT_ADMIN_PASSWORD=""
  fi
}

# Push the generated password into Jackett through its own API, so Jackett
# hashes it exactly the way its login expects.  JACKETT_ADMIN_PASS_OLD is the
# password Jackett currently has (empty on a fresh install).
configure_jackett_admin_password() {
  _cjap_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  if [ -z "${JACKETT_ADMIN_MODE:-}" ] && [ -z "${JACKETT_ADMIN_PASS:-}" ]; then
    load_jackett_admin_password "$_cjap_root"
  fi
  if [ "$JACKETT_ADMIN_MODE" != "none" ] && [ -z "${JACKETT_ADMIN_PASS:-}" ]; then
    return 0
  fi

  _cjap_tool="$_cjap_root/scripts/indexer_tool.py"
  if [ ! -f "$_cjap_tool" ]; then
    warn2 "Скрипт indexer_tool.py не найден; пароль Jackett не задан." \
      "indexer_tool.py was not found; the Jackett password was not set."
    return 1
  fi
  _cjap_port=$(env_get "$_cjap_root/.env" JACKETT_PORT 2>/dev/null || true)
  [ -n "$_cjap_port" ] || _cjap_port="${JACKETT_PORT:-9117}"
  jackett_ensure_running "$_cjap_root" || return 1

  if [ -n "${JACKETT_ADMIN_PASS_OLD:-}" ]; then
    export JACKETT_ADMIN_PASSWORD="$JACKETT_ADMIN_PASS_OLD"
  else
    unset JACKETT_ADMIN_PASSWORD 2>/dev/null || true
  fi

  if [ "$JACKETT_ADMIN_MODE" = "none" ]; then
    _cjap_rc=0
    printf '\n' | python3 "$_cjap_tool" --url "http://127.0.0.1:$_cjap_port" \
      --media-root "$_cjap_root" clear-admin-password >/dev/null 2>&1 || _cjap_rc=$?
    export JACKETT_ADMIN_PASSWORD=""
    if [ "$_cjap_rc" != "0" ]; then
      warn2 "Не удалось убрать пароль администратора Jackett. Если пароль был задан вручную, сбросьте его в веб-интерфейсе Jackett или в $_cjap_root/jackett/config/Jackett/ServerConfig.json." \
        "Could not remove the Jackett admin password. If one was set by hand, reset it in the Jackett web UI or in $_cjap_root/jackett/config/Jackett/ServerConfig.json."
      return 1
    fi
    JACKETT_ADMIN_PASS=""
    JACKETT_ADMIN_PASS_OLD=""
    ok_line "Пароль администратора Jackett не задан" "Jackett has no admin password"
    return 0
  fi

  _cjap_rc=0
  printf '%s\n' "$JACKETT_ADMIN_PASS" | \
    python3 "$_cjap_tool" --url "http://127.0.0.1:$_cjap_port" \
      --media-root "$_cjap_root" set-admin-password >/dev/null 2>&1 || _cjap_rc=$?
  # Whatever happened, later calls (indexer picker, web wait) must use the
  # password the operator is told about.
  export JACKETT_ADMIN_PASSWORD="$JACKETT_ADMIN_PASS"
  if [ "$_cjap_rc" != "0" ]; then
    warn2 "Не удалось задать пароль администратора Jackett. Если пароль уже был задан вручную, сбросьте его в веб-интерфейсе Jackett или в $_cjap_root/jackett/config/Jackett/ServerConfig.json." \
      "Could not set the Jackett admin password. If one was already set by hand, reset it in the Jackett web UI or in $_cjap_root/jackett/config/Jackett/ServerConfig.json."
    return 1
  fi
  JACKETT_ADMIN_PASS_OLD="$JACKETT_ADMIN_PASS"
  ok_line "Пароль администратора Jackett задан" "Jackett admin password is set"
  return 0
}

# Human-readable credentials file in the install root plus copies in the SSH
# user's home (the person who ran sudo) and /root.
write_credentials_file() {
  _wcf_root=${ROOT:-$DEFAULT_ROOT}
  _wcf_file="$_wcf_root/secrets/credentials.txt"
  mkdir -p "$_wcf_root/secrets"
  {
    printf 'Lampa media stack credentials\n'
    printf 'Generated: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || date)"
    printf 'Install root: %s\n\n' "$_wcf_root"
    printf 'Lampa:        %s\n' "$(host_url "$LAMPA_PORT")"
    printf 'Jackett:      %s\n' "$(host_url "$JACKETT_PORT")"
    if [ -n "${JACKETT_ADMIN_PASS:-}" ]; then
      printf '  admin password: %s\n' "$JACKETT_ADMIN_PASS"
    elif [ "${JACKETT_ADMIN_MODE:-}" = "none" ]; then
      printf '  admin password: not set (login without a password)\n'
    else
      printf '  admin password: —\n'
    fi
    printf 'qBittorrent:  %s\n' "$(host_url "$QBITTORRENT_PORT")"
    printf '  username: %s\n' "$QBT_USER"
    printf '  password: %s\n' "$QBT_PASS"
    printf 'TorrServer:   %s\n' "$(host_url "$TORRSERVER_PORT")"
    printf 'media-api:    %s\n' "$(host_url "$MEDIA_API_PORT")"
    printf 'Download PIN: %s\n' "$DOWNLOAD_PIN"
  } >"$_wcf_file"
  chmod 600 "$_wcf_file"

  CREDENTIALS_FILES="$_wcf_file"
  _wcf_home=""
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    _wcf_home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)
  fi
  for _wcf_dir in /root "$_wcf_home"; do
    [ -n "$_wcf_dir" ] && [ -d "$_wcf_dir" ] || continue
    _wcf_dst="$_wcf_dir/media-credentials.txt"
    [ "$_wcf_dst" = "$_wcf_file" ] && continue
    if cp -f "$_wcf_file" "$_wcf_dst" 2>/dev/null; then
      chmod 600 "$_wcf_dst" 2>/dev/null || true
      case " $CREDENTIALS_FILES " in
        *" $_wcf_dst "*) ;;
        *) CREDENTIALS_FILES="$CREDENTIALS_FILES $_wcf_dst" ;;
      esac
    fi
  done
  return 0
}

write_qbt_config() {
  _conf="$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf"
  mkdir -p "$(dirname "$_conf")"
  backup_file "$_conf"
  _domains=${QBT_SERVER_DOMAINS:-localhost,127.0.0.1,$LAN_IP}
  _wqc_ext=$(external_domains_csv 2>/dev/null || true)
  [ -n "$_wqc_ext" ] && _domains="$_domains,$_wqc_ext"
  python3 - "$_conf" "$QBT_USER" "$QBT_PASS" "$_domains" "$QBT_CSRF" "$QBT_HOST_HEADER_VALIDATION" <<'PY'
import base64
import hashlib
import os
import sys

path, user, password, domains, csrf, host_header = sys.argv[1:7]


def flag(value):
    return "true" if str(value).strip().lower() in ("1", "true", "yes", "on") else "false"
salt = os.urandom(16)
key = hashlib.pbkdf2_hmac("sha512", password.encode("utf-8"), salt, 100000)
value = "@ByteArray(%s:%s)" % (
    base64.b64encode(salt).decode("ascii"),
    base64.b64encode(key).decode("ascii"),
)

lines = []
if os.path.exists(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        lines = handle.read().splitlines()

out = []
section = None
seen_webui = False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        section = stripped[1:-1]
        if section == "WebUI":
            seen_webui = True
        out.append(line)
        continue
    if section == "WebUI":
        key_name = stripped.split("=", 1)[0]
        if key_name in (
            "Username",
            "Password_PBKDF2",
            "LocalHostAuth",
            "HostHeaderValidation",
            "CSRFProtection",
            "Address",
            "ServerDomains",
            "AuthSubnetWhitelistEnabled",
            "AuthSubnetWhitelist",
        ):
            continue
    out.append(line)

if not seen_webui:
    out.append("[WebUI]")
out.extend([
    "Username=%s" % user,
    'Password_PBKDF2="%s"' % value,
    "LocalHostAuth=false",
    "HostHeaderValidation=%s" % flag(host_header),
    "CSRFProtection=%s" % flag(csrf),
    "Address=*",
    "ServerDomains=%s" % domains,
])

text = "\n".join(out) + "\n"
if "[LegalNotice]" not in text:
    text = "[LegalNotice]\nAccepted=true\n\n" + text
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
os.chmod(path, 0o600)
PY
  chown 1000:1000 "$_conf" 2>/dev/null || true
}

write_media_api_env() {
  _envfile="/etc/default/media-api"
  backup_file "$_envfile"
  cat >"$_envfile" <<EOF
MEDIA_ROOT="$ROOT"
MEDIA_API_PORT="$MEDIA_API_PORT"
QBT_BASE="http://127.0.0.1:$QBITTORRENT_PORT"
JACKETT_BASE="http://127.0.0.1:$JACKETT_PORT"
JACKETT_PUBLIC="http://$LAN_IP:$JACKETT_PORT"
TORRSERVER_BASE="http://127.0.0.1:$TORRSERVER_PORT"

MOVIES_DIR="$MOVIES_DIR"
SERIES_DIR="$SERIES_DIR"
MUSIC_DIR="$MUSIC_DIR"
INCOMING_DIR="$INCOMING_DIR"

TORZNAB_TIMEOUT="${TORZNAB_TIMEOUT:-9}"
TORZNAB_WORKERS="${TORZNAB_WORKERS:-6}"
TORZNAB_EARLY_GRACE="${TORZNAB_EARLY_GRACE:-0.9}"
INDEXER_CACHE_TTL="${INDEXER_CACHE_TTL:-180}"
INDEXER_ALLOWLIST="$INDEXER_ALLOWLIST"
INDEXER_PRIORITY="$INDEXER_PRIORITY"
META_SEARCH_BASE="$META_SEARCH_BASE"
META_SEARCH_NAME="$META_SEARCH_NAME"
META_SEARCH_TIMEOUT="${META_SEARCH_TIMEOUT:-5}"
META_SEARCH_CACHE_TTL="${META_SEARCH_CACHE_TTL:-300}"
TMDB_API_KEY="${TMDB_API_KEY:-}"
OFFLINE_QUERY_CACHE_TTL="${OFFLINE_QUERY_CACHE_TTL:-86400}"
EOF
  if [ -n "${MEDIA_API_PROXY:-}" ]; then
    cat >>"$_envfile" <<EOF
HTTP_PROXY="$MEDIA_API_PROXY"
HTTPS_PROXY="$MEDIA_API_PROXY"
ALL_PROXY="$MEDIA_API_PROXY"
NO_PROXY="127.0.0.1,localhost,$LAN_IP"
EOF
  fi
  chmod 600 "$_envfile"
}

write_systemd_units() {
  if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /etc/systemd/system ]; then
    return 0
  fi
  sed "s|/opt/media|$ROOT|g" "$SRC/media-api.service" >/etc/systemd/system/media-api.service
  sed "s|/opt/media|$ROOT|g" "$SRC/media-indexer-warm.service" >/etc/systemd/system/media-indexer-warm.service
  sed "s|/opt/media|$ROOT|g" "$SRC/media-indexer-warm.timer" >/etc/systemd/system/media-indexer-warm.timer

  # Remove warm units from earlier releases; the new unit is kept.
  for _unit in /etc/systemd/system/media-*warm*.service /etc/systemd/system/media-*warm*.timer; do
    [ -f "$_unit" ] || continue
    case "$_unit" in
      *media-indexer-warm*) continue ;;
    esac
    systemctl disable --now "$(basename "$_unit")" >/dev/null 2>&1 || true
    rm -f "$_unit"
  done

  systemctl daemon-reload >/dev/null 2>&1 || true
}

# Start media-api and wait for /health.  A fresh install must leave the API
# answering even with zero indexers.  When the unit does not come up, print
# the systemd state and the recent journal instead of failing silently.
start_media_api() {
  if ! command -v systemctl >/dev/null 2>&1; then
    return 0
  fi
  if [ ! -f /etc/systemd/system/media-api.service ]; then
    return 0
  fi

  _sa_port=${MEDIA_API_PORT:-8099}
  systemctl enable media-api.service >/dev/null 2>&1 || true
  systemctl start media-api.service >/dev/null 2>&1 || true

  _sa_try=0
  while [ "$_sa_try" -lt 20 ]; do
    if curl -fsS --max-time 2 "http://127.0.0.1:$_sa_port/healthz" >/dev/null 2>&1 || \
       curl -fsS --max-time 2 "http://127.0.0.1:$_sa_port/player" >/dev/null 2>&1; then
      systemctl enable --now media-indexer-warm.timer >/dev/null 2>&1 || true
      return 0
    fi
    # The first start can race with docker or a stale port.  Retry twice
    # before giving up and printing the diagnostics.
    if [ "$_sa_try" -eq 5 ] || [ "$_sa_try" -eq 12 ]; then
      systemctl restart media-api.service >/dev/null 2>&1 || true
    fi
    _sa_try=$((_sa_try + 1))
    sleep 1
  done

  warn2 "media-api не отвечает на /health. Диагностика:" \
    "media-api does not answer /health. Diagnostics:"
  systemctl --no-pager --full status media-api.service 2>&1 | sed 's/^/    /' || true
  journalctl -u media-api.service -n 30 --no-pager 2>&1 | sed 's/^/    /' || true
  lprintf '    Проверьте вручную: systemctl status media-api; journalctl -u media-api -n 50; curl -s http://127.0.0.1:%s/health\n' \
    '    Check manually: systemctl status media-api; journalctl -u media-api -n 50; curl -s http://127.0.0.1:%s/health\n' \
    "$_sa_port"
  return 1
}

write_jackett_config() {
  _conf="$ROOT/jackett/config/Jackett/ServerConfig.json"
  [ -f "$_conf" ] || return 1
  backup_file "$_conf"
  python3 - "$_conf" "$GATEWAY_ENABLED" <<'PY'
import json
import os
import sys

path, enabled = sys.argv[1:3]
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)

data["FlareSolverrUrl"] = "http://flaresolverr:8191"
data["FlareSolverrMaxTimeout"] = 120000

if enabled != "1":
    data["ProxyType"] = -1
    data["ProxyUrl"] = None
    data["ProxyPort"] = None
    data["ProxyUsername"] = None
    data["ProxyPassword"] = None
    data["ProxyIsAnonymous"] = True
else:
    # Jackett has one global proxy.  Point it at the local dispatcher, which
    # sends only the selected indexer hosts through the real upstream.
    data["ProxyType"] = 0  # Http
    data["ProxyUrl"] = "gateway-proxy"
    data["ProxyPort"] = 8123
    data["ProxyUsername"] = None
    data["ProxyPassword"] = None
    data["ProxyIsAnonymous"] = True

with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, ensure_ascii=False)
    handle.write("\n")
os.chmod(path, 0o600)
PY
  chown 1000:1000 "$_conf" 2>/dev/null || true
}

# --------------------------------------------------------------------------
# Docker stack
# --------------------------------------------------------------------------

compose_up() {
  cd "$ROOT"
  _profiles=""
  [ "$INSTALL_JELLYFIN" = "1" ] && _profiles="$_profiles --profile jellyfin"
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    _profiles="$_profiles --profile gateway"
  else
    # Drop a dispatcher left over from a previous run.
    $COMPOSE --profile gateway rm -sf gateway-proxy >/dev/null 2>&1 || true
  fi
  spin "$(pick 'Собираю и запускаю контейнеры...' 'Building and starting containers...')" \
    $COMPOSE $_profiles up -d --build
}

compose_restart() {
  cd "$ROOT"
  spin "$(pick 'Перезапускаю сервисы...' 'Restarting services...')" \
    $COMPOSE restart "$@" || true
}

# Apply configuration without rebuilding images.  Used by the settings-only
# mode, where only env files and service configs change.
compose_apply() {
  cd "$ROOT"
  _profiles=""
  [ "$INSTALL_JELLYFIN" = "1" ] && _profiles="$_profiles --profile jellyfin"
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    _profiles="$_profiles --profile gateway"
  else
    $COMPOSE --profile gateway rm -sf gateway-proxy >/dev/null 2>&1 || true
  fi
  spin "$(pick 'Применяю настройки...' 'Applying the settings...')" \
    $COMPOSE $_profiles up -d
}

rebuild_torrserver() {
  cd "$ROOT" && $COMPOSE build torrserver && $COMPOSE up -d torrserver
}

# Point TorrServer's own search at media-api's aggregate Torznab feed.  Lampa
# searches media-api directly, but TorrServer's web UI and its mobile clients
# use TorrServer's Torznab client.  Keeping both on the same feed means
# indexers only have to be added in Jackett.  Existing user entries are kept
# and the settings are only written when something is missing.
configure_torrserver_torznab() {
  _ts_base="http://127.0.0.1:${TORRSERVER_PORT:-8090}"
  _ts_host="http://${LAN_IP}:${MEDIA_API_PORT}/torznab/api"
  _ts_tries=0
  while [ "$_ts_tries" -lt 30 ]; do
    curl -fsS --max-time 2 "$_ts_base/echo" >/dev/null 2>&1 && break
    _ts_tries=$((_ts_tries + 1))
    sleep 1
  done
  [ "$_ts_tries" -lt 30 ] || return 0

  _ts_out=$(python3 - "$_ts_base" "$_ts_host" "$MEDIA_API_PORT" <<'PY' 2>&1
import json
import sys
import urllib.parse
import urllib.request

base, host, api_port = sys.argv[1], sys.argv[2], sys.argv[3]


def post(payload):
    data = json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(base + "/settings", data=data, headers={
        "Content-Type": "application/json",
    })
    with urllib.request.urlopen(request, timeout=15) as response:
        body = response.read().decode("utf-8", "replace")
    return json.loads(body) if body.strip() else None


try:
    sets = post({"action": "get"})
except Exception as exc:
    print("settings are not readable (%s)" % str(exc)[:120])
    raise SystemExit(0)
if not isinstance(sets, dict):
    print("settings are not readable")
    raise SystemExit(0)


def ours(entry):
    try:
        parsed = urllib.parse.urlparse(str(entry.get("Host") or ""))
        port = parsed.port
    except ValueError:
        return False
    return parsed.path.rstrip("/") == "/torznab/api" and str(port or "") == api_port


urls = [u for u in (sets.get("TorznabUrls") or []) if isinstance(u, dict)]
if sets.get("EnableTorznabSearch") and any(ours(u) for u in urls):
    raise SystemExit(0)

keep = [u for u in urls if not ours(u)]
keep.append({
    "Host": host,
    "Key": "media",
    "Name": "Media",
    "Categories": "",
    "CatType": "default",
})
sets["EnableTorznabSearch"] = True
sets["TorznabUrls"] = keep
try:
    post({"action": "set", "sets": sets})
except Exception as exc:
    print("settings could not be written (%s)" % str(exc)[:120])
PY
) || true
  [ -n "$_ts_out" ] && warn2 "TorrServer: $_ts_out" "TorrServer: $_ts_out"
  return 0
}

# Point qBittorrent at the gateway dispatcher when the kill switch is on.
# Disabling DHT/PEX/LSD/UPnP keeps connection setup on TCP so it can actually
# be proxied; if the gateway is down, the connection fails closed instead of
# leaking the real address.  Turning the switch off removes our proxy again.
configure_qbt_proxy() {
  _qbt_kill="${1:-$GATEWAY_KILL_SWITCH}"
  _qbt_base="http://127.0.0.1:${QBITTORRENT_PORT:-8080}"
  _qbt_tries=0
  while [ "$_qbt_tries" -lt 20 ]; do
    curl -fsS --max-time 2 "$_qbt_base/api/v2/app/version" >/dev/null 2>&1 && break
    _qbt_tries=$((_qbt_tries + 1))
    sleep 1
  done
  python3 - "$_qbt_base" "$QBT_USER" "$QBT_PASS" "$_qbt_kill" "$ROOT" <<'PY'
import http.cookiejar
import json
import os
import sys
import urllib.parse
import urllib.request
from pathlib import Path

base, user, password, kill, root = sys.argv[1:6]
kill = str(kill).strip().lower() in ("1", "true", "yes", "on")
backup_path = Path(root) / "secrets" / "qbt-proxy-backup.json"
# Preferences the kill switch changes: snapshot them before the first change
# and restore them when the switch is turned off again.
BACKUP_KEYS = (
    "proxy_type", "proxy_ip", "proxy_port", "proxy_auth_enabled",
    "proxy_username", "proxy_password", "proxy_peer_connections",
    "proxy_bittorrent", "proxy_misc", "proxy_rss",
    "proxy_hostname_lookup", "dht", "pex", "lsd", "upnp",
)
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))


def call(path, data=None, headers=None):
    request = urllib.request.Request(base + path, data=data, headers=headers or {})
    return opener.open(request, timeout=15).read()


try:
    body = urllib.parse.urlencode({"username": user, "password": password}).encode()
    answer = call("/api/v2/auth/login", body, {
        "Content-Type": "application/x-www-form-urlencoded",
        "Referer": base,
    })
    if b"Fails." in answer:
        print("login failed")
        raise SystemExit(0)
    prefs = json.loads(call("/api/v2/app/preferences").decode("utf-8"))
    current_ip = str(prefs.get("proxy_ip") or "")
    if kill:
        if current_ip != "gateway-proxy":
            snapshot = {key: prefs[key] for key in BACKUP_KEYS if key in prefs}
            backup_path.parent.mkdir(parents=True, exist_ok=True)
            backup_path.write_text(
                json.dumps(snapshot, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            try:
                os.chmod(backup_path, 0o600)
            except OSError:
                pass
        wanted = {
            "proxy_type": "HTTP",
            "proxy_ip": "gateway-proxy",
            "proxy_port": 8123,
            "proxy_auth_enabled": False,
            "proxy_peer_connections": True,
            "proxy_bittorrent": True,
            "proxy_misc": True,
            "proxy_rss": True,
            "proxy_hostname_lookup": True,
            "dht": False,
            "pex": False,
            "lsd": False,
            "upnp": False,
        }
    elif current_ip == "gateway-proxy":
        wanted = None
        if backup_path.exists():
            try:
                saved = json.loads(backup_path.read_text(encoding="utf-8"))
                if isinstance(saved, dict) and saved:
                    wanted = {key: saved[key] for key in BACKUP_KEYS if key in saved}
            except (OSError, ValueError):
                wanted = None
        if not wanted:
            wanted = {
                "proxy_type": "None",
                "proxy_peer_connections": False,
                "dht": True,
                "pex": True,
                "lsd": True,
                "upnp": True,
            }
        if str(wanted.get("proxy_ip") or "") == "gateway-proxy":
            wanted["proxy_type"] = "None"
            wanted.pop("proxy_ip", None)
            wanted.pop("proxy_port", None)
    else:
        raise SystemExit(0)
    data = urllib.parse.urlencode({"json": json.dumps(wanted)}).encode()
    call("/api/v2/app/setPreferences", data, {
        "Content-Type": "application/x-www-form-urlencoded",
        "Referer": base,
    })
    if not kill and backup_path.exists():
        try:
            backup_path.unlink()
        except OSError:
            pass
    print("kill switch on" if kill else "gateway proxy removed")
except Exception as exc:
    print("qBittorrent proxy was not changed (%s)" % str(exc)[:120])
PY
  return 0
}

# In L3 mode the route already covers qBittorrent; only remove a leftover
# dispatcher proxy.  Otherwise keep the proxy kill switch behaviour.
apply_qbt_proxy() {
  if [ "${KILLSWITCH_ROUTE:-0}" = "1" ]; then
    configure_qbt_proxy 0
  else
    configure_qbt_proxy
  fi
}
# Recreate the dispatcher so it picks up a rewritten gateway.env.
compose_reload_gateway() {
  [ "$GATEWAY_ENABLED" = "1" ] || return 0
  cd "$ROOT"
  $COMPOSE --profile gateway up -d --no-deps gateway-proxy >/dev/null 2>&1 || \
    $COMPOSE --profile gateway up -d gateway-proxy >/dev/null 2>&1 || true
}

_WAIT_DOTS=0
wait_dot() {
  if [ "$USE_COLOR" = "1" ] && [ -n "$TTY" ]; then
    printf '%s·%s' "$C_DIM" "$C_RESET" >&2
    _WAIT_DOTS=1
  fi
}

wait_dot_end() {
  if [ "$_WAIT_DOTS" = "1" ]; then
    printf '\n' >&2
    _WAIT_DOTS=0
  fi
}

wait_for_file() {
  _file=$1
  _name=$2
  _tries=${3:-90}
  _i=0
  while [ "$_i" -lt "$_tries" ]; do
    [ -f "$_file" ] && { wait_dot_end; return 0; }
    _i=$((_i + 1))
    wait_dot
    sleep 1
  done
  wait_dot_end
  warn2 "$_name не создал конфигурацию: $_file" "$_name did not create its configuration: $_file"
  return 1
}

wait_for_http() {
  _url=$1
  _name=$2
  _tries=${3:-90}
  _i=0
  while [ "$_i" -lt "$_tries" ]; do
    _code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$_url" 2>/dev/null || true)
    case "$_code" in
      200|204|301|302|401|403) wait_dot_end; return 0 ;;
    esac
    _i=$((_i + 1))
    wait_dot
    sleep 1
  done
  wait_dot_end
  warn2 "$_name не отвечает: $_url" "$_name is not responding: $_url"
  return 1
}

jackett_responds() {
  _jr_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
    "http://127.0.0.1:$1/UI/Login" 2>/dev/null || true)
  case "$_jr_code" in
    200|204|301|302|401|403) return 0 ;;
  esac
  return 1
}

# Make sure Jackett answers before the installer asks for indexers.  When it
# does not, show what Docker knows about the container, try to start it again
# and, if it still fails, print the recent logs instead of a dead-end message.
jackett_ensure_running() {
  _jr_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  _jr_port=${JACKETT_PORT:-9117}
  if [ -f "$_jr_root/.env" ]; then
    _jr_env_port=$(env_get "$_jr_root/.env" JACKETT_PORT 2>/dev/null || true)
    [ -n "$_jr_env_port" ] && _jr_port=$_jr_env_port
  fi

  if jackett_responds "$_jr_port"; then
    return 0
  fi

  lprintf '\n  Jackett не отвечает — проверяю контейнер и пробую запустить его снова.\n' \
    '\n  Jackett is not responding - checking the container and trying to start it again.\n'

  _jr_cid=""
  if command -v docker >/dev/null 2>&1; then
    _jr_cid=$(docker ps -aq --filter "name=jackett" 2>/dev/null | head -n 1)
    if [ -n "$_jr_cid" ]; then
      docker ps -a --filter "id=$_jr_cid" \
        --format '  Контейнер: {{.Names}}  {{.Status}}  {{.Image}}' 2>/dev/null || true
    else
      lprintf '  Контейнер jackett ещё не создан.\n' '  The jackett container does not exist yet.\n'
    fi
  fi

  [ -n "$COMPOSE" ] || compose_set || true
  if [ -n "$COMPOSE" ]; then
    lprintf '  Запускаю: %s up -d jackett\n' '  Running: %s up -d jackett\n' "$COMPOSE"
    ( cd "$_jr_root" && $COMPOSE up -d jackett ) >/dev/null 2>&1 || true
    _jr_i=0
    while [ "$_jr_i" -lt 180 ]; do
      if jackett_responds "$_jr_port"; then
        ok_line "Jackett запустился" "Jackett is running"
        return 0
      fi
      _jr_i=$((_jr_i + 1))
      wait_dot
      sleep 1
    done
    wait_dot_end
  fi

  warn2 "Jackett так и не ответил на 127.0.0.1:$_jr_port" \
    "Jackett still does not respond on 127.0.0.1:$_jr_port"
  if command -v docker >/dev/null 2>&1; then
    printf '\n  %sСостояние контейнеров:%s\n' "$C_DIM" "$C_RESET"
    docker ps -a --filter "name=jackett" \
      --format '    {{.Names}}  {{.Status}}  {{.Image}}' 2>/dev/null || true
    if [ -n "$_jr_cid" ]; then
      printf '\n  %sПоследние строки журнала Jackett:%s\n' "$C_DIM" "$C_RESET"
      docker logs --tail 40 "$_jr_cid" 2>&1 | sed 's/^/    /' || true
    fi
  fi
  lprintf '\n  Что можно сделать:\n' '\n  What you can try:\n'
  lprintf '    1. Посмотрите журнал выше: чаще всего это занятый порт или права на %s/jackett.\n' \
    '    1. Read the log above: usually it is a busy port or permissions on %s/jackett.\n' "$_jr_root"
  lprintf '    2. Запустите стек вручную: cd %s && %s up -d\n' \
    '    2. Start the stack manually: cd %s && %s up -d\n' "$_jr_root" "${COMPOSE:-docker compose}"
  lprintf '    3. Затем повторите: пункт 4 главного меню.\n' \
    '    3. Then retry: menu option 4.\n'
  printf '\n'
  return 1
}

# Jackett is restarted after an indexer config change.  Wait for its port to
# come back before the health check, otherwise a normal restart is reported as
# a broken service.  If it stays down, fall back to the full diagnostics.
ensure_jackett_ready() {
  _ejr_port=${JACKETT_PORT:-9117}
  if jackett_responds "$_ejr_port"; then
    return 0
  fi
  lprintf '  Жду Jackett после перезапуска...\n' '  Waiting for Jackett after the restart...\n'
  _ejr_i=0
  while [ "$_ejr_i" -lt 60 ]; do
    if jackett_responds "$_ejr_port"; then
      ok_line "Jackett снова отвечает" "Jackett is responding again"
      return 0
    fi
    _ejr_i=$((_ejr_i + 1))
    sleep 1
  done
  jackett_ensure_running "${ROOT:-$DEFAULT_ROOT}" || true
  return 0
}

# --------------------------------------------------------------------------
# Indexers
# --------------------------------------------------------------------------

indexer_dir() {
  printf '%s/jackett/config/Jackett/Indexers\n' "${1:-$ROOT}"
}

list_indexers() {
  _dir=$(indexer_dir "${1:-$ROOT}")
  [ -d "$_dir" ] || return 0
  for _file in "$_dir"/*.json; do
    [ -f "$_file" ] || continue
    _name=$(basename "$_file" .json)
    case "$_name" in
      *.bak|*.disabled) continue ;;
    esac
    printf '%s\n' "$_name"
  done | sort
}

# Jackett's Cardigann defaults transliterate Cyrillic titles unless an indexer
# explicitly disables "Strip Russian Letters".  Rewrite the option in every
# configured indexer so search results stay readable.  Returns the number of
# changed files in INDEXER_CONFIGS_CHANGED; the caller restarts Jackett.
INDEXER_CONFIGS_CHANGED=0
normalize_indexer_configs() {
  INDEXER_CONFIGS_CHANGED=0
  _nic_dir=$(indexer_dir "${1:-$ROOT}")
  [ -d "$_nic_dir" ] || return 0

  _nic_count=$(python3 - "$_nic_dir" <<'PY' 2>/dev/null || printf '0'
import json
import os
import sys

directory = sys.argv[1]
changed = 0
for name in sorted(os.listdir(directory)):
    if not name.endswith(".json"):
        continue
    if name.endswith(".bak") or name.endswith(".disabled"):
        continue
    path = os.path.join(directory, name)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except Exception:
        continue
    if not isinstance(data, list):
        continue

    touched = False
    for item in data:
        if not isinstance(item, dict) or item.get("id") != "striprussianletters":
            continue
        value = item.get("value")
        if value is False or str(value).strip().lower() in ("false", "0", "no", "off"):
            continue
        item["value"] = False
        touched = True

    if not touched:
        continue

    stat = os.stat(path)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    try:
        os.chown(tmp, stat.st_uid, stat.st_gid)
    except OSError:
        pass
    os.chmod(tmp, stat.st_mode & 0o777)
    os.replace(tmp, path)
    changed += 1
print(changed)
PY
)
  case "$_nic_count" in
    ''|*[!0-9]*) _nic_count=0 ;;
  esac
  INDEXER_CONFIGS_CHANGED=$_nic_count
  if [ "$_nic_count" -gt 0 ]; then
    ok_line "Кириллица включена в $_nic_count индексах" \
      "Cyrillic titles enabled in $_nic_count indexer(s)"
  fi
  return 0
}

# Restart Jackett only when normalize_indexer_configs rewrote something.  The
# menu shortcuts do not always run check_prerequisites, so make sure Compose is
# available first.
restart_jackett_after_normalize() {
  [ "$INDEXER_CONFIGS_CHANGED" = "0" ] && return 0
  [ -f "${ROOT:-$DEFAULT_ROOT}/docker-compose.yml" ] || return 0
  [ -n "$COMPOSE" ] || compose_set || return 0
  compose_restart jackett
}

# Normalise a user-supplied list: one ID per line or comma-separated, with
# optional # comments.  Unknown characters are dropped so a malformed line
# cannot inject shell syntax into the installer.
normalize_indexer_list() {
  tr ',' '\n' | tr -d '\r' | sed 's/#.*//' \
    | awk 'NF { print $1 }' \
    | grep -E '^[A-Za-z0-9][A-Za-z0-9._-]*$' \
    | awk '!seen[$0]++'
}

indexer_list_source() {
  if [ -n "$INDEXERS_INLINE" ]; then
    pick 'переменная окружения' 'environment variable'
    return 0
  fi
  _src_file="$INDEXERS_FILE"
  [ -n "$_src_file" ] || _src_file="$ROOT/secrets/indexers.txt"
  if [ -f "$_src_file" ]; then
    printf '%s %s' "$(pick 'файл' 'file')" "$_src_file"
    return 0
  fi
  if [ -n "$INDEXERS_URL" ]; then
    printf '%s' 'URL'
    return 0
  fi
  return 1
}

# Print the operator-supplied list, if one is configured.  Priority:
# LAMPA_INDEXERS -> LAMPA_INDEXERS_FILE (or $ROOT/secrets/indexers.txt) ->
# LAMPA_INDEXERS_URL.
provided_indexer_list() {
  if [ -n "$INDEXERS_INLINE" ]; then
    printf '%s\n' "$INDEXERS_INLINE" | normalize_indexer_list
    return 0
  fi
  _src_file="$INDEXERS_FILE"
  [ -n "$_src_file" ] || _src_file="$ROOT/secrets/indexers.txt"
  if [ -f "$_src_file" ]; then
    _normalized=$(normalize_indexer_list <"$_src_file")
    if [ -n "$_normalized" ]; then
      printf '%s\n' "$_normalized"
      return 0
    fi
    warn2 "Файл списка индексов пуст: $_src_file" "The indexer list file is empty: $_src_file"
    return 1
  fi
  if [ -n "$INDEXERS_URL" ]; then
    _tmp=$(mktemp "${TMPDIR:-/tmp}/lampa-indexers.XXXXXX" 2>/dev/null || printf '%s' "/tmp/lampa-indexers.$$")
    if curl -fsSL --max-time 20 "$INDEXERS_URL" -o "$_tmp" 2>/dev/null; then
      _normalized=$(normalize_indexer_list <"$_tmp")
      rm -f "$_tmp" 2>/dev/null || true
      if [ -n "$_normalized" ]; then
        printf '%s\n' "$_normalized"
        return 0
      fi
      warn2 "Список индексов пуст или в неверном формате" "The indexer list is empty or malformed"
      return 1
    fi
    rm -f "$_tmp" 2>/dev/null || true
    warn2 "Не удалось загрузить список индексов" "Could not download the indexer list"
  fi
  return 1
}

# Use the operator-supplied list as the allowlist.  Returns 0 when applied,
# 1 when no list is configured and 2 when the user declines it.
apply_provided_indexers() {
  _provided=$(provided_indexer_list) || return 1
  [ -n "$_provided" ] || return 1
  _provided_csv=$(printf '%s\n' "$_provided" | paste -sd, -)

  _available=$(list_indexers)
  _matched=""
  _missing=""
  _count=0
  for _id in $_provided; do
    _count=$((_count + 1))
    if [ -n "$_available" ] && printf '%s\n' "$_available" | grep -qxF "$_id"; then
      _matched="${_matched}${_matched:+,}$_id"
    else
      _missing="${_missing}${_missing:+,}$_id"
    fi
  done

  section "Список индексов" "Indexer list"
  kv2 "Источник:" "Source:" "$(indexer_list_source)"
  kv2 "Получено:" "Received:" "$_count"
  if [ -n "$_matched" ]; then
    kv2 "Есть в Jackett:" "Present in Jackett:" "$_matched"
  fi
  if [ -n "$_missing" ]; then
    kv2 "Нет в Jackett:" "Missing from Jackett:" "$_missing"
    warn2 "Добавьте отсутствующие индексы в Jackett, иначе они будут пропущены" \
      "Add the missing indexers to Jackett or they will be skipped"
  fi

  INDEXER_ALLOWLIST=$_provided_csv
  INDEXER_PRIORITY=$_provided_csv
  printf '  %s%s%s\n' "$C_DIM" \
    "$(pick 'Используйте только те индексы, которые вам разрешено использовать.' 'Use only indexers you are allowed to use.')" \
    "$C_RESET"
  printf '\n'
  if confirm2 "Использовать этот список?" "Use this list?" "y"; then
    return 0
  fi
  return 2
}


# Open Jackett's live catalogue from the installer.  The tool prints the
# tracker list with numbers and explanations, asks for logins/passkeys only
# where they are needed, and writes nothing to this repository.
browse_indexers_now() {
  _tool="$ROOT/scripts/indexer_tool.py"
  [ -f "$_tool" ] || return 1
  load_jackett_admin_password "$ROOT"
  export JACKETT_ADMIN_PASSWORD="${JACKETT_ADMIN_PASS:-}"
  jackett_ensure_running "$ROOT" || return 1
  if [ -n "$TTY" ]; then
    # The installer may itself run from a pipe (curl | sh); the picker needs
    # a real terminal for its numbered prompt.
    python3 "$_tool" --url "http://127.0.0.1:$JACKETT_PORT" --media-root "$ROOT" browse <"$TTY" >"$TTY" 2>&1
  else
    python3 "$_tool" --url "http://127.0.0.1:$JACKETT_PORT" --media-root "$ROOT" browse
  fi
}

# Public Jackett dashboard URL for the operator's phone or laptop.
jackett_web_url() {
  _jwu_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  _jwu_port=${JACKETT_PORT:-9117}
  if [ -f "$_jwu_root/.env" ]; then
    _jwu_env_port=$(env_get "$_jwu_root/.env" JACKETT_PORT 2>/dev/null || true)
    [ -n "$_jwu_env_port" ] && _jwu_port=$_jwu_env_port
  fi
  _jwu_ip=${LAN_IP:-}
  [ -n "$_jwu_ip" ] || _jwu_ip=$(detect_ip)
  if [ "$_jwu_port" = "80" ]; then
    printf 'http://%s/UI/Dashboard\n' "$_jwu_ip"
  else
    printf 'http://%s:%s/UI/Dashboard\n' "$_jwu_ip" "$_jwu_port"
  fi
}

# Print the Jackett dashboard URL and the exact steps, wait for the operator
# to add an indexer in the browser, then report what is configured now.
jackett_web_wait() {
  _jww_root=${1:-${ROOT:-$DEFAULT_ROOT}}
  _jww_url=$(jackett_web_url "$_jww_root")
  _jww_before=$(list_indexers "$_jww_root")
  [ -n "${JACKETT_ADMIN_PASS:-}" ] || load_jackett_admin_password "$_jww_root"

  printf '\n'
  lprintf '  Добавьте индекс в веб-интерфейсе Jackett:\n' \
    '  Add an indexer in the Jackett web UI:\n'
  printf '    %s%s%s\n' "$C_BOLD$C_BCYAN" "$_jww_url" "$C_RESET"
  if [ -n "${JACKETT_ADMIN_PASS:-}" ]; then
    printf '    %s%s: %s%s\n' "$C_BOLD" \
      "$(pick 'Пароль администратора Jackett' 'Jackett admin password')" \
      "$JACKETT_ADMIN_PASS" "$C_RESET"
  elif [ "${JACKETT_ADMIN_MODE:-}" = "none" ]; then
    printf '    %s%s%s\n' "$C_DIM" \
      "$(pick 'Пароль администратора Jackett не задан — вход без пароля' 'Jackett has no admin password - log in without a password')" \
      "$C_RESET"
  fi
  printf '\n'
  lprintf '  1. Откройте ссылку в браузере (можно с телефона в той же сети).\n' \
    '  1. Open the link in a browser (a phone on the same network works).\n'
  lprintf '  2. Нажмите «Add indexer», найдите нужный трекер и выберите его.\n' \
    '  2. Click "Add indexer", find the tracker and select it.\n'
  lprintf '  3. Заполните логин/пароль и капчу, если Jackett их попросит, затем нажмите «Save».\n' \
    '  3. Fill in the login/password and captcha if Jackett asks, then press Save.\n'
  printf '\n'
  ask2 "  Нажмите Enter, когда индекс добавлен (q — пропустить): " \
    "  Press Enter when the indexer is added (q to skip): " ""
  case "$ANSWER" in
    q|Q|skip|Skip|пропустить|Пропустить) return 1 ;;
  esac

  _jww_after=$(list_indexers "$_jww_root")
  if [ -z "$_jww_after" ]; then
    warn2 "Пока не видно ни одного индекса. Проверьте, что нажали «Save»." \
      "No indexers are visible yet. Check that you pressed Save."
    return 1
  fi
  if [ "$_jww_after" != "$_jww_before" ]; then
    ok_line "В Jackett появились новые индексы" "New indexers appeared in Jackett"
  else
    ok_line "В Jackett настроено индексов: $(printf '%s\n' "$_jww_after" | wc -l | tr -d ' ')" \
      "Indexers configured in Jackett: $(printf '%s\n' "$_jww_after" | wc -l | tr -d ' ')"
  fi
  return 0
}

select_indexers() {
  _current=${1-}

  # Make sure Jackett has the generated admin password before the picker logs
  # in.  On a fresh install this already ran; elsewhere it is the first time.
  configure_jackett_admin_password "${ROOT:-$DEFAULT_ROOT}" || true

  # If the operator supplied a list (env, file or URL), offer it first.  The
  # list is never part of this repository - it only lives on the operator's
  # side.
  if apply_provided_indexers; then
    return 0
  fi

  _list=$(list_indexers)
  _browsed=0
  if [ -z "$_list" ]; then
    lprintf '\n  В Jackett пока нет добавленных индексов.\n' '\n  No indexers have been added to Jackett yet.\n'
    lprintf '  Индекс — это трекер, через который ищутся раздачи.\n' '  An indexer is a tracker that provides search results.\n'
    printf '\n'
    lprintf '  Как добавить индексы:\n' '  How to add indexers:\n'
    lprintf '    1) В веб-интерфейсе Jackett — рекомендуется, особенно для приватных\n' \
      '    1) In the Jackett web UI - recommended, especially for private\n'
    lprintf '       трекеров и трекеров с капчей: открываете ссылку, добавляете сами.\n' \
      '       trackers and captcha: open the link and add them yourself.\n'
    lprintf '    2) В терминале — для простых публичных индексов без капчи.\n' \
      '    2) In the terminal - for simple public indexers without a captcha.\n'
    lprintf '    3) Пропустить и добавить позже (пункт 4 или 5 главного меню).\n' \
      '    3) Skip and add later (menu option 4 or 5).\n'
    printf '\n'
    if [ "$NONINTERACTIVE" != "1" ]; then
      tui_select "$(pick 'Как добавить индексы?' 'How to add indexers?')" \
        "$(pick 'Стрелки — выбор, Enter — подтвердить' 'Arrow keys move, Enter confirms')" "1" <<EOF || true
1|$(pick 'В веб-интерфейсе Jackett' 'In the Jackett web UI')|$(pick 'Рекомендуется для приватных трекеров и капчи' 'Recommended for private trackers and captcha')|0
2|$(pick 'В терминале' 'In the terminal')|$(pick 'Для простых публичных индексов без капчи' 'For simple public indexers without a captcha')|0
3|$(pick 'Пропустить' 'Skip')|$(pick 'Добавить позже в меню' 'Add later from the menu')|0
EOF
      case "${TUI_RESULT:-1}" in
        2|t|T|terminal|Терминал|терминал)
          _browse_rc=0
          browse_indexers_now || _browse_rc=$?
          if [ "$_browse_rc" = "3" ]; then
            lprintf '\n  Этот индекс требует браузера (капча или приватный вход).\n' \
              '\n  This indexer needs a browser (captcha or a private login).\n'
            if jackett_web_wait "$ROOT"; then
              _list=$(list_indexers)
              INDEXER_ALLOWLIST=""
              INDEXER_PRIORITY=""
              return 0
            fi
          elif [ "$_browse_rc" != "0" ]; then
            warn2 "Не удалось открыть каталог Jackett. Его можно открыть позже: пункт 4 главного меню." "Could not open the Jackett catalogue. You can do it later with menu option 4."
          fi
          _browsed=1
          sleep 1
          _list=$(list_indexers)
          ;;
        3|s|S|skip|Skip|пропустить|Пропустить)
          _list=""
          ;;
        *)
          if jackett_web_wait "$ROOT"; then
            _list=$(list_indexers)
            INDEXER_ALLOWLIST=""
            INDEXER_PRIORITY=""
            return 0
          fi
          _list=""
          ;;
      esac
    fi
    if [ -z "$_list" ]; then
      lprintf '  Индексы можно добавить позже: пункт 4 или 5 главного меню.\n' '  You can add indexers later: menu option 4 or 5.\n'
      INDEXER_ALLOWLIST=""
      INDEXER_PRIORITY=""
      return 0
    fi
    if [ "$_browsed" = "1" ]; then
      # The catalogue picker already showed the names and asked for
      # credentials.  Use every indexer just added; an empty allowlist means
      # "all configured indexers".
      INDEXER_ALLOWLIST=""
      INDEXER_PRIORITY=""
      return 0
    fi
  fi

  # Checkbox list.  An empty allowlist means "all configured indexers", so
  # nothing checked is treated as "all".
  _default=$_current
  if [ -z "$_default" ]; then
    _default=$(printf '%s\n' "$_list" | paste -sd, -)
  fi

  while :; do
    _items=""
    while IFS= read -r _id; do
      [ -n "$_id" ] || continue
      _chk=0
      case ",$_default," in
        *",$_id,"*) _chk=1 ;;
      esac
      _items="${_items}${_id}|${_id}||${_chk}
"
    done <<EOF
$_list
EOF
    _items="${_items}__add__|$(pick 'Добавить из каталога Jackett' 'Add from the Jackett catalogue')|$(pick 'Каталог с поиском и настройкой' 'Catalogue with search and setup')|0
__web__|$(pick 'Открыть веб-интерфейс Jackett' 'Open the Jackett web UI')|$(pick 'Для капчи и приватных трекеров' 'For captcha and private trackers')|0
"
    if ! tui_multi "$(pick 'Индексы Jackett' 'Jackett indexers')" \
        "$(pick 'Пробел — включить/выключить. Если ничего не отмечено — используются все.' 'Space toggles. If nothing is checked, all indexers are used.')" \
        "$_default" <<EOF
$_items
EOF
    then
      if [ -n "$_current" ]; then
        INDEXER_ALLOWLIST=$_current
        INDEXER_PRIORITY=$_current
      else
        INDEXER_ALLOWLIST=""
        INDEXER_PRIORITY=""
      fi
      return 0
    fi
    _choice=${TUI_RESULT:-}
    case ",$_choice," in
      *,__add__,*)
        _browse_rc=0
        browse_indexers_now || _browse_rc=$?
        if [ "$_browse_rc" = "3" ]; then
          lprintf '\n  Этот индекс требует браузера (капча или приватный вход).\n' \
            '\n  This indexer needs a browser (captcha or a private login).\n'
          if jackett_web_wait "$ROOT"; then
            _list=$(list_indexers)
            INDEXER_ALLOWLIST=""
            INDEXER_PRIORITY=""
            return 0
          fi
        fi
        _list=$(list_indexers)
        if [ -z "$_list" ]; then
          INDEXER_ALLOWLIST=""
          INDEXER_PRIORITY=""
          return 0
        fi
        _default=$(printf '%s\n' "$_list" | paste -sd, -)
        continue
        ;;
      *,__web__,*)
        jackett_web_wait "$ROOT" || true
        _list=$(list_indexers)
        if [ -z "$_list" ]; then
          INDEXER_ALLOWLIST=""
          INDEXER_PRIORITY=""
          return 0
        fi
        _default=$(printf '%s\n' "$_list" | paste -sd, -)
        continue
        ;;
    esac
    break
  done

  if [ -z "$_choice" ]; then
    INDEXER_ALLOWLIST=$(printf '%s\n' "$_list" | paste -sd, -)
    INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
    return 0
  fi
  INDEXER_ALLOWLIST=$(printf '%s' "$_choice" | tr -d ' ' | tr ',' '\n' | sed '/^$/d' | paste -sd, -)
  INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
}

# Add one indexer ID to media-api's allowlist.  An empty allowlist means "all
# configured indexers", so nothing needs to change in that case.  The in-memory
# variables are updated too, otherwise a later "apply" in the same installer
# run would write the old list back.
indexer_allowlist_add() {
  _idx=$1
  [ -n "$_idx" ] || return 0
  _envfile="${MEDIA_API_ENV:-/etc/default/media-api}"
  _cur=""
  if [ -f "$_envfile" ]; then
    _cur=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  fi

  if [ -z "$_cur" ] && [ -z "${INDEXER_ALLOWLIST:-}" ]; then
    return 0
  fi

  if [ -z "$_cur" ]; then
    _old_list="$INDEXER_ALLOWLIST"
    _old_prio="${INDEXER_PRIORITY:-$INDEXER_ALLOWLIST}"
    case ",$_old_list," in
      *",$_idx,"*) ;;
      *) INDEXER_ALLOWLIST="$_old_list,$_idx" ;;
    esac
    case ",$_old_prio," in
      *",$_idx,"*) ;;
      *) INDEXER_PRIORITY="$_old_prio,$_idx" ;;
    esac
    return 0
  fi

  case ",$_cur," in
    *",$_idx,"*) return 0 ;;
  esac

  _new="$_cur,$_idx"
  _prio=$(env_get "$_envfile" INDEXER_PRIORITY)
  [ -n "$_prio" ] || _prio="$_cur"
  case ",$_prio," in
    *",$_idx,"*) ;;
    *) _prio="$_prio,$_idx" ;;
  esac

  backup_file "$_envfile"
  sed -i "s|^INDEXER_ALLOWLIST=.*|INDEXER_ALLOWLIST=\"$_new\"|" "$_envfile"
  sed -i "s|^INDEXER_PRIORITY=.*|INDEXER_PRIORITY=\"$_prio\"|" "$_envfile"
  INDEXER_ALLOWLIST=$_new
  INDEXER_PRIORITY=$_prio
  if command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || true
  fi
  ok_line "Индекс $_idx добавлен в список media-api" "Indexer $_idx added to media-api's list"
}

# Add an indexer from Jackett's live Cardigann catalogue by a part of its
# name.  The tool asks Jackett for the form; this repository keeps no tracker
# names or domains.
indexer_add_menu() {
  clear_screen
  _root="$ROOT"
  [ -n "$_root" ] || _root="$DEFAULT_ROOT"
  ask2 "Корень установки [$_root]: " "Install root [$_root]: " "$_root"
  _root=$ANSWER
  [ -d "$_root" ] || { warn2 "Каталог не найден: $_root" "Directory not found: $_root"; return 0; }
  ROOT=$_root
  _tool="$_root/scripts/indexer_tool.py"
  if [ ! -f "$_tool" ]; then
    if [ -z "${SRC:-}" ]; then
      prepare_source
    fi
    if [ -n "${SRC:-}" ] && [ -f "$SRC/indexer_tool.py" ]; then
      mkdir -p "$_root/scripts"
      cp "$SRC/indexer_tool.py" "$_tool"
      [ -f "$SRC/tui.py" ] && cp "$SRC/tui.py" "$_root/scripts/tui.py"
    fi
  fi
  if [ ! -f "$_tool" ]; then
    warn2 "Скрипт indexer_tool.py не найден. Обновите стек (пункт 2 меню)." \
      "indexer_tool.py was not found. Update the stack (menu option 2)."
    return 0
  fi
  _port=$(env_get "$_root/.env" JACKETT_PORT 2>/dev/null || true)
  [ -n "$_port" ] || _port="$JACKETT_PORT"
  JACKETT_PORT=$_port
  load_jackett_admin_password "$_root"
  configure_jackett_admin_password "$_root" || true
  export JACKETT_ADMIN_PASSWORD="${JACKETT_ADMIN_PASS:-}"
  if ! jackett_ensure_running "$_root"; then
    return 0
  fi

  printf '\n'
  if ! tui_select "$(pick 'Как добавить индекс?' 'How would you like to add an indexer?')" \
    "$(pick 'Стрелки — выбор, Enter — подтвердить' 'Arrow keys move, Enter confirms')" "1" <<EOF
1|$(pick 'В веб-интерфейсе Jackett' 'In the Jackett web UI')|$(pick 'Рекомендуется для капчи и приватных трекеров' 'Recommended for captcha and private trackers')|0
2|$(pick 'В терминале' 'In the terminal')|$(pick 'Для простых публичных индексов' 'For simple public indexers')|0
3|$(pick 'Назад' 'Back')||0
EOF
  then
    return 0
  fi
  case "${TUI_RESULT:-1}" in
    2|t|T|terminal|Терминал|терминал) ;;
    3|b|B|back|назад|Назад) return 0 ;;
    *)
      _before=$(list_indexers)
      if jackett_web_wait "$_root"; then
        _after=$(list_indexers)
        _added=""
        for _id in $_after; do
          if ! printf '%s\n' "$_before" | grep -qxF "$_id"; then
            _added="$_added $_id"
          fi
        done
        for _id in $_added; do
          indexer_allowlist_add "$_id"
        done
        if [ -z "$_added" ]; then
          lprintf '  Новых индексов не появилось. Уже настроенные остаются в работе.\n' \
            '  No new indexers appeared. Existing ones stay enabled.\n'
        fi
      fi
      normalize_indexer_configs
      restart_jackett_after_normalize
      printf '\n'
      return 0
      ;;
  esac

  printf '\n  %s%s%s\n' "$C_DIM" \
    "$(pick 'Выберите индекс из каталога Jackett: номер, поиск или q.' 'Pick an indexer from the Jackett catalogue: number, search or q.')" "$C_RESET"
  _result="${WORKDIR:-${TMPDIR:-/tmp}}/indexer-result.json"
  rm -f "$_result"
  _tool_rc=0
  if [ -n "$TTY" ]; then
    MEDIA_ROOT="$_root" python3 "$_tool" --url "http://127.0.0.1:$_port" \
      --media-root "$_root" --result "$_result" add <"$TTY" >"$TTY" 2>&1 || _tool_rc=$?
  else
    MEDIA_ROOT="$_root" python3 "$_tool" --url "http://127.0.0.1:$_port" \
      --media-root "$_root" --result "$_result" add || _tool_rc=$?
  fi
  if [ "$_tool_rc" = "3" ]; then
    lprintf '\n  Этот индекс требует браузера (капча или приватный вход).\n' \
      '\n  This indexer needs a browser (captcha or a private login).\n'
    _before=$(list_indexers)
    if jackett_web_wait "$_root"; then
      _after=$(list_indexers)
      _added=""
      for _id in $_after; do
        if ! printf '%s\n' "$_before" | grep -qxF "$_id"; then
          _added="$_added $_id"
        fi
      done
      for _id in $_added; do
        indexer_allowlist_add "$_id"
      done
    fi
  fi
  _newid=""
  if [ -f "$_result" ]; then
    _newid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$_result" 2>/dev/null || true)
    rm -f "$_result"
  fi
  if [ -n "$_newid" ]; then
    indexer_allowlist_add "$_newid"
  fi
  normalize_indexer_configs
  restart_jackett_after_normalize
  printf '\n  %s%s%s\n' "$C_DIM" \
    "$(pick 'Если индекс не появился в поиске, выберите его в настройках (пункт 3 меню).' 'If the indexer is missing from search, select it in settings (menu option 3).')" "$C_RESET"
  printf '\n'
}

# Open the Jackett dashboard and wait for the operator to add indexers there.
indexer_web_menu() {
  clear_screen
  _root=${ROOT:-$DEFAULT_ROOT}
  ask2 "Корень установки [$_root]: " "Install root [$_root]: " "$_root"
  _root=$ANSWER
  [ -d "$_root" ] || { warn2 "Каталог не найден: $_root" "Directory not found: $_root"; return 0; }
  _port=$(env_get "$_root/.env" JACKETT_PORT 2>/dev/null || true)
  [ -n "$_port" ] || _port="$JACKETT_PORT"
  JACKETT_PORT=$_port
  ROOT=$_root
  load_jackett_admin_password "$_root"
  configure_jackett_admin_password "$_root" || true
  export JACKETT_ADMIN_PASSWORD="${JACKETT_ADMIN_PASS:-}"
  if ! jackett_ensure_running "$_root"; then
    return 0
  fi
  _before=$(list_indexers)
  if jackett_web_wait "$_root"; then
    _after=$(list_indexers)
    _added=""
    for _id in $_after; do
      if ! printf '%s\n' "$_before" | grep -qxF "$_id"; then
        _added="$_added $_id"
      fi
    done
    for _id in $_added; do
      indexer_allowlist_add "$_id"
    done
  fi
  normalize_indexer_configs
  restart_jackett_after_normalize
  printf '\n'
}

# --------------------------------------------------------------------------
# Gateway helpers
# --------------------------------------------------------------------------

list_local_addresses() {
  # Prefer addresses a TV/phone can actually reach.  Container and VM bridge
  # interfaces are skipped because they only exist inside this host; VPN
  # interfaces (tun/tap/wg/tailscale) are kept on purpose.
  _lla=""
  if command -v ip >/dev/null 2>&1; then
    _lla=$(ip -o -4 addr show scope global 2>/dev/null | awk '
      $2 ~ /^(docker|br-|veth|virbr|lxcbr|lxdbr|cni|flannel|kube)/ { next }
      { split($4, a, "/"); if (a[1] != "") print a[1] }
    ')
  fi
  if [ -z "$_lla" ] && command -v hostname >/dev/null 2>&1; then
    _lla=$(hostname -I 2>/dev/null | tr ' ' '\n')
  fi
  printf '%s\n' "$_lla" | sed '/^[[:space:]]*$/d'
}

# Accept a full URL, host:port or bare host and return just the host part.
# A bare IPv6 address keeps its colons; a numeric suffix after the last colon
# is treated as a port and dropped.
normalize_server_ip() {
  _nsi=$(printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  _nsi=$(printf '%s' "$_nsi" | sed 's#^[A-Za-z][A-Za-z0-9.+-]*://##')
  _nsi=${_nsi##*@}
  _nsi=${_nsi%%/*}
  _nsi=${_nsi%%\?*}
  _nsi=${_nsi%%#*}
  case "$_nsi" in
    \[*\])
      _nsi=${_nsi#[}
      _nsi=${_nsi%%]*}
      ;;
    \[*\]*)
      _nsi=${_nsi#[}
      _nsi=${_nsi%%]*}
      ;;
    *:*:*)
      # Bare IPv6 address: leave the colons alone.
      ;;
    *:*)
      _nsi_host=${_nsi%:*}
      _nsi_port=${_nsi##*:}
      case "$_nsi_port" in
        ''|*[!0-9]*) ;;
        *) _nsi=$_nsi_host ;;
      esac
      ;;
  esac
  printf '%s\n' "$_nsi"
}

is_loopback_ip() {
  case "$1" in
    ''|localhost|localhost.*|127.*|0.0.0.0|::|::1|0:0:0:0:0:0:0:1) return 0 ;;
  esac
  return 1
}

valid_server_ip() {
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Ask for the address other devices use to reach this server.  The value ends
# up in poster/stream links, QR codes, qBittorrent allowed domains and the
# TorrServer Torznab URL, so it must not be loopback unless there is no other
# address at all.  Empty input and "auto" keep the detected address.
ask_server_ip() {
  _asi_default=$(normalize_server_ip "${1:-}")
  _asi_detected=$(list_local_addresses 2>/dev/null | sed '/^[[:space:]]*$/d' | awk '!seen[$0]++')

  if [ -z "$_asi_default" ] || is_loopback_ip "$_asi_default"; then
    _asi_default=$(detect_ip)
  fi
  if [ -z "$_asi_default" ] || is_loopback_ip "$_asi_default"; then
    _asi_first=$(printf '%s\n' "$_asi_detected" | sed -n '1p')
    [ -n "$_asi_first" ] && _asi_default=$_asi_first
  fi

  if [ -n "$_asi_default" ] && ! is_loopback_ip "$_asi_default"; then
    _asi_list=$(printf '%s\n%s\n' "$_asi_default" "$_asi_detected" | sed '/^[[:space:]]*$/d' | awk '!seen[$0]++')
  else
    _asi_list=$_asi_detected
  fi
  [ -n "$_asi_list" ] || _asi_list=$_asi_default

  section "IP-адрес сервера" "Server IP address"
  lprintf '  Адрес, по которому Lampa, плеер и TorrServer обращаются к серверу.\n' \
    '  The address Lampa, the player and TorrServer use to reach this server.\n'
  lprintf '  Он попадает в ссылки на постеры и потоки, в QR-коды, в разрешённые домены\n' \
    '  It appears in poster and stream links, QR codes, allowed qBittorrent domains\n'
  lprintf '  qBittorrent и в адрес Torznab для TorrServer. Подойдёт адрес в локальной\n' \
    '  and the Torznab URL for TorrServer. A LAN address works, and so does a VPN\n'
  lprintf '  сети (192.168.x.x), в VPN (10.x.x.x, 100.64.x.x) или публичный IP/DNS-имя.\n' \
    '  address (10.x.x.x, 100.64.x.x) or a public IP/DNS name.\n'
  lprintf '  Не уверены? Нажмите Enter — останется автоопределённый адрес. Изменить\n' \
    '  Not sure? Press Enter to keep the auto-detected address. You can change it\n'
  lprintf '  его можно позже в настройках.\n' \
    '  later in the settings.\n'

  if [ -n "$_asi_list" ]; then
    log2 "  Обнаруженные адреса:" "  Detected addresses:"
    _asi_n=1
    for _asi_addr in $_asi_list; do
      if [ "$_asi_addr" = "$_asi_default" ]; then
        printf '    %s) %s (%s)\n' "$_asi_n" "$_asi_addr" "$(pick 'основной' 'primary')"
      else
        printf '    %s) %s\n' "$_asi_n" "$_asi_addr"
      fi
      _asi_n=$((_asi_n + 1))
    done
  fi

  while :; do
    ask2 "IP-адрес сервера (номер, адрес, auto) [$_asi_default]: " \
      "Server IP address (number, address, auto) [$_asi_default]: " "$_asi_default"
    _asi_raw=$ANSWER
    case "$_asi_raw" in
      auto|AUTO|Auto|авто|Авто|АВТО)
        _asi_ip=$_asi_default
        ;;
      '')
        _asi_ip=$_asi_default
        ;;
      *[!0-9]*)
        _asi_ip=$(normalize_server_ip "$_asi_raw")
        ;;
      *)
        _asi_ip=$(printf '%s\n' "$_asi_list" | sed -n "${_asi_raw}p")
        if [ -z "$_asi_ip" ]; then
          warn2 "Нет адреса с номером $_asi_raw. Введите номер из списка, адрес или auto." \
            "There is no address number $_asi_raw. Enter a listed number, an address or auto."
          continue
        fi
        ;;
    esac

    if [ -z "$_asi_ip" ]; then
      warn2 "Адрес не может быть пустым." "The address cannot be empty."
      continue
    fi
    case "$_asi_ip" in
      *:*)
        warn2 "IPv6-адреса пока не поддерживаются. Укажите IPv4 или DNS-имя." \
          "IPv6 addresses are not supported yet. Use an IPv4 address or a DNS name."
        continue
        ;;
    esac
    if ! valid_server_ip "$_asi_ip"; then
      warn2 "Недопустимый адрес: $_asi_ip" "Invalid address: $_asi_ip"
      continue
    fi
    if is_loopback_ip "$_asi_ip"; then
      if [ -n "$_asi_list" ] && ! printf '%s\n' "$_asi_list" | grep -qxF "$_asi_ip"; then
        warn2 "127.0.0.1/localhost указывает на сам сервер и не подойдёт другим устройствам. Укажите адрес в сети или auto." \
          "127.0.0.1/localhost points at the server itself and will not work from other devices. Use a network address or auto."
        continue
      fi
      warn2 "Внимание: выбран loopback-адрес, другие устройства не смогут подключиться." \
        "Warning: a loopback address is selected; other devices will not be able to connect."
    fi
    LAN_IP=$_asi_ip
    break
  done
  log2 "IP-адрес сервера: $LAN_IP" "Server IP address: $LAN_IP"
}

# --------------------------------------------------------------------------
# External addresses
#
# A stack can be opened through a LAN address and one or more DDNS names
# (DuckDNS, keenDNS, a personal domain, ...).  Every address is stored in
# <root>/secrets/external-addresses.conf as "host|web_port|forwarded|enabled"
# or, when the name publishes the services on other ports,
# "host|web_port|forwarded|enabled|api_port|torrserver_port|jackett_port".
# prepare-lampa.py turns the enabled records into per-host setup.js entries,
# and setup.js also falls back to location.hostname, so any dotted name the
# page is opened through is used for the API/TorrServer/Jackett.
# --------------------------------------------------------------------------

external_addresses_file() {
  printf '%s/secrets/external-addresses.conf' "$ROOT"
}

load_external_addresses() {
  EXTERNAL_RECORDS=""
  _lea_file=$(external_addresses_file)
  [ -f "$_lea_file" ] || return 0
  EXTERNAL_RECORDS=$(awk -F'|' '!/^[[:space:]]*#/ && NF {
    sub(/[[:space:]]+$/, "");
    if (NF != 4 && NF != 7) next;
    host = tolower($1); port = $2; fwd = $3; enabled = $4;
    if (host !~ /^[a-z0-9._-]+$/ || host ~ /\.\./) next;
    if (port !~ /^[0-9]+$/ || port + 0 < 1 || port + 0 > 65535) next;
    if (fwd !~ /^[01]$/ || enabled !~ /^[01]$/) next;
    if (NF == 7) {
      if ($5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/ || $7 !~ /^[0-9]+$/) next;
      if ($5 + 0 < 1 || $5 + 0 > 65535) next;
      if ($6 + 0 < 1 || $6 + 0 > 65535) next;
      if ($7 + 0 < 1 || $7 + 0 > 65535) next;
      printf "%s|%s|%s|%s|%d|%d|%d\n", host, port, fwd, enabled, $5, $6, $7
    } else {
      print host "|" port "|" fwd "|" enabled
    }
  }' "$_lea_file")
}

save_external_addresses() {
  _sea_file=$(external_addresses_file)
  [ -d "$(dirname "$_sea_file")" ] || return 0
  {
    printf '# host|web_port|forwarded|enabled[|api_port|torrserver_port|jackett_port]\n'
    if [ -n "$EXTERNAL_RECORDS" ]; then
      printf '%s\n' "$EXTERNAL_RECORDS"
    fi
  } >"$_sea_file.tmp" && mv -f "$_sea_file.tmp" "$_sea_file"
  chmod 600 "$_sea_file" 2>/dev/null || true
}

external_slugs_file() {
  printf '%s/secrets/external-slugs.conf' "$ROOT"
}

normalize_external_slug() {
  _nes=$(printf '%s' "${1:-}" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$_nes" in
    ''|/*) ;;
    *) _nes="/$_nes" ;;
  esac
  _nes=${_nes%/}
  case "$_nes" in
    ''|/) return 1 ;;
    *..*) return 1 ;;
    *//*) return 1 ;;
    *[!A-Za-z0-9._~/-]*) return 1 ;;
  esac
  printf '%s\n' "$_nes"
}

# Parse "/api,/torr,/jackett" or "api=/api,torr=/torr,jackett=/jackett" into
# "api|torrserver|jackett".
parse_external_slugs() {
  _pes=$(printf '%s' "${1:-}" | tr -d '\r')
  case "$_pes" in
    *=*)
      _pes_api=""
      _pes_torr=""
      _pes_jackett=""
      for _pes_item in $(printf '%s' "$_pes" | tr ',;|' '   '); do
        _pes_name=${_pes_item%%=*}
        _pes_value=${_pes_item#*=}
        [ "$_pes_name" != "$_pes_item" ] || return 1
        case "$_pes_name" in
          api|media|media_api) _pes_api=$_pes_value ;;
          torr|torrserver|ts) _pes_torr=$_pes_value ;;
          jackett|jack|indexer) _pes_jackett=$_pes_value ;;
          *) return 1 ;;
        esac
      done
      ;;
    *)
      # shellcheck disable=SC2086
      set -- $(printf '%s' "$_pes" | tr ',;|' '   ')
      [ "$#" -eq 3 ] || return 1
      _pes_api=$1
      _pes_torr=$2
      _pes_jackett=$3
      ;;
  esac
  _pes_api=$(normalize_external_slug "$_pes_api") || return 1
  _pes_torr=$(normalize_external_slug "$_pes_torr") || return 1
  _pes_jackett=$(normalize_external_slug "$_pes_jackett") || return 1
  [ "$_pes_api" != "$_pes_torr" ] || return 1
  [ "$_pes_api" != "$_pes_jackett" ] || return 1
  [ "$_pes_torr" != "$_pes_jackett" ] || return 1
  printf '%s|%s|%s\n' "$_pes_api" "$_pes_torr" "$_pes_jackett"
}

load_external_slugs() {
  EXTERNAL_SLUG_MODE="0"
  EXTERNAL_SLUG_API="/api"
  EXTERNAL_SLUG_TORRSERVER="/torr"
  EXTERNAL_SLUG_JACKETT="/jackett"
  _les_file=$(external_slugs_file)
  [ -f "$_les_file" ] || return 0
  _les_line=$(awk '!/^[[:space:]]*#/ && NF {
    sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "");
    print; exit
  }' "$_les_file")
  [ -n "$_les_line" ] || return 0
  case "$_les_line" in
    0\|*) return 0 ;;
    1\|*) _les_value=${_les_line#1|} ;;
    *) _les_value=$_les_line ;;
  esac
  _les_parsed=$(parse_external_slugs "$_les_value" 2>/dev/null || true)
  [ -n "$_les_parsed" ] || return 0
  EXTERNAL_SLUG_API=${_les_parsed%%|*}
  _les_rest=${_les_parsed#*|}
  EXTERNAL_SLUG_TORRSERVER=${_les_rest%%|*}
  EXTERNAL_SLUG_JACKETT=${_les_rest##*|}
  EXTERNAL_SLUG_MODE="1"
}

save_external_slugs() {
  _ses_file=$(external_slugs_file)
  [ -d "$(dirname "$_ses_file")" ] || return 0
  _ses_state="0"
  [ "$EXTERNAL_SLUG_MODE" = "1" ] && _ses_state="1"
  {
    printf '# enabled|api|torrserver|jackett — path prefixes on the Lampa port\n'
    printf '%s|%s|%s|%s\n' "$_ses_state" \
      "$EXTERNAL_SLUG_API" "$EXTERNAL_SLUG_TORRSERVER" "$EXTERNAL_SLUG_JACKETT"
  } >"$_ses_file.tmp" && mv -f "$_ses_file.tmp" "$_ses_file"
  chmod 600 "$_ses_file" 2>/dev/null || true
}

# Value for MEDIA_EXTERNAL_SLUGS: "0" when off, "api,torr,jackett" when on.
external_slugs_env() {
  if [ "$EXTERNAL_SLUG_MODE" = "1" ]; then
    printf '%s,%s,%s\n' "$EXTERNAL_SLUG_API" "$EXTERNAL_SLUG_TORRSERVER" "$EXTERNAL_SLUG_JACKETT"
  else
    printf '0\n'
  fi
}

ask_external_slugs() {
  _aes_explicit="0"
  if [ -n "$EXTERNAL_SLUGS_INPUT" ]; then
    _aes_explicit="1"
    _aes_input=$EXTERNAL_SLUGS_INPUT
    EXTERNAL_SLUGS_INPUT=""
    _aes_lower=$(printf '%s' "$_aes_input" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    case "$_aes_lower" in
      0|off|no|false|disable|disabled|нет|выкл)
        EXTERNAL_SLUG_MODE="0"
        ;;
      1|on|yes|true|enable|enabled|да|вкл)
        EXTERNAL_SLUG_MODE="1"
        ;;
      *)
        _aes_parsed=$(parse_external_slugs "$_aes_input" 2>/dev/null || true)
        if [ -n "$_aes_parsed" ]; then
          EXTERNAL_SLUG_MODE="1"
          EXTERNAL_SLUG_API=${_aes_parsed%%|*}
          _aes_rest=${_aes_parsed#*|}
          EXTERNAL_SLUG_TORRSERVER=${_aes_rest%%|*}
          EXTERNAL_SLUG_JACKETT=${_aes_rest##*|}
        else
          warn2 "Недопустимые пути LAMPA_EXTERNAL_SLUGS: $_aes_input" \
            "Invalid LAMPA_EXTERNAL_SLUGS paths: $_aes_input"
        fi
        ;;
    esac
  fi

  _aes_has_external="0"
  if [ -n "$EXTERNAL_RECORDS" ] && \
     printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' '$4 == "1" {found = 1} END {exit !found}'; then
    _aes_has_external="1"
  fi

  if [ "$_aes_has_external" = "0" ]; then
    # No external address means path prefixes have nothing to publish.
    [ "$_aes_explicit" = "1" ] || EXTERNAL_SLUG_MODE="0"
    save_external_slugs
    return 0
  fi

  if [ "$NONINTERACTIVE" = "1" ]; then
    save_external_slugs
    return 0
  fi

  section "Внешний доступ: один порт" "External access: one port"
  lprintf '  Сервисы можно открыть через тот же адрес и порт, что и Lampa:\n' \
    '  The services can be published on the same address and port as Lampa:\n'
  lprintf '  media-api — %s, TorrServer — %s, Jackett — %s.\n' \
    '  media-api — %s, TorrServer — %s, Jackett — %s.\n' \
    "$EXTERNAL_SLUG_API" "$EXTERNAL_SLUG_TORRSERVER" "$EXTERNAL_SLUG_JACKETT"
  lprintf '  Тогда на роутере достаточно пробросить один порт Lampa.\n\n' \
    '  Then forwarding the single Lampa port on the router is enough.\n\n'
  _aes_default="n"
  [ "$EXTERNAL_SLUG_MODE" = "1" ] && _aes_default="y"
  if confirm2 "Публиковать сервисы по путям (один порт)?" \
    "Publish the services under path prefixes (one port)?" "$_aes_default"; then
    EXTERNAL_SLUG_MODE="1"
    ask2 "  Пути media-api, TorrServer, Jackett [$EXTERNAL_SLUG_API,$EXTERNAL_SLUG_TORRSERVER,$EXTERNAL_SLUG_JACKETT]: " \
      "  media-api, TorrServer, Jackett paths [$EXTERNAL_SLUG_API,$EXTERNAL_SLUG_TORRSERVER,$EXTERNAL_SLUG_JACKETT]: " \
      "$EXTERNAL_SLUG_API,$EXTERNAL_SLUG_TORRSERVER,$EXTERNAL_SLUG_JACKETT"
    _aes_parsed=$(parse_external_slugs "$ANSWER" 2>/dev/null || true)
    if [ -n "$_aes_parsed" ]; then
      EXTERNAL_SLUG_API=${_aes_parsed%%|*}
      _aes_rest=${_aes_parsed#*|}
      EXTERNAL_SLUG_TORRSERVER=${_aes_rest%%|*}
      EXTERNAL_SLUG_JACKETT=${_aes_rest##*|}
    else
      warn2 "  Оставляю прежние пути." "  Keeping the previous paths."
    fi
  else
    EXTERNAL_SLUG_MODE="0"
  fi
  save_external_slugs
}

# Rewrite the managed block in the Lampa nginx config.  The block is empty
# when slug mode is off, so the same template is safe for LAN-only installs.
update_lampa_nginx_slugs() {
  _ulns_conf="$ROOT/lampa/nginx.conf"
  [ -f "$_ulns_conf" ] || return 0
  _ulns_block=""
  if [ "$EXTERNAL_SLUG_MODE" = "1" ] && [ -n "$LAN_IP" ]; then
    _ulns_block=$(cat <<EOF
    # BEGIN media-stack external slugs
    location = $EXTERNAL_SLUG_API { return 301 $EXTERNAL_SLUG_API/; }
    location ^~ $EXTERNAL_SLUG_API/ {
        proxy_pass http://$LAN_IP:$MEDIA_API_PORT/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        client_max_body_size 1024m;
    }
    location = $EXTERNAL_SLUG_TORRSERVER { return 301 $EXTERNAL_SLUG_TORRSERVER/; }
    location ^~ $EXTERNAL_SLUG_TORRSERVER/ {
        proxy_pass http://$LAN_IP:$TORRSERVER_PORT/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        client_max_body_size 1024m;
    }
    # TorrServer's HLS master playlist links to /gst/<hash>/video.m3u8
    # absolutely.  Through the slug that URL would leave the /torr prefix and
    # hit the Lampa site root, so keep it working there as well.  LAN players
    # talk to TorrServer directly and do not need this route.
    location ^~ /gst/ {
        proxy_pass http://$LAN_IP:$TORRSERVER_PORT/gst/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
    location = $EXTERNAL_SLUG_JACKETT { return 301 $EXTERNAL_SLUG_JACKETT/; }
    # Jackett's own UI calls /api/v2.0/ absolutely, while media-api lives
    # under the /api prefix.  The longer prefix wins, so the UI works too.
    location = /api/v2.0 { return 301 /api/v2.0/; }
    location ^~ /api/v2.0/ {
        proxy_pass http://$LAN_IP:$JACKETT_PORT/api/v2.0/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        client_max_body_size 64m;
    }
    location ^~ $EXTERNAL_SLUG_JACKETT/ {
        proxy_pass http://$LAN_IP:$JACKETT_PORT/;
        proxy_redirect ~^https?://[^/]+/(.*)$ $EXTERNAL_SLUG_JACKETT/\$1;
        proxy_redirect ~^/(.*)$ $EXTERNAL_SLUG_JACKETT/\$1;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        client_max_body_size 64m;
    }
    # END media-stack external slugs
EOF
)
  else
    _ulns_block="    # BEGIN media-stack external slugs
    # END media-stack external slugs"
  fi
  if python3 - "$_ulns_conf" "$_ulns_conf.tmp" "$_ulns_block" <<'PY'
import sys

path, tmp, block = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, encoding="utf-8") as handle:
    lines = handle.read().splitlines()

out = []
skip = False
inserted = False
for line in lines:
    stripped = line.strip()
    if stripped == "# BEGIN media-stack external slugs":
        skip = True
        continue
    if stripped == "# END media-stack external slugs":
        skip = False
        continue
    if skip:
        continue
    if not inserted and stripped.startswith("location /"):
        if block.strip():
            out.extend(block.splitlines())
        else:
            out.extend(["    # BEGIN media-stack external slugs",
                        "    # END media-stack external slugs"])
        inserted = True
    out.append(line)

if not inserted:
    while out and not out[-1].strip():
        out.pop()
    if out and out[-1].strip() == "}":
        out.pop()
    out.extend(block.splitlines() or ["    # BEGIN media-stack external slugs",
                                      "    # END media-stack external slugs"])
    out.append("}")

with open(tmp, "w", encoding="utf-8") as handle:
    handle.write("\n".join(out) + "\n")
PY
  then
    mv -f "$_ulns_conf.tmp" "$_ulns_conf"
  else
    rm -f "$_ulns_conf.tmp"
    warn2 "Не удалось обновить nginx Lampa для путей." \
      "Could not update Lampa's nginx config for path prefixes."
  fi
}

reload_lampa_nginx() {
  command -v docker >/dev/null 2>&1 || return 0
  [ "$(docker inspect -f '{{.State.Running}}' lampa 2>/dev/null || true)" = "true" ] || return 0
  if ! docker exec lampa nginx -t >/dev/null 2>&1; then
    warn2 "nginx Lampa не принял конфигурацию; перезапустите Lampa вручную." \
      "Lampa's nginx rejected the configuration; restart Lampa manually."
    return 0
  fi
  docker exec lampa nginx -s reload >/dev/null 2>&1 || true
}

# A public port that terminates on another host (reverse proxy, separate web
# server) can forward the whole site to Lampa; its nginx then serves the slug
# prefixes.  The snippet is informational and never installed automatically.
write_external_proxy_snippet() {
  _weps_file="$ROOT/secrets/external-proxy.conf"
  [ -d "$ROOT/secrets" ] || return 0
  if [ "$EXTERNAL_SLUG_MODE" != "1" ] || [ -z "$EXTERNAL_RECORDS" ] || [ -z "$LAN_IP" ]; then
    rm -f "$_weps_file"
    return 0
  fi
  _weps_upstream="http://$LAN_IP"
  [ "$LAMPA_PORT" = "80" ] || _weps_upstream="http://$LAN_IP:$LAMPA_PORT"
  {
    printf '# Generated by media-stack for external path-prefix access.\n'
    printf '# Include this file inside the http {} block of the host that\n'
    printf '# terminates the public port, for example:\n'
    printf '#   include /etc/nginx/sites-enabled/media-stack-external.conf;\n'
    printf '# It forwards the whole site to Lampa, whose own nginx serves\n'
    printf '# %s/, %s/ and %s/.\n\n' \
      "$EXTERNAL_SLUG_API" "$EXTERNAL_SLUG_TORRSERVER" "$EXTERNAL_SLUG_JACKETT"
    while IFS='|' read -r _weps_host _weps_port _weps_fwd _weps_enable _weps_rest; do
      [ "$_weps_enable" = "1" ] || continue
      printf 'server {\n'
      printf '    listen %s;\n' "$_weps_port"
      if [ "$_weps_port" = "443" ]; then
        printf '    ssl_certificate /etc/letsencrypt/live/%s/fullchain.pem;\n' "$_weps_host"
        printf '    ssl_certificate_key /etc/letsencrypt/live/%s/privkey.pem;\n' "$_weps_host"
      fi
      printf '    server_name %s;\n' "$_weps_host"
      printf '    client_max_body_size 1024m;\n'
      printf '    location / {\n'
      printf '        proxy_pass %s;\n' "$_weps_upstream"
      printf '        proxy_http_version 1.1;\n'
      printf '        proxy_set_header Host $host;\n'
      printf '        proxy_set_header X-Real-IP $remote_addr;\n'
      printf '        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n'
      printf '        proxy_set_header X-Forwarded-Proto $scheme;\n'
      printf '        proxy_buffering off;\n'
      printf '        proxy_read_timeout 3600s;\n'
      printf '        proxy_send_timeout 3600s;\n'
      printf '    }\n'
      printf '}\n\n'
    done <<EOF
$EXTERNAL_RECORDS
EOF
  } >"$_weps_file.tmp" && mv -f "$_weps_file.tmp" "$_weps_file"
  chmod 600 "$_weps_file" 2>/dev/null || true
}

# Normalize one address to "host|port".  Accepts host, host:port and a full
# http(s) URL.  IPv6 literals are rejected because the rest of the installer
# still assumes IPv4 or a DNS name.
parse_external_address() {
  _pea=$(printf '%s' "${1:-}" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$_pea" in
    *://*) _pea=${_pea#*://} ;;
  esac
  _pea=${_pea%%/*}
  _pea=$(printf '%s' "$_pea" | tr '[:upper:]' '[:lower:]')
  _pea_host=$_pea
  _pea_port=$LAMPA_PORT
  case "$_pea" in
    *:*)
      _pea_host=${_pea%:*}
      _pea_port=${_pea##*:}
      ;;
  esac
  case "$_pea_host" in
    ''|.*|*.|-*|*-|*..*|*.-*|*-.*) return 1 ;;
    *[!a-z0-9._-]*) return 1 ;;
  esac
  case "$_pea_port" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$_pea_port" -ge 1 ] && [ "$_pea_port" -le 65535 ] || return 1
  printf '%s|%s\n' "$_pea_host" "$_pea_port"
}

external_record_flags() {
  [ -n "$EXTERNAL_RECORDS" ] || return 0
  printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' -v h="${1:-}" '$1 == h {print $3 "|" $4; exit}'
}

# Service ports published under an external host: "api|torrserver|jackett".
# Older four-field records fall back to the local service ports.
external_record_ports() {
  _erp_default="${MEDIA_API_PORT:-8099}|${TORRSERVER_PORT:-8090}|${JACKETT_PORT:-9117}"
  if [ -z "$EXTERNAL_RECORDS" ]; then
    printf '%s\n' "$_erp_default"
    return 0
  fi
  printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' \
    -v h="${1:-}" -v d="$_erp_default" '
      $1 == h {
        if (NF >= 7) print $5 "|" $6 "|" $7; else print d;
        found = 1;
        exit
      }
      END { if (!found) print d }
    '
}

# Parse "api,torrserver,jackett" (also ; : / or spaces) into "api|ts|jackett".
parse_external_service_ports() {
  _pesp=$(printf '%s' "${1:-}" | tr ',;:/' '    ' | tr -s ' ' | sed 's/^ *//; s/ *$//')
  # shellcheck disable=SC2086
  set -- $_pesp
  [ "$#" -eq 3 ] || return 1
  for _pesp_one in "$@"; do
    case "$_pesp_one" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_pesp_one" -ge 1 ] && [ "$_pesp_one" -le 65535 ] || return 1
  done
  printf '%s|%s|%s\n' "$1" "$2" "$3"
}

external_addresses_csv() {
  [ -n "$EXTERNAL_RECORDS" ] || return 0
  printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' '$4 == "1" {
    if ($2 == "80" || $2 == "") print $1;
    else print $1 ":" $2
  }' | paste -sd, -
}

external_domains_csv() {
  [ -n "$EXTERNAL_RECORDS" ] || return 0
  printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' '$3 == "1" && $4 == "1" {print $1}' | paste -sd, -
}

external_display_url() {
  _edu_host=$1
  _edu_port=$2
  if [ "$_edu_port" = "80" ] || [ -z "$_edu_port" ]; then
    printf 'http://%s/' "$_edu_host"
  else
    printf 'http://%s:%s/' "$_edu_host" "$_edu_port"
  fi
}

external_required_ports() {
  _erp_seen=""
  if [ "$EXTERNAL_SLUG_MODE" = "1" ]; then
    # Only the Lampa port (and any custom web port recorded for an external
    # address) has to be forwarded; every service is behind a path prefix.
    for _erp_port in "$LAMPA_PORT"; do
      case " $_erp_seen " in
        *" $_erp_port "*) continue ;;
      esac
      _erp_seen="$_erp_seen $_erp_port"
      printf '%s\n' "$_erp_port"
    done
    if [ -n "$EXTERNAL_RECORDS" ]; then
      printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' '$4 == "1" {print $2}' |
        while IFS= read -r _erp_port; do
          case " $_erp_seen " in
            *" $_erp_port "*) continue ;;
          esac
          _erp_seen="$_erp_seen $_erp_port"
          printf '%s\n' "$_erp_port"
        done
    fi
    return 0
  fi
  for _erp_port in "$LAMPA_PORT" "$MEDIA_API_PORT" "$TORRSERVER_PORT"; do
    case " $_erp_seen " in
      *" $_erp_port "*) continue ;;
    esac
    _erp_seen="$_erp_seen $_erp_port"
    printf '%s\n' "$_erp_port"
  done
}

ask_external_addresses() {
  # LAMPA_EXTERNAL_ADDRESSES seeds a fresh unattended install.  It is consumed
  # once so a later menu run does not overwrite manually edited records.
  if [ -n "$EXTERNAL_ADDRESSES_INPUT" ]; then
    _axa_seed=""
    for _axa_item in $(printf '%s' "$EXTERNAL_ADDRESSES_INPUT" | tr ',;' '  '); do
      _axa_parsed=$(parse_external_address "$_axa_item" 2>/dev/null || true)
      [ -n "$_axa_parsed" ] || continue
      if [ -n "$_axa_seed" ]; then
        _axa_seed="$_axa_seed
$_axa_parsed|1|1"
      else
        _axa_seed="$_axa_parsed|1|1"
      fi
    done
    [ -n "$_axa_seed" ] && EXTERNAL_RECORDS="$_axa_seed"
    EXTERNAL_ADDRESSES_INPUT=""
  fi

  if [ "$NONINTERACTIVE" = "1" ]; then
    save_external_addresses
    return 0
  fi

  # Current addresses in the "host[:port]" form used for editing.
  _axa_current=""
  if [ -n "$EXTERNAL_RECORDS" ]; then
    _axa_current=$(printf '%s\n' "$EXTERNAL_RECORDS" | awk -F'|' '{
      if ($2 == "80" || $2 == "") print $1;
      else print $1 ":" $2
    }' | paste -sd, -)
  fi

  section "Внешние адреса" "External addresses"
  lprintf '  Если Lampa открывается из интернета через DDNS (DuckDNS, keenDNS)\n' \
    '  If Lampa is opened from the internet through DDNS (DuckDNS, keenDNS)\n'
  lprintf '  или собственный домен, перечислите адреса через запятую. Для каждого\n' \
    '  or your own domain, list the addresses separated by commas. For every\n'
  lprintf '  адреса установщик спросит, проброшены ли порты, и добавит его в\n' \
    '  address the installer asks whether the ports are forwarded and adds it\n'
  lprintf '  настройки Lampa. Порт можно указать как host:8080; по умолчанию %s.\n' \
    '  to the Lampa settings. A port can be given as host:8080; default is %s.\n' \
    "$LAMPA_PORT"
  lprintf '  Пусто — доступ только по локальному адресу. Изменить можно позже.\n\n' \
    '  Empty means LAN-only access. It can be changed later.\n\n'

  ask2 "Внешние адреса (host,host:port; пусто = нет) [${_axa_current:-нет/no}]: " \
    "External addresses (host,host:port; empty = none) [${_axa_current:-none}]: " \
    "$_axa_current"
  _axa_input=$ANSWER

  _axa_new=""
  _axa_seen=""
  _axa_any_forwarded="0"
  for _axa_item in $(printf '%s' "$_axa_input" | tr ',;' '  '); do
    _axa_parsed=$(parse_external_address "$_axa_item" 2>/dev/null || true)
    if [ -z "$_axa_parsed" ]; then
      warn2 "Пропускаю недопустимый адрес: $_axa_item" "Skipping an invalid address: $_axa_item"
      continue
    fi
    _axa_host=${_axa_parsed%%|*}
    case " $_axa_seen " in
      *" $_axa_host "*) continue ;;
    esac
    _axa_seen="$_axa_seen $_axa_host"
    _axa_port=${_axa_parsed##*|}
    _axa_flags=$(external_record_flags "$_axa_host" || true)
    if [ -n "$_axa_flags" ]; then
      _axa_fwd=${_axa_flags%%|*}
    else
      _axa_fwd="1"
      _axa_url=$(external_display_url "$_axa_host" "$_axa_port")
      if ! confirm2 "  $_axa_url — порты уже проброшены на сервер?" \
        "  $_axa_url — are the ports already forwarded to this server?" "y"; then
        _axa_fwd="0"
      fi
    fi

    _axa_ports=$(external_record_ports "$_axa_host")
    _axa_api=${_axa_ports%%|*}
    _axa_rest=${_axa_ports#*|}
    _axa_ts=${_axa_rest%%|*}
    _axa_jackett=${_axa_rest##*|}
    if [ -z "$_axa_flags" ]; then
      ask2 "  Порты media-api, TorrServer, Jackett [${_axa_api},${_axa_ts},${_axa_jackett}]: " \
        "  media-api, TorrServer, Jackett ports [${_axa_api},${_axa_ts},${_axa_jackett}]: " \
        "${_axa_api},${_axa_ts},${_axa_jackett}"
      _axa_service_parsed=$(parse_external_service_ports "$ANSWER" 2>/dev/null || true)
      if [ -n "$_axa_service_parsed" ]; then
        _axa_api=${_axa_service_parsed%%|*}
        _axa_rest=${_axa_service_parsed#*|}
        _axa_ts=${_axa_rest%%|*}
        _axa_jackett=${_axa_rest##*|}
      else
        warn2 "  Оставляю стандартные порты сервисов." \
          "  Keeping the default service ports."
      fi
    fi

    [ "$_axa_fwd" = "1" ] && _axa_any_forwarded="1"
    _axa_record="$_axa_host|$_axa_port|$_axa_fwd|1|$_axa_api|$_axa_ts|$_axa_jackett"
    if [ -n "$_axa_new" ]; then
      _axa_new="$_axa_new
$_axa_record"
    else
      _axa_new="$_axa_record"
    fi
    log2 "  Адрес Lampa: $(external_display_url "$_axa_host" "$_axa_port")" \
      "  Lampa address: $(external_display_url "$_axa_host" "$_axa_port")"
  done
  EXTERNAL_RECORDS="$_axa_new"

  if [ "$_axa_any_forwarded" = "0" ] && [ -n "$EXTERNAL_RECORDS" ]; then
    warn2 "Ни один адрес не отмечен как проброшенный: снаружи Lampa не откроется, пока на роутере не будут проброшены порты." \
      "No address is marked as forwarded: Lampa will not open from outside until the router forwards the ports."
  fi

  if [ -n "$EXTERNAL_RECORDS" ]; then
    _axa_ports=$(external_required_ports | paste -sd' ' -)
    lprintf "\n  Для внешнего доступа нужны TCP-порты: %s.\n" \
      "\n  External access needs TCP ports: %s.\n" "$_axa_ports"
    lprintf '  Проброс выполняется на роутере; установщик не меняет его настройки.\n' \
      '  Forwarding is configured on the router; the installer does not change it.\n'
    lprintf '  Порт Jackett (%s) и qBittorrent (%s) нужны только для их веб-интерфейсов.\n\n' \
      '  Jackett (%s) and qBittorrent (%s) ports are only needed for their web UIs.\n\n' \
      "$JACKETT_PORT" "$QBITTORRENT_PORT"
    if [ "$EXTERNAL_SLUG_MODE" != "1" ]; then
      lprintf '  Режим путей (следующий вопрос) позволяет пробросить только порт Lampa (%s).\n\n' \
        '  Path-prefix mode (the next question) lets you forward only the Lampa port (%s).\n\n' \
        "$LAMPA_PORT"
    fi
  fi

  if [ -n "$EXTERNAL_RECORDS" ] && command -v ufw >/dev/null 2>&1 && \
     ufw status 2>/dev/null | grep -q 'Status: active'; then
    if confirm2 "  Добавить правила ufw, разрешающие эти адреса на нужные порты?" \
      "  Add ufw rules that allow these addresses to the required ports?" "n"; then
      EXTERNAL_FIREWALL="1"
    else
      EXTERNAL_FIREWALL="0"
    fi
  fi

  save_external_addresses
}

# Allow only the resolved external addresses to the ports used by Lampa.  This
# keeps a public stack from being opened to the whole internet.  Any failure
# only prints a manual instruction: a missing firewall must not break install.
configure_external_firewall() {
  [ "$EXTERNAL_FIREWALL" = "1" ] || return 0
  [ -n "$EXTERNAL_RECORDS" ] || return 0
  if ! command -v ufw >/dev/null 2>&1; then
    warn2 "ufw не найден: добавьте правила firewall вручную." \
      "ufw is missing: add the firewall rules manually."
    return 0
  fi
  if ! ufw status 2>/dev/null | grep -q 'Status: active'; then
    warn2 "ufw не включён: правила не добавлены." "ufw is not active: no rules were added."
    return 0
  fi
  _cef_ports=$(external_required_ports | paste -sd' ' -)
  _cef_count=0
  while IFS='|' read -r _cef_host _cef_port _cef_fwd _cef_enable; do
    [ "$_cef_fwd" = "1" ] && [ "$_cef_enable" = "1" ] || continue
    _cef_ips=""
    case "$_cef_host" in
      *[!0-9.]*)
        _cef_ips=$(getent ahostsv4 "$_cef_host" 2>/dev/null | awk '{print $1}' | sort -u || true)
        ;;
      *)
        _cef_ips=$_cef_host
        ;;
    esac
    if [ -z "$_cef_ips" ]; then
      warn2 "Не удалось определить IPv4 для $_cef_host; добавьте правило вручную." \
        "Could not resolve an IPv4 address for $_cef_host; add the rule manually."
      continue
    fi
    for _cef_ip in $_cef_ips; do
      case "$_cef_ip" in
        *:*) continue ;;
      esac
      for _cef_one in $_cef_ports; do
        if ufw allow from "$_cef_ip" to any port "$_cef_one" proto tcp >/dev/null 2>&1; then
          _cef_count=$((_cef_count + 1))
        fi
      done
    done
  done <<EOF
$EXTERNAL_RECORDS
EOF
  if [ "$_cef_count" -gt 0 ]; then
    log2 "Добавлено правил ufw: $_cef_count" "ufw rules added: $_cef_count"
  else
    warn2 "Правила ufw не добавлены; проверьте адреса и порты вручную." \
      "No ufw rules were added; check the addresses and ports manually."
  fi
}

build_upstream_url() {
  _cred=""
  if [ -n "$GATEWAY_USER" ]; then
    _cred=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe="") + ":" + urllib.parse.quote(sys.argv[2], safe="") + "@")' "$GATEWAY_USER" "$GATEWAY_PASS")
  fi
  printf '%s://%s%s:%s' "$GATEWAY_TYPE" "$_cred" "$GATEWAY_HOST" "$GATEWAY_PORT"
}

# Print the hosts used by the given comma-separated indexer IDs.
indexer_hosts() {
  _ids=${1:-$INDEXER_ALLOWLIST}
  [ -n "$_ids" ] || return 0
  _dir=$(indexer_dir)
  printf '%s\n' "$_ids" | tr ',' '\n' | sed '/^[[:space:]]*$/d' | while IFS= read -r _id; do
    _id=$(printf '%s' "$_id" | tr -d ' ')
    _file="$_dir/$_id.json"
    [ -f "$_file" ] || continue
    python3 - "$_file" <<'PY'
import json
import sys
import urllib.parse

try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as handle:
        data = json.load(handle)
except Exception:
    sys.exit(0)

def links(node):
    if isinstance(node, dict):
        for key in ("sitelink", "site_link", "siteLink"):
            value = node.get(key)
            if isinstance(value, str) and value:
                yield value
        if str(node.get("id", "")).lower() in ("sitelink", "site_link"):
            value = node.get("value")
            if isinstance(value, str) and value:
                yield value
        for value in node.values():
            yield from links(value)
    elif isinstance(node, list):
        for item in node:
            yield from links(item)


seen = set()
for link in links(data):
    host = urllib.parse.urlsplit(link).hostname
    if host:
        host = host.lower().rstrip(".")
        if host not in seen:
            seen.add(host)
            print(host)
PY
  done
}

# Map a comma-separated host list back to indexer IDs.
indexers_for_hosts() {
  _hosts=${1-}
  [ -n "$_hosts" ] || return 0
  list_indexers | while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    _ihosts=$(indexer_hosts "$_id")
    for _h in $_ihosts; do
      for _want in $(printf '%s' "$_hosts" | tr ',' ' '); do
        case "$_h" in
          "$_want"|*."$_want")
            printf '%s\n' "$_id"
            break 2
            ;;
        esac
      done
    done
  done | sort -u | paste -sd, -
}

finalize_gateway_hosts() {
  [ "$GATEWAY_ENABLED" = "1" ] || { GATEWAY_HOSTS=""; return 0; }
  [ "$GATEWAY_MODE" = "all" ] && { GATEWAY_HOSTS=""; return 0; }
  _ids="$GATEWAY_INDEXERS"
  if [ -z "$_ids" ]; then
    # Keep a previously resolved host list when it cannot be mapped back to
    # indexer IDs (for example after an indexer was renamed).
    [ -n "$GATEWAY_HOSTS" ] && return 0
    _ids="$INDEXER_ALLOWLIST"
  fi
  [ -n "$_ids" ] || { GATEWAY_HOSTS=""; return 0; }
  GATEWAY_HOSTS=$(indexer_hosts "$_ids" | sort -u | paste -sd, -)
  if [ -z "$GATEWAY_HOSTS" ]; then
    warn2 "Не удалось определить хосты выбранных индексов; gateway к ним не применится." "Could not resolve the hosts of the selected indexers; the gateway will not apply to them."
  fi
}

write_gateway_env() {
  mkdir -p "$ROOT/secrets"
  _gfile="$ROOT/secrets/gateway.env"
  if [ "$GATEWAY_ENABLED" != "1" ]; then
    rm -f "$_gfile"
    return 0
  fi
  finalize_gateway_hosts
  [ -n "$GATEWAY_UPSTREAM" ] || GATEWAY_UPSTREAM=$(build_upstream_url)
  GATEWAY_BYPASS=$(printf '%s' "${GATEWAY_BYPASS:-}" | tr -d ' ')
  cat >"$_gfile" <<EOF
GATEWAY_LISTEN=0.0.0.0:8123
GATEWAY_MODE=$GATEWAY_MODE
GATEWAY_HOSTS=$GATEWAY_HOSTS
GATEWAY_UPSTREAM=$GATEWAY_UPSTREAM
GATEWAY_CONNECT_TIMEOUT=${GATEWAY_TIMEOUT:-20}
GATEWAY_BYPASS=$GATEWAY_BYPASS
GATEWAY_KILL_SWITCH=${GATEWAY_KILL_SWITCH:-0}
EOF
  chmod 600 "$_gfile"
}

valid_ipv4_addr() {
  case "${1:-}" in
    ''|.*|*.|*..*|*[!0-9.]*) return 1 ;;
  esac
  _via_old=$IFS
  IFS=.
  # shellcheck disable=SC2086
  set -- $1
  IFS=$_via_old
  [ "$#" -eq 4 ] || return 1
  for _via_octet in "$@"; do
    case "$_via_octet" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_via_octet" -le 255 ] || return 1
  done
  return 0
}

valid_cidr_addr() {
  case "${1:-}" in
    */*) ;;
    *) return 1 ;;
  esac
  _vca_addr=${1%/*}
  _vca_bits=${1#*/}
  valid_ipv4_addr "$_vca_addr" || return 1
  case "$_vca_bits" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$_vca_bits" -ge 0 ] && [ "$_vca_bits" -le 32 ]
}

killswitch_lan_subnet() {
  if [ -n "${KILLSWITCH_LAN_SUBNET:-}" ]; then
    printf '%s\n' "$KILLSWITCH_LAN_SUBNET"
    return 0
  fi
  printf '%s\n' "${LAN_IP:-}" | awk -F. 'NF == 4 {printf "%s.%s.%s.0/24\n", $1, $2, $3}'
}

write_killswitch_route_config() {
  _ks_dir="$ROOT/secrets"
  _ks_env="$_ks_dir/killswitch-route.env"
  _ks_script="$ROOT/scripts/killswitch_route.sh"

  if [ "${KILLSWITCH_ROUTE:-0}" != "1" ]; then
    disable_killswitch_route
    return 0
  fi

  # Enabling L3 needs the dedicated network in the compose file.  Settings
  # reconfiguration keeps an existing compose file, so refresh it here when
  # the network is missing; the backup is kept next to it.
  _ks_compose="$ROOT/docker-compose.yml"
  if [ -f "$_ks_compose" ] && ! grep -q 'torrent-network' "$_ks_compose"; then
    if [ -f "$SRC/docker-compose.example.yml" ]; then
      backup_file "$_ks_compose" || true
      cp "$SRC/docker-compose.example.yml" "$_ks_compose"
      log2 "docker-compose.yml обновлён для сети torrent-network" \
        "docker-compose.yml updated for the torrent-network"
    else
      warn2 "В docker-compose.yml нет torrent-network, а шаблон не найден; контейнеры не попадут в L3-маршрут." \
        "docker-compose.yml has no torrent-network and the template is missing; the containers will not use the L3 route."
    fi
  fi

  if [ -f "$SRC/killswitch_route.sh" ]; then
    mkdir -p "$ROOT/scripts"
    cp "$SRC/killswitch_route.sh" "$_ks_script"
    chmod 755 "$_ks_script"
  elif [ ! -x "$_ks_script" ]; then
    warn2 "Не найден killswitch_route.sh; L3 kill switch не установлен" \
      "killswitch_route.sh not found; the L3 kill switch was not installed"
    return 0
  fi

  _ks_lan=$(killswitch_lan_subnet)
  [ -n "$_ks_lan" ] || _ks_lan="192.168.2.0/24"
  _ks_old=""
  [ -f "$_ks_env" ] && _ks_old=$(cat "$_ks_env" 2>/dev/null || true)
  mkdir -p "$_ks_dir"
  cat >"$_ks_env" <<EOF
KILLSWITCH_GATEWAY=$KILLSWITCH_GATEWAY
KILLSWITCH_SUBNET=$TORRENT_SUBNET
KILLSWITCH_LAN_SUBNET=$_ks_lan
KILLSWITCH_PEER_PORT=$KILLSWITCH_PEER_PORT
EOF
  chmod 600 "$_ks_env"

  _ks_mode=apply
  if [ -n "$_ks_old" ] && [ "$_ks_old" != "$(cat "$_ks_env")" ]; then
    _ks_mode=reset
  fi

  if command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]; then
    if [ -f "$SRC/media-killswitch-route.service" ]; then
      sed "s|/opt/media|$ROOT|g" "$SRC/media-killswitch-route.service" \
        >/etc/systemd/system/media-killswitch-route.service
    fi
    if [ -f "$SRC/media-killswitch-route.timer" ]; then
      sed "s|/opt/media|$ROOT|g" "$SRC/media-killswitch-route.timer" \
        >/etc/systemd/system/media-killswitch-route.timer
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable media-killswitch-route.service >/dev/null 2>&1 || true
    systemctl enable --now media-killswitch-route.timer >/dev/null 2>&1 || true
  fi

  KILLSWITCH_CONF="$_ks_env" "$_ks_script" "$_ks_mode" || \
    warn2 "Не удалось применить L3 kill switch; проверьте права и шлюз $KILLSWITCH_GATEWAY" \
      "Could not apply the L3 kill switch; check permissions and gateway $KILLSWITCH_GATEWAY"
}

disable_killswitch_route() {
  if command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]; then
    systemctl disable --now media-killswitch-route.timer >/dev/null 2>&1 || true
    systemctl disable --now media-killswitch-route.service >/dev/null 2>&1 || true
    systemctl stop media-killswitch-route.service >/dev/null 2>&1 || true
  fi
  if [ -x "$ROOT/scripts/killswitch_route.sh" ]; then
    if [ -f "$ROOT/secrets/killswitch-route.env" ]; then
      KILLSWITCH_CONF="$ROOT/secrets/killswitch-route.env" \
        "$ROOT/scripts/killswitch_route.sh" off >/dev/null 2>&1 || true
    else
      "$ROOT/scripts/killswitch_route.sh" off >/dev/null 2>&1 || true
    fi
  fi
  rm -f /etc/systemd/system/media-killswitch-route.service \
        /etc/systemd/system/media-killswitch-route.timer \
        "$ROOT/secrets/killswitch-route.env"
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true
}

select_gateway_indexers() {
  _list=$(list_indexers)
  if [ -z "$_list" ]; then
    GATEWAY_INDEXERS=""
    return 0
  fi

  # Empty GATEWAY_INDEXERS means "all indexers"; show everything checked.
  _default=$GATEWAY_INDEXERS
  if [ -z "$_default" ]; then
    _default=$(printf '%s\n' "$_list" | paste -sd, -)
  fi

  _items=""
  while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    _chk=0
    case ",$_default," in
      *",$_id,"*) _chk=1 ;;
    esac
    _items="${_items}${_id}|${_id}||${_chk}
"
  done <<EOF
$_list
EOF

  tui_multi "$(pick 'Индексы через gateway' 'Indexers through the gateway')" \
    "$(pick 'Пробел — включить/выключить. Если ничего не отмечено — используются все индексы.' 'Space toggles. If nothing is checked, all indexers are used.')" \
    "$_default" <<EOF || true
$_items
EOF
  GATEWAY_INDEXERS=${TUI_RESULT:-}
  if [ -z "$GATEWAY_INDEXERS" ]; then
    GATEWAY_INDEXERS=$(printf '%s\n' "$_list" | paste -sd, -)
  fi
}

# --------------------------------------------------------------------------
# Questionnaire
# --------------------------------------------------------------------------

ask_ports() {
  ask2 "  Порт Lampa [$LAMPA_PORT]: " "  Lampa port [$LAMPA_PORT]: " "$LAMPA_PORT"
  valid_port "$ANSWER" && LAMPA_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $LAMPA_PORT" "Invalid port, keeping $LAMPA_PORT"
  ask2 "  Порт media-api [$MEDIA_API_PORT]: " "  media-api port [$MEDIA_API_PORT]: " "$MEDIA_API_PORT"
  valid_port "$ANSWER" && MEDIA_API_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $MEDIA_API_PORT" "Invalid port, keeping $MEDIA_API_PORT"
  ask2 "  Порт TorrServer [$TORRSERVER_PORT]: " "  TorrServer port [$TORRSERVER_PORT]: " "$TORRSERVER_PORT"
  valid_port "$ANSWER" && TORRSERVER_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $TORRSERVER_PORT" "Invalid port, keeping $TORRSERVER_PORT"
  ask2 "  Порт Jackett [$JACKETT_PORT]: " "  Jackett port [$JACKETT_PORT]: " "$JACKETT_PORT"
  valid_port "$ANSWER" && JACKETT_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $JACKETT_PORT" "Invalid port, keeping $JACKETT_PORT"
  ask2 "  Порт qBittorrent [$QBITTORRENT_PORT]: " "  qBittorrent port [$QBITTORRENT_PORT]: " "$QBITTORRENT_PORT"
  valid_port "$ANSWER" && QBITTORRENT_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $QBITTORRENT_PORT" "Invalid port, keeping $QBITTORRENT_PORT"
  ask2 "  Порт FlareSolverr [$FLARESOLVERR_PORT]: " "  FlareSolverr port [$FLARESOLVERR_PORT]: " "$FLARESOLVERR_PORT"
  valid_port "$ANSWER" && FLARESOLVERR_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $FLARESOLVERR_PORT" "Invalid port, keeping $FLARESOLVERR_PORT"
  if [ "$INSTALL_JELLYFIN" = "1" ]; then
    ask2 "  Порт Jellyfin [$JELLYFIN_PORT]: " "  Jellyfin port [$JELLYFIN_PORT]: " "$JELLYFIN_PORT"
    valid_port "$ANSWER" && JELLYFIN_PORT="$ANSWER" || warn2 "Некорректный порт, оставляю $JELLYFIN_PORT" "Invalid port, keeping $JELLYFIN_PORT"
  fi
}

ask_pin_policy() {
  while :; do
    ask2 "  Максимум попыток ввода PIN, 0 = без ограничения [$PIN_MAX_ATTEMPTS]: " "  Maximum PIN attempts, 0 = unlimited [$PIN_MAX_ATTEMPTS]: " "$PIN_MAX_ATTEMPTS"
    case "$ANSWER" in
      ''|*[!0-9]*) warn2 "Нужно целое число 0 или больше" "Enter a whole number, 0 or more" ;;
      *) PIN_MAX_ATTEMPTS=$ANSWER; break ;;
    esac
  done

  if [ "$PIN_MAX_ATTEMPTS" -eq 0 ]; then
    PIN_LOCKOUT_SECONDS=0
    warn2 "Ограничение попыток выключено" "Attempt limiting is disabled"
    return 0
  fi

  _hours=$((PIN_LOCKOUT_SECONDS / 3600))
  [ "$_hours" -ge 1 ] || _hours=5
  while :; do
    ask2 "  Блокировка после лимита, часов, 0 = без блокировки [$_hours]: " "  Lockout after the limit, hours, 0 = none [$_hours]: " "$_hours"
    case "$ANSWER" in
      ''|*[!0-9]*) warn2 "Нужно целое число часов" "Enter a whole number of hours" ;;
      *) _hours=$ANSWER; break ;;
    esac
  done
  PIN_LOCKOUT_SECONDS=$((_hours * 3600))
  if [ "$PIN_LOCKOUT_SECONDS" -eq 0 ]; then
    warn2 "Блокировка выключена: попытки не ограничиваются" "Lockout is off: attempts are not limited"
  fi
}

format_duration() {
  _s=${1:-0}
  if [ "$_s" -ge 86400 ] && [ $((_s % 86400)) -eq 0 ]; then
    _n=$((_s / 86400))
    [ "$UI_LANG" = "en" ] && printf '%s d' "$_n" || printf '%s дн.' "$_n"
  elif [ "$_s" -ge 3600 ] && [ $((_s % 3600)) -eq 0 ]; then
    _n=$((_s / 3600))
    [ "$UI_LANG" = "en" ] && printf '%s h' "$_n" || printf '%s ч.' "$_n"
  elif [ "$_s" -ge 60 ] && [ $((_s % 60)) -eq 0 ]; then
    _n=$((_s / 60))
    [ "$UI_LANG" = "en" ] && printf '%s min' "$_n" || printf '%s мин.' "$_n"
  else
    [ "$UI_LANG" = "en" ] && printf '%s s' "$_s" || printf '%s сек.' "$_s"
  fi
}

ask_pin_session() {
  _secs=${PIN_SESSION_SECONDS:-43200}
  if [ "$_secs" -ge 86400 ] && [ $((_secs % 86400)) -eq 0 ]; then
    _unit=4
  elif [ "$_secs" -ge 3600 ] && [ $((_secs % 3600)) -eq 0 ]; then
    _unit=3
  elif [ "$_secs" -ge 60 ] && [ $((_secs % 60)) -eq 0 ]; then
    _unit=2
  else
    _unit=1
  fi

  while :; do
    section "Срок жизни сессии PIN (сколько действует ввод PIN)" "PIN session lifetime (how long an entered PIN stays valid)"
    tui_select "$(pick 'Единица измерения' 'Unit')" \
      "$(pick 'Стрелки — выбор, Enter — подтвердить' 'Arrow keys move, Enter confirms')" "$_unit" <<EOF || true
1|$(pick 'секунды' 'seconds')||0
2|$(pick 'минуты' 'minutes')||0
3|$(pick 'часы' 'hours')||0
4|$(pick 'дни' 'days')||0
EOF
    case "${TUI_RESULT:-$_unit}" in
      1|2|3|4) _unit=${TUI_RESULT:-$_unit} ;;
      *) warn2 "Выберите 1-4" "Choose 1-4"; continue ;;
    esac
    case "$_unit" in
      1) _value=$_secs ;;
      2) _value=$((_secs / 60)); [ "$_value" -ge 1 ] || _value=1 ;;
      3) _value=$((_secs / 3600)); [ "$_value" -ge 1 ] || _value=1 ;;
      4) _value=$((_secs / 86400)); [ "$_value" -ge 1 ] || _value=1 ;;
    esac
    ask2 "  Значение [$_value]: " "  Value [$_value]: " "$_value"
    case "$ANSWER" in
      ''|*[!0-9]*) warn2 "Нужно целое число" "Enter a whole number"; continue ;;
    esac
    _value=$ANSWER
    if [ "$_value" -le 0 ]; then
      warn2 "Значение должно быть больше нуля" "The value must be greater than zero"
      continue
    fi
    case "$_unit" in
      1) PIN_SESSION_SECONDS=$_value ;;
      2) PIN_SESSION_SECONDS=$((_value * 60)) ;;
      3) PIN_SESSION_SECONDS=$((_value * 3600)) ;;
      4) PIN_SESSION_SECONDS=$((_value * 86400)) ;;
    esac
    break
  done

  if [ "$PIN_SESSION_SECONDS" -lt 60 ]; then
    warn2 "Очень короткая сессия: $PIN_SESSION_SECONDS сек." "Very short session: $PIN_SESSION_SECONDS s"
  fi
  log2 "Сессия PIN: $(format_duration "$PIN_SESSION_SECONDS") ($PIN_SESSION_SECONDS сек)" "PIN session: $(format_duration "$PIN_SESSION_SECONDS") ($PIN_SESSION_SECONDS s)"
}

disable_gateway() {
  GATEWAY_ENABLED="0"
  GATEWAY_MODE="selected"
  GATEWAY_INDEXERS=""
  GATEWAY_HOSTS=""
  GATEWAY_UPSTREAM=""
  GATEWAY_HOST=""
  GATEWAY_PORT=""
  GATEWAY_USER=""
  GATEWAY_PASS=""
  GATEWAY_TORRSERVER="0"
  GATEWAY_MEDIA_API="0"
  GATEWAY_KILL_SWITCH="0"
  TS_PROXYURL=""
  TS_PROXYMODE="tracker"
  MEDIA_API_PROXY=""
}

gateway_summary() {
  if [ "$GATEWAY_ENABLED" != "1" ]; then
    kv2 "$(pick 'Gateway:' 'Gateway:')" "$(pick 'Gateway:' 'Gateway:')" \
      "$(pick 'выключен' 'disabled')"
    return 0
  fi
  [ -n "$GATEWAY_UPSTREAM" ] || GATEWAY_UPSTREAM=$(build_upstream_url)
  kv2 "Адрес прокси:" "Proxy URL:" "$GATEWAY_UPSTREAM"
  if [ "$GATEWAY_MODE" = "all" ]; then
    kv2 "Индексы:" "Indexers:" "$(pick 'все' 'all')"
  else
    kv2 "Индексы:" "Indexers:" \
      "${GATEWAY_INDEXERS:-$(pick 'будут выбраны после запуска Jackett' 'chosen after Jackett starts')}"
  fi
  if [ "$GATEWAY_TORRSERVER" = "1" ]; then _gw_ts=$(pick 'да' 'yes'); else _gw_ts=$(pick 'нет' 'no'); fi
  kv2 "TorrServer:" "TorrServer:" "$_gw_ts"
  if [ "$GATEWAY_MEDIA_API" = "1" ]; then _gw_api=$(pick 'да' 'yes'); else _gw_api=$(pick 'нет' 'no'); fi
  kv2 "media-api:" "media-api:" "$_gw_api"
  if [ "$GATEWAY_KILL_SWITCH" = "1" ]; then _gw_kill=$(pick 'да (при сбое gateway торрент-трафик блокируется)' 'yes (torrent traffic is blocked if the gateway is down)'); else _gw_kill=$(pick 'нет' 'no'); fi
  kv2 "Kill switch:" "Kill switch:" "$_gw_kill"
  kv2 "Таймаут:" "Timeout:" "${GATEWAY_TIMEOUT:-20}s"
  [ -n "${GATEWAY_BYPASS:-}" ] && \
    kv2 "Напрямую:" "Direct:" "$GATEWAY_BYPASS"
  return 0
}

ask_gateway() {
  if [ "$NONINTERACTIVE" = "1" ]; then
    return 0
  fi

  if [ "$GATEWAY_ENABLED" = "1" ]; then
    section "Gateway/прокси" "Gateway/proxy"
    gateway_summary
    printf '\n'
    tui_select "$(pick 'Gateway уже настроен' 'The gateway is already configured')" \
      "$(pick 'Можно оставить, изменить или полностью отключить.' 'Keep it, change it, or disable it completely.')" "1" <<EOF || true
1|$(pick 'Оставить как есть' 'Keep as is')|$(pick 'Ничего не менять' 'Do not change anything')|0
2|$(pick 'Изменить настройки' 'Change the settings')|$(pick 'Тип, адрес, вход, индексы, TorrServer, media-api' 'Type, address, login, indexers, TorrServer, media-api')|0
3|$(pick 'Отключить gateway' 'Disable the gateway')|$(pick 'Ходить к индексам напрямую' 'Connect to indexers directly')|0
EOF
    case "${TUI_RESULT:-1}" in
      2|c|C|change|изменить|Изменить) ;;
      3|d|D|disable|off|отключить|Отключить)
        disable_gateway
        log2 "Gateway отключён; запросы идут напрямую" "Gateway disabled; requests go directly"
        return 0
        ;;
      *) return 0 ;;
    esac
  else
    lprintf '\n  Gateway/прокси — это необязательный посредник между Jackett и трекерами.\n' \
      '\n  A gateway/proxy is an optional middleman between Jackett and trackers.\n'
    lprintf '  Он нужен, если трекеры доступны только через VPN или другой прокси.\n' \
      '  It is useful when trackers are reachable only through a VPN or another proxy.\n'
    lprintf '  Без gateway запросы идут напрямую — это обычный режим.\n\n' \
      '  Without a gateway requests go directly - this is the normal mode.\n\n'
    tui_select "$(pick 'Использовать gateway/прокси?' 'Use a gateway/proxy?')" \
      "$(pick 'Можно включить сейчас или позже в меню настроек.' 'You can enable it now or later in the settings menu.')" "1" <<EOF || true
1|$(pick 'Не использовать gateway' 'Do not use a gateway')|$(pick 'Запросы идут напрямую (рекомендуется по умолчанию)' 'Requests go directly (recommended default)')|0
2|$(pick 'Настроить gateway' 'Configure a gateway')|$(pick 'Указать тип, адрес и порт прокси' 'Set the proxy type, address and port')|0
EOF
    case "${TUI_RESULT:-1}" in
      2|c|C|configure|настроить|Настроить) ;;
      *)
        log2 "Gateway не используется" "Gateway is not used"
        return 0
        ;;
    esac
  fi

  GATEWAY_ENABLED="1"

  section "Тип gateway" "Gateway type"
  _gw_type_default=1
  case "$GATEWAY_TYPE" in
    socks5) _gw_type_default=2 ;;
    socks4) _gw_type_default=3 ;;
  esac
  tui_select "$(pick 'Тип прокси' 'Proxy type')" \
    "$(pick 'HTTP подходит для большинства VPN-клиентов; SOCKS5 — для Shadowsocks и подобных.' 'HTTP works with most VPN clients; SOCKS5 is for Shadowsocks and similar.')" "$_gw_type_default" <<EOF || true
1|HTTP/HTTPS|$(pick 'Обычный HTTP-прокси, поддерживает логин и пароль' 'A regular HTTP proxy with optional login')|0
2|SOCKS5|$(pick 'Shadowsocks, WireGuard-клиенты и подобные' 'Shadowsocks, WireGuard clients and similar')|0
3|SOCKS4|$(pick 'Старый SOCKS4/SOCKS4a' 'Legacy SOCKS4/SOCKS4a')|0
EOF
  case "${TUI_RESULT:-$_gw_type_default}" in
    2) GATEWAY_TYPE="socks5" ;;
    3) GATEWAY_TYPE="socks4" ;;
    *) GATEWAY_TYPE="http" ;;
  esac

  section "Куда отправлять трафик выбранных индексов" "Where to send traffic for the selected indexers"
  _where_default=1
  if [ -n "$GATEWAY_HOST" ]; then
    if ! list_local_addresses | grep -qxF "$GATEWAY_HOST"; then
      _where_default=2
    fi
  fi
  tui_select "$(pick 'Куда отправлять трафик?' 'Where should the traffic go?')" \
    "$(pick 'Стрелки — выбор, Enter — подтвердить' 'Arrow keys move, Enter confirms')" "$_where_default" <<EOF || true
1|$(pick 'Локальный адрес этой машины + порт прокси/VPN-клиента' 'A local address of this machine + the proxy/VPN client port')|$(pick 'Например, 192.168.2.91:1080' 'For example, 192.168.2.91:1080')|0
2|$(pick 'Отдельный (удалённый) gateway host:port' 'A separate (remote) gateway host:port')|$(pick 'Другой сервер или роутер' 'Another server or router')|0
EOF
  _where=${TUI_RESULT:-$_where_default}

  if [ "$_where" = "2" ]; then
    while :; do
      ask2 "  Адрес gateway (host или host:port): " "  Gateway address (host or host:port): " "$GATEWAY_HOST"
      GATEWAY_HOST=$ANSWER
      case "$GATEWAY_HOST" in
        *://*) GATEWAY_HOST=$(printf '%s' "$GATEWAY_HOST" | sed 's|^[a-zA-Z0-9+.-]*://||') ;;
      esac
      _inline_port=""
      case "$GATEWAY_HOST" in
        *:*) _inline_port=$(printf '%s' "$GATEWAY_HOST" | sed 's/.*://'); GATEWAY_HOST=$(printf '%s' "$GATEWAY_HOST" | sed 's/:.*//') ;;
      esac
      if [ -n "$_inline_port" ]; then
        GATEWAY_PORT="$_inline_port"
      else
        ask2 "  Порт gateway: " "  Gateway port: " "${GATEWAY_PORT:-1080}"
        GATEWAY_PORT=$ANSWER
      fi
      if [ -n "$GATEWAY_HOST" ] && valid_port "$GATEWAY_PORT"; then
        break
      fi
      warn2 "Нужны адрес и порт" "Address and port are required"
    done
  else
    _addr_list=$(list_local_addresses | sed '/^[[:space:]]*$/d' | awk '!seen[$0]++')
    if [ -n "$_addr_list" ]; then
      lprintf '\n  Сетевые адреса этой машины:\n' '\n  Network addresses of this machine:\n'
      _n=0
      while IFS= read -r _addr; do
        _n=$((_n + 1))
        printf '    %2d) %s\n' "$_n" "$_addr"
      done <<EOF
$_addr_list
EOF
      printf '\n'
    fi
    _default_host="$GATEWAY_HOST"
    [ -n "$_default_host" ] || _default_host=$(printf '%s\n' "$_addr_list" | head -n 1)
    [ -n "$_default_host" ] || _default_host="$LAN_IP"
    ask2 "  Адрес локального прокси (номер или адрес) [$_default_host]: " "  Local proxy address (number or address) [$_default_host]: " "$_default_host"
    _pick=$ANSWER
    case "$_pick" in
      ''|*[!0-9]*) GATEWAY_HOST=$_pick ;;
      *)
        GATEWAY_HOST=$(printf '%s\n' "$_addr_list" | sed -n "${_pick}p")
        [ -n "$GATEWAY_HOST" ] || GATEWAY_HOST=$_default_host
        ;;
    esac
    while :; do
      ask2 "  Порт локального прокси/VPN-клиента [${GATEWAY_PORT:-1080}]: " "  Local proxy/VPN client port [${GATEWAY_PORT:-1080}]: " "${GATEWAY_PORT:-1080}"
      GATEWAY_PORT=$ANSWER
      valid_port "$GATEWAY_PORT" && break
      warn2 "Некорректный порт" "Invalid port"
    done
  fi

  case "$GATEWAY_HOST" in
    127.*|localhost|::1|"[::1]")
      warn2 "Контейнер не увидит loopback этой машины; заменяю $GATEWAY_HOST на $LAN_IP" "The container cannot reach this machine's loopback; replacing $GATEWAY_HOST with $LAN_IP"
      GATEWAY_HOST="$LAN_IP"
      ;;
  esac

  ask2 "  Логин gateway (необязательно): " "  Gateway username (optional): " "$GATEWAY_USER"
  GATEWAY_USER=$ANSWER
  if [ -n "$GATEWAY_USER" ]; then
    ask_secret2 "  Пароль gateway (необязательно): " "  Gateway password (optional): " ""
    GATEWAY_PASS=$ANSWER
  else
    GATEWAY_PASS=""
  fi

  _gw_all_default="n"
  [ "$GATEWAY_MODE" = "all" ] && _gw_all_default="y"
  if confirm2 "  Применять gateway ко всем индексерам?" "  Apply the gateway to all indexers?" "$_gw_all_default"; then
    GATEWAY_MODE="all"
    GATEWAY_INDEXERS=""
  else
    GATEWAY_MODE="selected"
    if [ -n "$(list_indexers)" ]; then
      select_gateway_indexers
    else
      GATEWAY_INDEXERS=""
      log2 "Индексы ещё не добавлены; выберем их после запуска Jackett." "Indexers are not added yet; you will choose them after Jackett starts."
    fi
  fi

  GATEWAY_UPSTREAM=$(build_upstream_url)
  TS_PROXYURL="$GATEWAY_UPSTREAM"
  TS_PROXYMODE="tracker"

  _gw_ts_default="n"
  [ "$GATEWAY_TORRSERVER" = "1" ] && _gw_ts_default="y"
  if confirm2 "  Применить gateway к TorrServer (tracker-трафик)?" "  Apply the gateway to TorrServer (tracker traffic)?" "$_gw_ts_default"; then
    GATEWAY_TORRSERVER="1"
  else
    GATEWAY_TORRSERVER="0"
    TS_PROXYURL=""
    TS_PROXYMODE="tracker"
  fi

  _gw_api_default="n"
  [ "$GATEWAY_MEDIA_API" = "1" ] && _gw_api_default="y"
  MEDIA_API_PROXY=""
  GATEWAY_MEDIA_API="0"
  if [ "$GATEWAY_TYPE" = "http" ]; then
    if confirm2 "  Применить gateway к прямым запросам media-api?" "  Apply the gateway to media-api direct requests?" "$_gw_api_default"; then
      GATEWAY_MEDIA_API="1"
      MEDIA_API_PROXY="$GATEWAY_UPSTREAM"
    fi
  else
    warn2 "media-api без сторонних библиотек умеет только HTTP-прокси; для SOCKS он не настраивается." "media-api uses only the standard library and supports HTTP proxies only; SOCKS is not configured for it."
  fi

  _gw_kill_default="n"
  [ "$GATEWAY_KILL_SWITCH" = "1" ] && _gw_kill_default="y"
  if confirm2 \
    "  Включить kill switch: блокировать торрент-трафик, если gateway недоступен?" \
    "  Enable the kill switch: block torrent traffic if the gateway is down?" \
    "$_gw_kill_default"; then
    GATEWAY_KILL_SWITCH="1"
    # Streaming (TorrServer) and downloads (qBittorrent) go through the local
    # dispatcher.  It fails closed when the upstream is missing or down, so a
    # VPN drop cannot leak the real address.
    GATEWAY_TORRSERVER="1"
    TS_PROXYURL="http://gateway-proxy:8123"
    TS_PROXYMODE="full"
    if [ "$GATEWAY_MEDIA_API" != "1" ] && [ "$GATEWAY_TYPE" = "http" ]; then
      GATEWAY_MEDIA_API="1"
      MEDIA_API_PROXY="$GATEWAY_UPSTREAM"
    fi
  else
    GATEWAY_KILL_SWITCH="0"
    if [ "$GATEWAY_TORRSERVER" = "1" ]; then
      TS_PROXYURL="$GATEWAY_UPSTREAM"
      TS_PROXYMODE="tracker"
    fi
  fi

  section "Дополнительно" "Advanced"
  ask2 "  Таймаут подключения, секунды [${GATEWAY_TIMEOUT:-20}]: " "  Connection timeout, seconds [${GATEWAY_TIMEOUT:-20}]: " "${GATEWAY_TIMEOUT:-20}"
  case "$ANSWER" in
    ''|*[!0-9]*) GATEWAY_TIMEOUT="${GATEWAY_TIMEOUT:-20}" ;;
    *)
      if [ "$ANSWER" -ge 1 ] && [ "$ANSWER" -le 600 ]; then
        GATEWAY_TIMEOUT="$ANSWER"
      else
        warn2 "Таймаут должен быть от 1 до 600 секунд, оставляю ${GATEWAY_TIMEOUT:-20}" \
          "The timeout must be between 1 and 600 seconds, keeping ${GATEWAY_TIMEOUT:-20}"
        GATEWAY_TIMEOUT="${GATEWAY_TIMEOUT:-20}"
      fi
      ;;
  esac
  lprintf '  Хосты, которые всегда идут напрямую, через запятую.\n' \
    '  Hosts that always go directly, comma-separated.\n'
  lprintf '  Пусто — только внутренние сервисы (Jackett, TorrServer, qBittorrent и т.д.).\n' \
    '  Empty means only internal services (Jackett, TorrServer, qBittorrent, etc.).\n'
  ask2 "  Напрямую [$GATEWAY_BYPASS]: " "  Direct hosts [$GATEWAY_BYPASS]: " "$GATEWAY_BYPASS"
  GATEWAY_BYPASS=$ANSWER

  GATEWAY_UPSTREAM=$(build_upstream_url)
  printf '\n'
  section "Проверьте настройки gateway" "Check the gateway settings"
  gateway_summary
  printf '\n'
  if ! confirm2 "  Всё верно?" "  Is this correct?" "y"; then
    lprintf '  Открываю настройки gateway заново.\n' '  Opening the gateway settings again.\n'
    ask_gateway
  fi
  return 0
}

fresh_questionnaire() {
  clear_screen
  section "Установка с нуля" "Fresh install"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  case "$ROOT" in
    /*) ;;
    *) die2 "Нужен абсолютный путь" "An absolute path is required" ;;
  esac

  ask_server_ip

  ask2 "Часовой пояс [$TZ_DEFAULT]: " "Time zone [$TZ_DEFAULT]: " "$TZ_DEFAULT"
  TZ_DEFAULT=$ANSWER

  if confirm2 "Установить Jellyfin (опционально)?" "Install Jellyfin (optional)?"; then
    INSTALL_JELLYFIN="1"
  else
    INSTALL_JELLYFIN="0"
  fi
  ask_ports
  ask_external_addresses
  ask_external_slugs

  MOVIES_DIR="$ROOT/content/movies"
  SERIES_DIR="$ROOT/content/series"
  MUSIC_DIR="$ROOT/content/music"
  INCOMING_DIR="$ROOT/content/.incoming"
  ask2 "Папка фильмов [$MOVIES_DIR]: " "Movies directory [$MOVIES_DIR]: " "$MOVIES_DIR"
  MOVIES_DIR=$ANSWER
  ask2 "Папка сериалов [$SERIES_DIR]: " "Series directory [$SERIES_DIR]: " "$SERIES_DIR"
  SERIES_DIR=$ANSWER
  ask2 "Папка музыки [$MUSIC_DIR]: " "Music directory [$MUSIC_DIR]: " "$MUSIC_DIR"
  MUSIC_DIR=$ANSWER

  ask2 "Логин qBittorrent [$QBT_USER]: " "qBittorrent username [$QBT_USER]: " "$QBT_USER"
  QBT_USER=$ANSWER
  _generated=$(rand_hex)
  ask_secret2 "Пароль qBittorrent [сгенерировать]: " "qBittorrent password [generate]: " ""
  if [ -n "$ANSWER" ]; then
    QBT_PASS=$ANSWER
  else
    QBT_PASS=$_generated
    log2 "Сгенерирован пароль qBittorrent: $QBT_PASS" "Generated qBittorrent password: $QBT_PASS"
  fi

  ask_jackett_admin_password

  lprintf '\n  PIN — это код для подтверждения скачивания и удаления файлов в Lampa.\n' '\n  The PIN confirms downloads and file deletion in Lampa.\n'
  lprintf '  Он должен состоять из 4-12 цифр; храните его отдельно от медиатеки.\n' '  It must contain 4-12 digits; keep it separate from the media library.\n\n'
  _pin=$(rand_pin)
  while :; do
    ask2 "PIN для скачивания, только цифры [$_pin]: " "Download PIN, digits only [$_pin]: " ""
    if [ -z "$ANSWER" ]; then
      DOWNLOAD_PIN=$_pin
    else
      DOWNLOAD_PIN=$ANSWER
    fi
    if valid_pin "$DOWNLOAD_PIN"; then
      break
    fi
    warn2 "PIN должен состоять из 4-12 цифр" "The PIN must contain 4-12 digits"
  done

  ask_pin_policy
  ask_pin_session

  step_gateway
  step_killswitch

  # Indexers are chosen after Jackett starts, from its live catalogue: the
  # installer prints the list and asks for numbers.  Meta-search stays in
  # "Change settings only" so a fresh install has no extra URLs.
}

load_existing_settings() {
  # Keep an existing Jellyfin container enabled when reconfiguring.
  INSTALL_JELLYFIN="0"
  QBT_USER_OLD=""
  QBT_PASS_OLD=""
  if command -v docker >/dev/null 2>&1 && \
     docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx jellyfin; then
    INSTALL_JELLYFIN="1"
  fi

  _envfile="/etc/default/media-api"
  _api_port=$(env_get "$_envfile" MEDIA_API_PORT)
  [ -n "$_api_port" ] && MEDIA_API_PORT="$_api_port"
  _jackett_port=$(env_get "$_envfile" JACKETT_BASE | sed 's|.*:||')
  [ -n "$_jackett_port" ] && JACKETT_PORT="$_jackett_port"
  _ts_port=$(env_get "$_envfile" TORRSERVER_BASE | sed 's|.*:||')
  [ -n "$_ts_port" ] && TORRSERVER_PORT="$_ts_port"
  _qbt_port=$(env_get "$_envfile" QBT_BASE | sed 's|.*:||')
  [ -n "$_qbt_port" ] && QBITTORRENT_PORT="$_qbt_port"

  _compose_env="$ROOT/.env"
  _lampa_port=$(env_get "$_compose_env" LAMPA_PORT)
  [ -n "$_lampa_port" ] && LAMPA_PORT="$_lampa_port"
  _jellyfin_port=$(env_get "$_compose_env" JELLYFIN_PORT)
  [ -n "$_jellyfin_port" ] && JELLYFIN_PORT="$_jellyfin_port"
  _movies=$(env_get "$_compose_env" MOVIES_PATH)
  [ -n "$_movies" ] && MOVIES_DIR="$_movies"
  _series=$(env_get "$_compose_env" SERIES_PATH)
  [ -n "$_series" ] && SERIES_DIR="$_series"
  _music=$(env_get "$_compose_env" MUSIC_PATH)
  [ -n "$_music" ] && MUSIC_DIR="$_music"
  _incoming=$(env_get "$_envfile" INCOMING_DIR)
  [ -n "$_incoming" ] && INCOMING_DIR="$_incoming"
  [ -n "$INCOMING_DIR" ] || INCOMING_DIR="$ROOT/content/.incoming"
  _meta=$(env_get "$_envfile" META_SEARCH_BASE)
  [ -n "$_meta" ] && META_SEARCH_BASE="$_meta"
  _meta_name=$(env_get "$_envfile" META_SEARCH_NAME)
  [ -n "$_meta_name" ] && META_SEARCH_NAME="$_meta_name"

  _ks_route=$(env_get "$_compose_env" KILLSWITCH_ROUTE)
  [ -n "$_ks_route" ] && KILLSWITCH_ROUTE="$_ks_route"
  _ks_gateway=$(env_get "$_compose_env" KILLSWITCH_GATEWAY)
  [ -n "$_ks_gateway" ] && KILLSWITCH_GATEWAY="$_ks_gateway"
  _ks_subnet=$(env_get "$_compose_env" TORRENT_SUBNET)
  [ -n "$_ks_subnet" ] && TORRENT_SUBNET="$_ks_subnet"
  _ks_lan=$(env_get "$_compose_env" KILLSWITCH_LAN_SUBNET)
  [ -n "$_ks_lan" ] && KILLSWITCH_LAN_SUBNET="$_ks_lan"
  _ks_peer=$(env_get "$_compose_env" KILLSWITCH_PEER_PORT)
  [ -n "$_ks_peer" ] && KILLSWITCH_PEER_PORT="$_ks_peer"

  INDEXER_ALLOWLIST=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  INDEXER_PRIORITY=$(env_get "$_envfile" INDEXER_PRIORITY)
  [ -n "$INDEXER_PRIORITY" ] || INDEXER_PRIORITY="$INDEXER_ALLOWLIST"

  _secrets="$ROOT/secrets/secrets.json"
  if [ -f "$_secrets" ]; then
    QBT_USER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("qbittorrent_user") or "admin")' "$_secrets" 2>/dev/null || echo admin)
    QBT_PASS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("qbittorrent_password") or "")' "$_secrets" 2>/dev/null || echo "")
    JACKETT_ADMIN_PASS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("jackett_admin_password") or "")' "$_secrets" 2>/dev/null || true)
    JACKETT_ADMIN_MODE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("jackett_admin_password_mode") or "")' "$_secrets" 2>/dev/null || true)
    JACKETT_ADMIN_PASS_OLD="$JACKETT_ADMIN_PASS"
    if [ -z "$JACKETT_ADMIN_MODE" ]; then
      if [ -n "$JACKETT_ADMIN_PASS" ]; then
        JACKETT_ADMIN_MODE="generated"
      else
        # An older install has no Jackett password yet.  Generate one now and
        # persist it, so even "update only" secures Jackett.
        JACKETT_ADMIN_MODE="generated"
        JACKETT_ADMIN_PASS=$(rand_hex)
        save_jackett_admin_password "$ROOT" || true
        log2 "Сгенерирован пароль администратора Jackett: $JACKETT_ADMIN_PASS" \
          "Generated Jackett admin password: $JACKETT_ADMIN_PASS"
      fi
    elif [ "$JACKETT_ADMIN_MODE" != "none" ] && [ -z "$JACKETT_ADMIN_PASS" ]; then
      JACKETT_ADMIN_MODE="generated"
      JACKETT_ADMIN_PASS=$(rand_hex)
      save_jackett_admin_password "$ROOT" || true
      log2 "Сгенерирован пароль администратора Jackett: $JACKETT_ADMIN_PASS" \
        "Generated Jackett admin password: $JACKETT_ADMIN_PASS"
    fi
    DOWNLOAD_PIN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("download_pin") or "")' "$_secrets" 2>/dev/null || echo "")
    _cur_max=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pin_max_attempts", 3))' "$_secrets" 2>/dev/null || echo 3)
    _cur_lock=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pin_lockout_seconds", 18000))' "$_secrets" 2>/dev/null || echo 18000)
    _cur_session=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pin_session_seconds", 43200))' "$_secrets" 2>/dev/null || echo 43200)
    PIN_MAX_ATTEMPTS=${_cur_max:-3}
    PIN_LOCKOUT_SECONDS=${_cur_lock:-18000}
    PIN_SESSION_SECONDS=${_cur_session:-43200}
    QBT_USER_OLD="$QBT_USER"
    QBT_PASS_OLD="$QBT_PASS"
  fi

  # The real upstream now lives in gateway.env; Jackett only points at the
  # local dispatcher, so its ServerConfig no longer carries the upstream.
  GATEWAY_ENABLED="0"
  GATEWAY_MODE="selected"
  GATEWAY_INDEXERS=""
  GATEWAY_HOSTS=""
  GATEWAY_UPSTREAM=""
  GATEWAY_TYPE="http"
  GATEWAY_HOST=""
  GATEWAY_PORT=""
  GATEWAY_USER=""
  GATEWAY_PASS=""
  GATEWAY_TORRSERVER="0"
  GATEWAY_MEDIA_API="0"
  GATEWAY_KILL_SWITCH="0"
  GATEWAY_TIMEOUT="${GATEWAY_TIMEOUT:-20}"
  GATEWAY_BYPASS="${GATEWAY_BYPASS:-}"
  _gfile="$ROOT/secrets/gateway.env"
  if [ -f "$_gfile" ]; then
    _g_upstream=$(env_get "$_gfile" GATEWAY_UPSTREAM)
    if [ -n "$_g_upstream" ]; then
      GATEWAY_ENABLED="1"
      GATEWAY_UPSTREAM="$_g_upstream"
      GATEWAY_MODE=$(env_get "$_gfile" GATEWAY_MODE)
      [ -n "$GATEWAY_MODE" ] || GATEWAY_MODE="selected"
      GATEWAY_HOSTS=$(env_get "$_gfile" GATEWAY_HOSTS)
      _g_timeout=$(env_get "$_gfile" GATEWAY_CONNECT_TIMEOUT)
      [ -n "$_g_timeout" ] && GATEWAY_TIMEOUT="$_g_timeout"
      GATEWAY_BYPASS=$(env_get "$_gfile" GATEWAY_BYPASS)
      GATEWAY_KILL_SWITCH=$(env_get "$_gfile" GATEWAY_KILL_SWITCH)
      [ -n "$GATEWAY_KILL_SWITCH" ] || GATEWAY_KILL_SWITCH="0"
      GATEWAY_TYPE=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).scheme or "http")' "$_g_upstream")
      GATEWAY_HOST=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).hostname or "")' "$_g_upstream")
      GATEWAY_PORT=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).port or "")' "$_g_upstream")
      GATEWAY_USER=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.unquote(urllib.parse.urlsplit(sys.argv[1]).username or ""))' "$_g_upstream")
      GATEWAY_PASS=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.unquote(urllib.parse.urlsplit(sys.argv[1]).password or ""))' "$_g_upstream")
      GATEWAY_INDEXERS=$(indexers_for_hosts "$GATEWAY_HOSTS")
    fi
  fi

  # Migration: older releases wrote the upstream straight into Jackett.
  # Keep that proxy instead of silently disabling it on the first re-run.
  if [ "$GATEWAY_ENABLED" = "0" ]; then
    _jconf="$ROOT/jackett/config/Jackett/ServerConfig.json"
    if [ -f "$_jconf" ]; then
      _ptype=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ProxyType", -1))' "$_jconf" 2>/dev/null || echo -1)
      _phost=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ProxyUrl") or "")' "$_jconf" 2>/dev/null || echo "")
      _pport=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ProxyPort") or "")' "$_jconf" 2>/dev/null || echo "")
      if [ "$_ptype" != "-1" ] && [ -n "$_phost" ] && [ "$_phost" != "gateway-proxy" ]; then
        GATEWAY_ENABLED="1"
        GATEWAY_MODE="all"
        GATEWAY_HOST="$_phost"
        GATEWAY_PORT="$_pport"
        case "$_ptype" in
          1) GATEWAY_TYPE="socks4" ;;
          2) GATEWAY_TYPE="socks5" ;;
          *) GATEWAY_TYPE="http" ;;
        esac
        GATEWAY_USER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ProxyUsername") or "")' "$_jconf" 2>/dev/null || echo "")
        GATEWAY_PASS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ProxyPassword") or "")' "$_jconf" 2>/dev/null || echo "")
        GATEWAY_UPSTREAM=$(build_upstream_url)
        log2 "Найден старый глобальный прокси Jackett: $GATEWAY_UPSTREAM" "Found the old global Jackett proxy: $GATEWAY_UPSTREAM"
      fi
    fi
  fi

  # The L3 route and the proxy kill switch are alternatives.  Keep the
  # indexer proxy, but do not make it fail closed when L3 routing is active.
  if [ "${KILLSWITCH_ROUTE:-0}" = "1" ]; then
    GATEWAY_KILL_SWITCH="0"
  fi

  TS_PROXYMODE=$(env_get "$ROOT/.env" TS_PROXYMODE)
  [ -n "$TS_PROXYMODE" ] || TS_PROXYMODE="tracker"
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    TS_PROXYURL=$(env_get "$ROOT/.env" TS_PROXYURL)
    [ -n "$TS_PROXYURL" ] && GATEWAY_TORRSERVER="1"
    MEDIA_API_PROXY=$(env_get "$_envfile" HTTP_PROXY)
    [ -n "$MEDIA_API_PROXY" ] && GATEWAY_MEDIA_API="1"
  else
    TS_PROXYURL=""
    MEDIA_API_PROXY=""
  fi

  load_external_addresses
  load_external_slugs
}

step_server_ip() {
  _ssi_default=$LAN_IP
  if [ -z "$_ssi_default" ]; then
    _ssi_default=$(normalize_server_ip "$(env_get "/etc/default/media-api" JACKETT_PUBLIC)")
  fi
  [ -n "$_ssi_default" ] || _ssi_default=$(detect_ip)
  ask_server_ip "$_ssi_default"
}

step_external() {
  ask_external_addresses
  ask_external_slugs
}

step_ports() {
  log2 "Порты: Lampa=$LAMPA_PORT media-api=$MEDIA_API_PORT TorrServer=$TORRSERVER_PORT Jackett=$JACKETT_PORT qBittorrent=$QBITTORRENT_PORT" "Ports: Lampa=$LAMPA_PORT media-api=$MEDIA_API_PORT TorrServer=$TORRSERVER_PORT Jackett=$JACKETT_PORT qBittorrent=$QBITTORRENT_PORT"
  ask_ports
}

step_directories() {
  log2 "Папки: фильмы=$MOVIES_DIR сериалы=$SERIES_DIR музыка=$MUSIC_DIR" "Directories: movies=$MOVIES_DIR series=$SERIES_DIR music=$MUSIC_DIR"
  ask2 "Папка фильмов [$MOVIES_DIR]: " "Movies directory [$MOVIES_DIR]: " "$MOVIES_DIR"
  MOVIES_DIR=$ANSWER
  ask2 "Папка сериалов [$SERIES_DIR]: " "Series directory [$SERIES_DIR]: " "$SERIES_DIR"
  SERIES_DIR=$ANSWER
  ask2 "Папка музыки [$MUSIC_DIR]: " "Music directory [$MUSIC_DIR]: " "$MUSIC_DIR"
  MUSIC_DIR=$ANSWER
}

step_qbt() {
  if [ -f "$_secrets" ]; then
    ask2 "Логин qBittorrent [$QBT_USER]: " "qBittorrent username [$QBT_USER]: " "$QBT_USER"
    QBT_USER=$ANSWER
    ask_secret2 "Новый пароль qBittorrent (пусто = сохранить): " "New qBittorrent password (empty = keep): " ""
    [ -n "$ANSWER" ] && QBT_PASS=$ANSWER
    return 0
  fi
  _generated=$(rand_hex)
  ask2 "Логин qBittorrent [$QBT_USER]: " "qBittorrent username [$QBT_USER]: " "$QBT_USER"
  QBT_USER=$ANSWER
  ask_secret2 "Пароль qBittorrent [сгенерировать]: " "qBittorrent password [generate]: " ""
  if [ -n "$ANSWER" ]; then
    QBT_PASS=$ANSWER
  else
    QBT_PASS=$_generated
    log2 "Сгенерирован пароль qBittorrent: $QBT_PASS" "Generated qBittorrent password: $QBT_PASS"
  fi
}

# Jackett's admin password can be generated, typed by the operator, or turned
# off.  The choice is an explicit menu: a hidden prompt with a magic word
# would be unclear, and typing "none" blindly is easy to get wrong.
ask_jackett_admin_password() {
  if [ -n "${LAMPA_JACKETT_ADMIN_PASSWORD:-}" ]; then
    case "$LAMPA_JACKETT_ADMIN_PASSWORD" in
      none|None|NONE|no|No|off|Off|disable|disabled|без|нет)
        JACKETT_ADMIN_PASS=""
        JACKETT_ADMIN_MODE="none"
        log2 "Jackett без пароля администратора (из окружения)" \
          "Jackett without an admin password (from the environment)"
        ;;
      *)
        JACKETT_ADMIN_PASS="$LAMPA_JACKETT_ADMIN_PASSWORD"
        JACKETT_ADMIN_MODE="manual"
        log2 "Задан свой пароль администратора Jackett (из окружения)" \
          "Using a manual Jackett admin password (from the environment)"
        ;;
    esac
    return 0
  fi

  lprintf '\n  Jackett — веб-интерфейс для индексов (трекеров).\n' \
    '\n  Jackett is the web UI for indexers (trackers).\n'
  lprintf '  Пароль администратора защищает его настройки и ваши аккаунты трекеров.\n' \
    '  Its admin password protects the settings and your tracker accounts.\n'
  lprintf '  По умолчанию пароль генерируется и попадает в файл с паролями.\n' \
    '  By default a password is generated and written to the credentials file.\n'
  lprintf '  Можно ввести свой пароль или оставить вход без пароля.\n\n' \
    '  You can enter your own password or leave the login without a password.\n\n'

  if [ "$NONINTERACTIVE" = "1" ]; then
    JACKETT_ADMIN_PASS=$(rand_hex)
    JACKETT_ADMIN_MODE="generated"
    return 0
  fi

  tui_select "$(pick 'Пароль администратора Jackett' 'Jackett admin password')" \
    "$(pick 'Выберите режим. Пароль можно изменить позже в меню настроек.' 'Choose a mode. You can change it later in the settings menu.')" "1" <<EOF || true
1|$(pick 'Сгенерировать пароль' 'Generate a password')|$(pick 'Рекомендуется: случайный пароль в файле с паролями' 'Recommended: a random password in the credentials file')|0
2|$(pick 'Ввести свой пароль' 'Enter my own password')|$(pick 'Вы вводите пароль вручную' 'You type the password yourself')|0
3|$(pick 'Без пароля' 'No password')|$(pick 'Вход в Jackett без пароля (менее безопасно)' 'Jackett login without a password (less secure)')|0
EOF
  case "${TUI_RESULT:-1}" in
    2|m|M|manual|Manual|свой|Свой)
      while :; do
        ask_secret2 "Пароль администратора Jackett: " "Jackett admin password: " ""
        [ -n "$ANSWER" ] && break
        warn2 "Пароль не может быть пустым. Выберите «Без пароля», чтобы отключить его." "The password cannot be empty. Choose \"No password\" to disable it."
      done
      JACKETT_ADMIN_PASS=$ANSWER
      JACKETT_ADMIN_MODE="manual"
      ;;
    3|n|N|none|None|no|No|без|Без)
      JACKETT_ADMIN_PASS=""
      JACKETT_ADMIN_MODE="none"
      log2 "Jackett будет открываться без пароля администратора" \
        "Jackett will open without an admin password"
      ;;
    *)
      JACKETT_ADMIN_PASS=$(rand_hex)
      JACKETT_ADMIN_MODE="generated"
      log2 "Сгенерирован пароль администратора Jackett: $JACKETT_ADMIN_PASS" \
        "Generated Jackett admin password: $JACKETT_ADMIN_PASS"
      ;;
  esac
}

step_jackett_password() {
  case "$JACKETT_ADMIN_MODE" in
    none) log2 "Сейчас: Jackett без пароля администратора" "Current: Jackett without an admin password" ;;
    manual) log2 "Сейчас: свой пароль администратора Jackett" "Current: a manually set Jackett admin password" ;;
    *) log2 "Сейчас: сгенерированный пароль администратора Jackett" "Current: a generated Jackett admin password" ;;
  esac
  [ "$NONINTERACTIVE" = "1" ] && return 0

  tui_select "$(pick 'Пароль администратора Jackett' 'Jackett admin password')" \
    "$(pick 'Оставьте как есть или выберите новый режим.' 'Keep the current mode or choose a new one.')" "1" <<EOF || true
1|$(pick 'Оставить как есть' 'Keep as is')|$(pick 'Ничего не менять' 'Do not change anything')|0
2|$(pick 'Сгенерировать новый пароль' 'Generate a new password')|$(pick 'Случайный пароль; старый перестанет работать' 'A random password; the old one stops working')|0
3|$(pick 'Ввести свой пароль' 'Enter my own password')|$(pick 'Вы вводите пароль вручную' 'You type the password yourself')|0
4|$(pick 'Убрать пароль' 'Remove the password')|$(pick 'Вход в Jackett без пароля' 'Jackett login without a password')|0
EOF
  case "${TUI_RESULT:-1}" in
    2)
      JACKETT_ADMIN_PASS=$(rand_hex)
      JACKETT_ADMIN_MODE="generated"
      log2 "Сгенерирован новый пароль администратора Jackett: $JACKETT_ADMIN_PASS" \
        "Generated a new Jackett admin password: $JACKETT_ADMIN_PASS"
      ;;
    3|m|M|manual|Manual|свой|Свой)
      while :; do
        ask_secret2 "Новый пароль администратора Jackett: " "New Jackett admin password: " ""
        [ -n "$ANSWER" ] && break
        warn2 "Пароль не может быть пустым" "The password cannot be empty"
      done
      JACKETT_ADMIN_PASS=$ANSWER
      JACKETT_ADMIN_MODE="manual"
      ;;
    4|n|N|none|None|no|No|без|Без)
      JACKETT_ADMIN_PASS=""
      JACKETT_ADMIN_MODE="none"
      log2 "Пароль администратора Jackett будет убран" "The Jackett admin password will be removed"
      ;;
  esac
}

step_pin() {
  if valid_pin "$DOWNLOAD_PIN"; then
    while :; do
      ask_secret2 "Новый PIN, только цифры (пусто = оставить текущий): " "New PIN, digits only (empty = keep current): " ""
      [ -n "$ANSWER" ] || return 0
      DOWNLOAD_PIN=$ANSWER
      valid_pin "$DOWNLOAD_PIN" && return 0
      warn2 "PIN должен состоять из 4-12 цифр" "The PIN must contain 4-12 digits"
    done
  fi
  _pin=$(rand_pin)
  while :; do
    ask2 "PIN для скачивания, только цифры [$_pin]: " "Download PIN, digits only [$_pin]: " ""
    DOWNLOAD_PIN=${ANSWER:-$_pin}
    valid_pin "$DOWNLOAD_PIN" && return 0
    warn2 "PIN должен состоять из 4-12 цифр" "The PIN must contain 4-12 digits"
  done
}

step_pin_policy() {
  ask_pin_policy
}

step_pin_session() {
  ask_pin_session
}

step_meta() {
  ask2 "URL мета-поиска (пусто = выключить) [$META_SEARCH_BASE]: " "Meta-search URL (empty = disable) [$META_SEARCH_BASE]: " "$META_SEARCH_BASE"
  META_SEARCH_BASE=$ANSWER
  if [ -n "$META_SEARCH_BASE" ]; then
    ask2 "Название мета-поиска [$META_SEARCH_NAME]: " "Meta-search name [$META_SEARCH_NAME]: " "$META_SEARCH_NAME"
    META_SEARCH_NAME=$ANSWER
  fi
}

step_gateway() {
  section "Gateway/прокси" "Gateway/proxy"
  gateway_summary
  printf '\n'
  ask_gateway
}

step_killswitch() {
  section "Kill switch: торрент-трафик через шлюз" "Kill switch: torrent traffic through a gateway"
  lprintf '  qBittorrent и TorrServer получают отдельную Docker-сеть, которая\n' \
    '  qBittorrent and TorrServer get a dedicated Docker network that is\n'
  lprintf '  маршрутизируется через VPN-роутер. Если роутер недоступен, торренты\n' \
    '  routed through the VPN router. If the router is down, torrents\n'
  lprintf '  блокируются и не выходят напрямую. Остальные сервисы не затрагиваются.\n\n' \
    '  are blocked instead of leaking. Other services are not affected.\n\n'

  _ks_default="n"
  [ "${KILLSWITCH_ROUTE:-0}" = "1" ] && _ks_default="y"
  if ! confirm2 \
    "  Включить L3 kill switch для торрентов?" \
    "  Enable the L3 kill switch for torrents?" \
    "$_ks_default"; then
    KILLSWITCH_ROUTE="0"
    log2 "L3 kill switch выключен" "The L3 kill switch is disabled"
    return 0
  fi

  KILLSWITCH_ROUTE="1"
  KILLSWITCH_GATEWAY="${KILLSWITCH_GATEWAY:-192.168.2.53}"
  while :; do
    ask2 "  IP шлюза/VPN-роутера [$KILLSWITCH_GATEWAY]: " \
      "  Gateway/VPN router IP [$KILLSWITCH_GATEWAY]: " "$KILLSWITCH_GATEWAY"
    _ks_gw=${ANSWER:-$KILLSWITCH_GATEWAY}
    if valid_ipv4_addr "$_ks_gw"; then
      KILLSWITCH_GATEWAY="$_ks_gw"
      break
    fi
    warn2 "Нужен IPv4-адрес шлюза" "Enter the gateway IPv4 address"
  done

  TORRENT_SUBNET="${TORRENT_SUBNET:-172.31.0.0/24}"
  while :; do
    ask2 "  Подсеть торрент-контейнеров [$TORRENT_SUBNET]: " \
      "  Torrent container subnet [$TORRENT_SUBNET]: " "$TORRENT_SUBNET"
    _ks_subnet=${ANSWER:-$TORRENT_SUBNET}
    if valid_cidr_addr "$_ks_subnet"; then
      TORRENT_SUBNET="$_ks_subnet"
      break
    fi
    warn2 "Нужна подсеть в формате 172.31.0.0/24" "Enter a subnet like 172.31.0.0/24"
  done

  if command -v ping >/dev/null 2>&1 && \
     ! ping -c 1 -W 2 "$KILLSWITCH_GATEWAY" >/dev/null 2>&1; then
    warn2 "Шлюз $KILLSWITCH_GATEWAY не ответил на ping. Торренты будут заблокированы, пока он недоступен." \
      "Gateway $KILLSWITCH_GATEWAY did not answer ping. Torrents stay blocked while it is unreachable."
  fi

  # The proxy kill switch and the L3 kill switch are alternatives.
  GATEWAY_KILL_SWITCH="0"
  log2 "L3 kill switch: $TORRENT_SUBNET -> $KILLSWITCH_GATEWAY" \
    "L3 kill switch: $TORRENT_SUBNET -> $KILLSWITCH_GATEWAY"
}

step_indexers() {
  select_indexers "$INDEXER_ALLOWLIST"
  if [ "$GATEWAY_ENABLED" = "1" ] && [ "$GATEWAY_MODE" = "selected" ]; then
    if [ -z "$GATEWAY_INDEXERS" ] || confirm2 "Изменить список индексов для gateway?" "Change the indexer list for the gateway?"; then
      select_gateway_indexers
    fi
  fi
}

existing_advanced_menu() {
  while :; do
    section "Шаги настройки" "Configuration steps"
    tui_select "$(pick 'Шаги настройки' 'Configuration steps')" \
      "$(pick 'Выберите шаг и нажмите Enter. «Готово» применяет изменения.' 'Pick a step and press Enter. Done applies the changes.')" "0" <<EOF || true
1|$(pick 'IP-адрес сервера' 'Server IP address')|$(pick 'Адрес для ссылок Lampa, TorrServer и разрешённых доменов' 'Address for Lampa, TorrServer and allowed-domain links')|0
2|$(pick 'Порты' 'Ports')|$(pick 'Порты Lampa, media-api, TorrServer, Jackett, qBittorrent' 'Ports for Lampa, media-api, TorrServer, Jackett, qBittorrent')|0
3|$(pick 'Папки медиатеки' 'Media directories')|$(pick 'Фильмы, сериалы, музыка, входящие' 'Movies, series, music, incoming')|0
4|$(pick 'Логин/пароль qBittorrent' 'qBittorrent username/password')|$(pick 'Учётная запись веб-интерфейса' 'Web UI account')|0
5|$(pick 'Пароль администратора Jackett' 'Jackett admin password')|$(pick 'Сгенерировать, ввести свой или убрать пароль' 'Generate, enter your own or remove the password')|0
6|$(pick 'PIN для скачивания' 'Download PIN')|$(pick 'Код подтверждения скачивания и удаления' 'Confirmation code for downloads and deletion')|0
7|$(pick 'Защита PIN' 'PIN protection')|$(pick 'Лимит попыток и блокировка' 'Attempt limit and lockout')|0
8|$(pick 'Срок сессии PIN' 'PIN session lifetime')|$(pick 'Сколько действует вход по PIN' 'How long a PIN login lasts')|0
9|$(pick 'Мета-поиск' 'Meta-search')|$(pick 'Дополнительный источник результатов' 'An extra results source')|0
10|$(pick 'Gateway/прокси' 'Gateway/proxy')|$(pick 'Маршрутизация индексов и TorrServer; можно отключить' 'Routing for indexers and TorrServer; can be disabled')|0
11|$(pick 'Kill switch (L3)' 'Kill switch (L3)')|$(pick 'Весь торрент-трафик через VPN-роутер, без утечек' 'All torrent traffic through a VPN router, fail closed')|0
12|$(pick 'Индексы Jackett' 'Jackett indexers')|$(pick 'Выбрать активные индексы галочками' 'Tick the active indexers')|0
13|$(pick 'Добавить индекс из каталога Jackett' 'Add an indexer from the Jackett catalogue')|$(pick 'Каталог с поиском' 'Searchable catalogue')|0
14|$(pick 'Внешние адреса (DDNS/домен)' 'External addresses (DDNS/domain)')|$(pick 'Несколько имён для доступа из интернета и проброс портов' 'Several internet names and port forwarding')|0
0|$(pick 'Готово, применить' 'Done, apply')||0
EOF
    case "${TUI_RESULT:-0}" in
      1) step_server_ip ;;
      2) step_ports ;;
      3) step_directories ;;
      4) step_qbt ;;
      5) step_jackett_password ;;
      6) step_pin ;;
      7) step_pin_policy ;;
      8) step_pin_session ;;
      9) step_meta ;;
      10) step_gateway ;;
      11) step_killswitch ;;
      12) step_indexers ;;
      13) indexer_add_menu ;;
      14) step_external ;;
      0|q|Q) break ;;
      *) warn2 "Неизвестный шаг: $TUI_RESULT" "Unknown step: $TUI_RESULT" ;;
    esac
  done
}

existing_questionnaire() {
  clear_screen
  section "Настройка уже установленного экземпляра" "Configure an existing instance"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _ip=$(normalize_server_ip "$(env_get "/etc/default/media-api" JACKETT_PUBLIC)")
  [ -n "$_ip" ] || _ip=$(detect_ip)
  ask_server_ip "$_ip"
  ask_external_addresses
  ask_external_slugs

  section "Что сделать?" "What would you like to do?"
  tui_select "$(pick 'Что сделать?' 'What would you like to do?')" \
    "$(pick 'Стрелки — выбор, Enter — подтвердить' 'Arrow keys move, Enter confirms')" "1" <<EOF || true
1|$(pick 'Полная настройка (все шаги)' 'Full configuration (all steps)')|$(pick 'Пройти все вопросы заново' 'Walk through every question again')|0
2|$(pick 'Advanced: выбрать отдельные шаги' 'Advanced: choose individual steps')|$(pick 'Меню шагов с галочками и навигацией' 'Step menu with navigation')|0
3|$(pick 'Применить без изменений' 'Apply without changes')|$(pick 'Только перезапустить изменившееся' 'Only restart what changed')|0
EOF
  case "${TUI_RESULT:-1}" in
    2|a|A|advanced|Advanced|адванс|расширенный|Расширенный)
      existing_advanced_menu
      ;;
    3|n|N|no|none|применить|Применить)
      ;;
    *)
      step_ports
      step_directories
      step_qbt
      step_pin
      step_pin_policy
      step_pin_session
      step_meta
      step_gateway
      step_killswitch
      step_indexers
      ;;
  esac

  [ -n "$INDEXER_ALLOWLIST" ] || INDEXER_ALLOWLIST=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  [ -n "$INDEXER_PRIORITY" ] || INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
  finalize_gateway_hosts
}

settings_questionnaire() {
  clear_screen
  section "Изменение настроек" "Change settings"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _ip=$(normalize_server_ip "$(env_get "/etc/default/media-api" JACKETT_PUBLIC)")
  [ -n "$_ip" ] || _ip=$(detect_ip)
  ask_server_ip "$_ip"

  existing_advanced_menu

  [ -n "$INDEXER_ALLOWLIST" ] || INDEXER_ALLOWLIST=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  [ -n "$INDEXER_PRIORITY" ] || INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
  finalize_gateway_hosts
}

# --------------------------------------------------------------------------
# Main flows
# --------------------------------------------------------------------------

fresh_install() {
  fresh_questionnaire
  check_preflight fresh
  check_prerequisites
  prepare_source

  log2 "Создаю каталоги..." "Creating directories..."
  mkdir -p "$ROOT"/api "$ROOT"/scripts "$ROOT"/secrets "$ROOT"/lampa/html/plugins
  save_external_addresses
  save_external_slugs
  mkdir -p "$ROOT"/content "$ROOT"/content/.incoming
  mkdir -p "$ROOT"/jackett/config "$ROOT"/jackett/downloads
  mkdir -p "$ROOT"/qbittorrent/config "$ROOT"/jellyfin/config "$ROOT"/torrserver
  mkdir -p "$ROOT"/torrserver-gst
  mkdir -p "$MOVIES_DIR" "$SERIES_DIR" "$MUSIC_DIR"
  chown -R 1000:1000 "$ROOT/content" "$MOVIES_DIR" "$SERIES_DIR" "$MUSIC_DIR" \
    "$ROOT/jackett" "$ROOT/qbittorrent" "$ROOT/jellyfin" "$ROOT/torrserver" 2>/dev/null || true

  log2 "Копирую файлы проекта..." "Copying project files..."
  cp "$SRC/media_api.py" "$ROOT/api/media_api.py"
  cp "$SRC/player.html" "$ROOT/api/player.html"
  cp "$SRC/prepare-lampa.py" "$ROOT/scripts/prepare-lampa.py"
  cp "$SRC/health.sh" "$ROOT/scripts/health.sh"
  cp "$SRC/warm_indexer.py" "$ROOT/scripts/warm_indexer.py"
  cp "$SRC/indexer_tool.py" "$ROOT/scripts/indexer_tool.py"
  cp "$SRC/tui.py" "$ROOT/scripts/tui.py"
  cp "$SRC/gateway_proxy.py" "$ROOT/scripts/gateway_proxy.py"
  chmod +x "$ROOT/scripts/prepare-lampa.py" "$ROOT/scripts/health.sh" "$ROOT/scripts/warm_indexer.py" "$ROOT/scripts/indexer_tool.py"

  install_legal_docs

  install_lampa_files
  install_lampa_nginx
  cp "$SRC/modification.js" "$ROOT/lampa/html/plugins/modification.js"
  cp "$SRC/docker-compose.example.yml" "$ROOT/docker-compose.yml"
  if [ -f "$ROOT/docker-compose.override.yml" ] && \
     grep -qF "$LAMPA_OVERRIDE_MARKER" "$ROOT/docker-compose.override.yml"; then
    rm -f "$ROOT/docker-compose.override.yml"
    log2 "Возвращаю Lampa: удалён старый запрет запуска" "Restoring Lampa: removed the old removal override"
  fi
  cp "$SRC/torrserver-gst/Dockerfile" "$ROOT/torrserver-gst/Dockerfile"
  cp "$SRC/torrserver-gst/docker-entrypoint.sh" "$ROOT/torrserver-gst/docker-entrypoint.sh"
  install_torrserver_binary

  write_compose_env
  write_secrets
  write_qbt_config
  write_gateway_env
  write_killswitch_route_config

  compose_up || die2 "docker compose завершился с ошибкой" "docker compose failed"

  log2 "Жду Jackett..." "Waiting for Jackett..."
  wait_for_file "$ROOT/jackett/config/Jackett/ServerConfig.json" "Jackett" 120 || true
  write_jackett_config || warn2 "Не удалось записать конфигурацию Jackett; настройте прокси вручную" "Could not write the Jackett configuration; configure the proxy manually"
  compose_restart jackett
  if jackett_ensure_running; then
    configure_jackett_admin_password "$ROOT" || true
    select_indexers ""
  else
    warn2 "Индексы можно добавить позже: пункт 4 главного меню." \
      "You can add indexers later: menu option 4."
    INDEXER_ALLOWLIST=""
    INDEXER_PRIORITY=""
  fi

  normalize_indexer_configs
  restart_jackett_after_normalize

  if [ "$GATEWAY_ENABLED" = "1" ] && [ "$GATEWAY_MODE" = "selected" ] && [ -z "$GATEWAY_INDEXERS" ]; then
    if confirm2 "Выбрать, какие из индексов идут через gateway?" "Choose which of the indexers use the gateway?"; then
      select_gateway_indexers
    fi
  fi
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    write_gateway_env
    compose_reload_gateway
  fi

  write_media_api_env
  write_systemd_units

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" MEDIA_EXTERNAL_ADDRESSES="$(external_addresses_csv)" \
    JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    MEDIA_EXTERNAL_SLUGS="$(external_slugs_env)" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

  start_media_api || true
  configure_torrserver_torznab
  apply_qbt_proxy
  configure_external_firewall

  ensure_jackett_ready
  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

existing_install() {
  existing_questionnaire
  check_preflight existing
  check_prerequisites
  prepare_source

  # Snapshot the current state before updating files, so the script can skip
  # expensive rebuilds and restarts when nothing relevant changed.
  _h_media=$(file_hash "$ROOT/api/media_api.py")
  _h_dockerfile=$(file_hash "$ROOT/torrserver-gst/Dockerfile")
  _h_entrypoint=$(file_hash "$ROOT/torrserver-gst/docker-entrypoint.sh")
  _h_qbt=$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")
  _h_api=$(file_hash "/etc/default/media-api")
  _h_jack=$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")

  log2 "Обновляю файлы проекта..." "Updating project files..."
  cp "$SRC/media_api.py" "$ROOT/api/media_api.py"
  cp "$SRC/player.html" "$ROOT/api/player.html"
  cp "$SRC/prepare-lampa.py" "$ROOT/scripts/prepare-lampa.py"
  cp "$SRC/health.sh" "$ROOT/scripts/health.sh"
  cp "$SRC/warm_indexer.py" "$ROOT/scripts/warm_indexer.py"
  cp "$SRC/indexer_tool.py" "$ROOT/scripts/indexer_tool.py"
  cp "$SRC/tui.py" "$ROOT/scripts/tui.py"
  cp "$SRC/gateway_proxy.py" "$ROOT/scripts/gateway_proxy.py"
  cp "$SRC/modification.js" "$ROOT/lampa/html/plugins/modification.js"
  chmod +x "$ROOT/scripts/prepare-lampa.py" "$ROOT/scripts/health.sh" "$ROOT/scripts/warm_indexer.py" "$ROOT/scripts/indexer_tool.py"

  install_legal_docs
  install_lampa_nginx

  # Keep the compose file and TorrServer build in sync with the current
  # templates, but never overwrite the user's media paths or secrets.
  cp "$SRC/docker-compose.example.yml" "$ROOT/docker-compose.yml"
  cp "$SRC/torrserver-gst/Dockerfile" "$ROOT/torrserver-gst/Dockerfile"
  cp "$SRC/torrserver-gst/docker-entrypoint.sh" "$ROOT/torrserver-gst/docker-entrypoint.sh"
  install_torrserver_binary

  write_compose_env
  write_secrets
  # qBittorrent's hash uses a fresh salt on every write, so only regenerate it
  # when the credentials actually changed (or the file is missing).
  if [ "$QBT_USER_OLD" != "$QBT_USER" ] || [ "$QBT_PASS_OLD" != "$QBT_PASS" ] || \
     [ ! -f "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf" ]; then
    write_qbt_config
  fi
  write_media_api_env
  write_systemd_units
  write_jackett_config || warn2 "Не удалось записать конфигурацию Jackett" "Could not write the Jackett configuration"
  write_gateway_env
  write_killswitch_route_config

  normalize_indexer_configs

  _restart=""
  [ "$_h_qbt" != "$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")" ] && _restart="$_restart qbittorrent"
  [ "$_h_jack" != "$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")" ] && _restart="$_restart jackett"
  [ "$INDEXER_CONFIGS_CHANGED" = "0" ] || _restart="$_restart jackett"

  _media_restart="0"
  [ "$_h_media" != "$(file_hash "$ROOT/api/media_api.py")" ] && _media_restart="1"
  [ "$_h_api" != "$(file_hash "/etc/default/media-api")" ] && _media_restart="1"

  # Rebuilding TorrServer means apt-get installing ffmpeg and GStreamer, which
  # takes minutes.  Only do it when the image is missing or its build files
  # actually changed - a PIN or path change must not trigger a rebuild.
  _rebuild="0"
  [ "$_h_dockerfile" != "$(file_hash "$ROOT/torrserver-gst/Dockerfile")" ] && _rebuild="1"
  [ "$_h_entrypoint" != "$(file_hash "$ROOT/torrserver-gst/docker-entrypoint.sh")" ] && _rebuild="1"
  if command -v docker >/dev/null 2>&1 && \
     ! docker image inspect local/torrserver-gst:latest >/dev/null 2>&1; then
    _rebuild="1"
  fi

  compose_apply || warn2 "docker compose завершился с ошибкой" "docker compose failed"
  if [ "$_rebuild" = "1" ]; then
    spin "$(pick 'Пересобираю TorrServer (это может занять несколько минут)...' 'Rebuilding TorrServer (this can take a few minutes)...')" \
      rebuild_torrserver || warn2 "Не удалось пересобрать TorrServer" "Could not rebuild TorrServer"
  fi
  [ -n "$_restart" ] && compose_restart $_restart
  if [ "$_media_restart" = "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || true
  fi
  start_media_api || true
  configure_torrserver_torznab
  apply_qbt_proxy
  configure_external_firewall

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" MEDIA_EXTERNAL_ADDRESSES="$(external_addresses_csv)" \
    JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    MEDIA_EXTERNAL_SLUGS="$(external_slugs_env)" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

  configure_jackett_admin_password "$ROOT" || true
  ensure_jackett_ready
  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

settings_install() {
  settings_questionnaire
  check_preflight settings
  check_prerequisites
  prepare_source

  mkdir -p "$ROOT/scripts" "$ROOT/secrets" "$ROOT/api"
  for _f in gateway_proxy.py health.sh prepare-lampa.py warm_indexer.py indexer_tool.py tui.py; do
    [ -f "$ROOT/scripts/$_f" ] || cp "$SRC/$_f" "$ROOT/scripts/$_f"
  done
  chmod +x "$ROOT/scripts/health.sh" "$ROOT/scripts/prepare-lampa.py" \
    "$ROOT/scripts/warm_indexer.py" 2>/dev/null || true
  install_legal_docs
  install_lampa_nginx
  if [ ! -f "$ROOT/docker-compose.yml" ]; then
    cp "$SRC/docker-compose.example.yml" "$ROOT/docker-compose.yml"
  fi
  if [ "$GATEWAY_ENABLED" = "1" ] && ! grep -q "gateway-proxy:" "$ROOT/docker-compose.yml"; then
    warn2 "В $ROOT/docker-compose.yml нет сервиса gateway-proxy. Обновите стек через пункт 2 меню." \
      "The gateway-proxy service is missing from $ROOT/docker-compose.yml. Update the stack with menu option 2."
  fi

  # Remember what each file looked like so only the services whose settings
  # actually changed are restarted.
  _h_compose=$(file_hash "$ROOT/.env")
  _h_qbt=$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")
  _h_api=$(file_hash "/etc/default/media-api")
  _h_jack=$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")

  write_compose_env
  write_secrets
  # qBittorrent's hash uses a fresh salt on every write, so only regenerate it
  # when the credentials actually changed (or the file is missing).
  if [ "$QBT_USER_OLD" != "$QBT_USER" ] || [ "$QBT_PASS_OLD" != "$QBT_PASS" ] || \
     [ ! -f "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf" ]; then
    write_qbt_config
  fi
  write_media_api_env
  write_systemd_units
  write_jackett_config || warn2 "Не удалось записать конфигурацию Jackett" "Could not write the Jackett configuration"
  write_gateway_env
  write_killswitch_route_config

  normalize_indexer_configs

  _restart=""
  [ "$_h_qbt" != "$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")" ] && _restart="$_restart qbittorrent"
  [ "$_h_jack" != "$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")" ] && _restart="$_restart jackett"
  [ "$INDEXER_CONFIGS_CHANGED" = "0" ] || _restart="$_restart jackett"
  if [ "$_h_compose" != "$(file_hash "$ROOT/.env")" ]; then
    _restart="$_restart torrserver"
  fi

  compose_apply || warn2 "docker compose завершился с ошибкой" "docker compose failed"
  [ -n "$_restart" ] && compose_restart $_restart
  if [ "$_h_api" != "$(file_hash "/etc/default/media-api")" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || true
  fi
  start_media_api || true
  configure_torrserver_torznab
  apply_qbt_proxy
  configure_external_firewall

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" MEDIA_EXTERNAL_ADDRESSES="$(external_addresses_csv)" \
    JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    MEDIA_EXTERNAL_SLUGS="$(external_slugs_env)" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

  configure_jackett_admin_password "$ROOT" || true
  ensure_jackett_ready
  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

# --------------------------------------------------------------------------
# Update software and plugin only
# --------------------------------------------------------------------------

update_questionnaire() {
  clear_screen
  section "Обновление софта и плагина" "Update software and plugin"
  _uq_root=$(env_get "/etc/default/media-api" MEDIA_ROOT 2>/dev/null || true)
  [ -n "$_uq_root" ] || _uq_root="$DEFAULT_ROOT"
  ask2 "Корень установки [$_uq_root]: " "Install root [$_uq_root]: " "$_uq_root"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _uq_ip=$(normalize_server_ip "$(env_get "/etc/default/media-api" JACKETT_PUBLIC)")
  [ -n "$_uq_ip" ] || _uq_ip=$(detect_ip)
  ask_server_ip "$_uq_ip"

  lprintf '\n  Обновятся media-api, плеер, плагин Lampa, setup.js, скрипты и systemd-службы.\n' \
    '\n  media-api, the player, the Lampa plugin, setup.js, the scripts and the systemd units will be updated.\n'
  lprintf '  Настройки, секреты, индексы и медиатека останутся без изменений;\n  TorrServer получит адрес поиска media-api.\n' \
    '  Settings, secrets, indexers and the media library are left unchanged;\n  TorrServer gets the media-api search address.\n'
}

update_install() {
  update_questionnaire
  check_prerequisites
  prepare_source

  mkdir -p "$ROOT/api" "$ROOT/scripts" "$ROOT/lampa/html/plugins" "$ROOT/torrserver-gst"

  # Snapshot what changes so only the services that need it are restarted.
  _h_media=$(file_hash "$ROOT/api/media_api.py")
  _h_plugin=$(file_hash "$ROOT/lampa/html/plugins/modification.js")
  _h_dockerfile=$(file_hash "$ROOT/torrserver-gst/Dockerfile")
  _h_entrypoint=$(file_hash "$ROOT/torrserver-gst/docker-entrypoint.sh")

  log2 "Обновляю файлы проекта..." "Updating project files..."
  cp "$SRC/media_api.py" "$ROOT/api/media_api.py"
  cp "$SRC/player.html" "$ROOT/api/player.html"
  cp "$SRC/prepare-lampa.py" "$ROOT/scripts/prepare-lampa.py"
  cp "$SRC/health.sh" "$ROOT/scripts/health.sh"
  cp "$SRC/warm_indexer.py" "$ROOT/scripts/warm_indexer.py"
  cp "$SRC/indexer_tool.py" "$ROOT/scripts/indexer_tool.py"
  cp "$SRC/tui.py" "$ROOT/scripts/tui.py"
  cp "$SRC/gateway_proxy.py" "$ROOT/scripts/gateway_proxy.py"
  cp "$SRC/modification.js" "$ROOT/lampa/html/plugins/modification.js"
  chmod +x "$ROOT/scripts/prepare-lampa.py" "$ROOT/scripts/health.sh" \
    "$ROOT/scripts/warm_indexer.py" "$ROOT/scripts/indexer_tool.py"

  install_legal_docs
  install_lampa_nginx

  # Keep the Compose template and the TorrServer build current.  The existing
  # .env, secrets and qBittorrent configuration are deliberately not rewritten.
  backup_file "$ROOT/docker-compose.yml"
  cp "$SRC/docker-compose.example.yml" "$ROOT/docker-compose.yml"
  cp "$SRC/torrserver-gst/Dockerfile" "$ROOT/torrserver-gst/Dockerfile"
  cp "$SRC/torrserver-gst/docker-entrypoint.sh" "$ROOT/torrserver-gst/docker-entrypoint.sh"
  install_torrserver_binary

  write_systemd_units
  write_killswitch_route_config
  normalize_indexer_configs

  _update_rebuild="0"
  [ "$_h_dockerfile" != "$(file_hash "$ROOT/torrserver-gst/Dockerfile")" ] && _update_rebuild="1"
  [ "$_h_entrypoint" != "$(file_hash "$ROOT/torrserver-gst/docker-entrypoint.sh")" ] && _update_rebuild="1"
  if command -v docker >/dev/null 2>&1 && \
     ! docker image inspect local/torrserver-gst:latest >/dev/null 2>&1; then
    _update_rebuild="1"
  fi

  compose_apply || warn2 "docker compose завершился с ошибкой" "docker compose failed"
  if [ "$_update_rebuild" = "1" ]; then
    spin "$(pick 'Пересобираю TorrServer (это может занять несколько минут)...' 'Rebuilding TorrServer (this can take a few minutes)...')" \
      rebuild_torrserver || warn2 "Не удалось пересобрать TorrServer" "Could not rebuild TorrServer"
  fi
  restart_jackett_after_normalize

  if [ "$_h_media" != "$(file_hash "$ROOT/api/media_api.py")" ] && \
     command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || true
  fi
  start_media_api || true
  configure_torrserver_torznab
  apply_qbt_proxy
  configure_external_firewall

  log2 "Генерирую setup.js..." "Generating setup.js..."
  if MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" MEDIA_EXTERNAL_ADDRESSES="$(external_addresses_csv)" \
     JACKETT_PORT="$JACKETT_PORT" \
     TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
     MEDIA_EXTERNAL_SLUGS="$(external_slugs_env)" \
     python3 "$ROOT/scripts/prepare-lampa.py"; then
    ok_line "setup.js обновлён: перезагрузите Lampa (Ctrl+F5)" \
      "setup.js updated: reload Lampa (Ctrl+F5)"
  else
    warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"
  fi

  if [ "$_h_plugin" != "$(file_hash "$ROOT/lampa/html/plugins/modification.js")" ]; then
    ok_line "Плагин Lampa обновлён" "Lampa plugin updated"
  fi

  configure_jackett_admin_password "$ROOT" || true
  ensure_jackett_ready
  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

host_url() {
  if [ "$1" = "80" ]; then
    printf 'http://%s/' "$LAN_IP"
  else
    printf 'http://%s:%s/' "$LAN_IP" "$1"
  fi
}

service_state() {
  _port=$1
  _path=${2:-/}
  if [ "$_port" = "80" ]; then
    _probe="http://127.0.0.1$_path"
  else
    _probe="http://127.0.0.1:$_port$_path"
  fi
  _code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$_probe" 2>/dev/null || true)
  case "$_code" in
    200|204|301|302|401|403) printf '%s' 'OK' ;;
    *) printf '%s' '--' ;;
  esac
}

state_color() {
  case "$1" in
    OK) printf '%s%s%s' "$C_BGREEN" "OK" "$C_RESET" ;;
    *)  printf '%s%s%s' "$C_RED" "$1" "$C_RESET" ;;
  esac
}

# media-api's /healthz is a fast liveness check.  Older builds only have
# /player, so fall back to it instead of showing a false "down".
media_api_state() {
  _mas=$(service_state "$MEDIA_API_PORT" "/healthz")
  [ "$_mas" = "OK" ] || _mas=$(service_state "$MEDIA_API_PORT" "/player")
  printf '%s' "$_mas"
}

print_summary() {
  _lampa_url=$(host_url "$LAMPA_PORT")
  _api_url=$(host_url "$MEDIA_API_PORT")
  _jackett_url=$(host_url "$JACKETT_PORT")
  _ts_url=$(host_url "$TORRSERVER_PORT")
  _qbt_url=$(host_url "$QBITTORRENT_PORT")
  _lampa_state=$(service_state "$LAMPA_PORT")
  _api_state=$(media_api_state)
  _jackett_state=$(service_state "$JACKETT_PORT")
  _ts_state=$(service_state "$TORRSERVER_PORT")
  _qbt_state=$(service_state "$QBITTORRENT_PORT")
  _jellyfin_url=""
  _jellyfin_state=""
  if [ "$INSTALL_JELLYFIN" = "1" ]; then
    _jellyfin_url=$(host_url "$JELLYFIN_PORT")
    _jellyfin_state=$(service_state "$JELLYFIN_PORT")
  fi

  section "Готово. Стек запущен" "Done. The stack is running"
  printf '  %s%s%s  %s%s%s\n\n' "$C_BOLD" "$(pick 'Открыть Lampa:' 'Open Lampa:')" "$C_RESET" \
    "$C_BOLD$C_BCYAN" "$_lampa_url" "$C_RESET"

  printf '  %s%-14s %-46s %s%s\n' "$C_BOLD" \
    "$(pick 'Сервис' 'Service')" "$(pick 'Адрес' 'URL')" "$(pick 'Статус' 'Status')" "$C_RESET"
  hr
  printf '  %-14s %-46s ' "Lampa" "$_lampa_url"; state_color "$_lampa_state"; printf '\n'
  printf '  %-14s %-46s ' "media-api" "$_api_url"; state_color "$_api_state"; printf '\n'
  printf '  %-14s %-46s ' "Jackett" "$_jackett_url"; state_color "$_jackett_state"; printf '\n'
  printf '  %-14s %-46s ' "TorrServer" "$_ts_url"; state_color "$_ts_state"; printf '\n'
  printf '  %-14s %-46s ' "qBittorrent" "$_qbt_url"; state_color "$_qbt_state"; printf '\n'
  if [ -n "$_jellyfin_url" ]; then
    printf '  %-14s %-46s ' "Jellyfin" "$_jellyfin_url"; state_color "$_jellyfin_state"; printf '\n'
  fi
  if printf '%s %s %s %s %s %s' "$_lampa_state" "$_api_state" "$_jackett_state" "$_ts_state" "$_qbt_state" "$_jellyfin_state" | grep -q -- '--'; then
    printf '\n  %s! %s%s\n' "$C_YELLOW" \
      "$(pick "Некоторые сервисы ещё не отвечают. Проверьте: bash $ROOT/scripts/health.sh" "Some services are not responding yet. Check: bash $ROOT/scripts/health.sh")" "$C_RESET"
  fi

  if [ -n "$EXTERNAL_RECORDS" ]; then
    _ps_any=""
    section "Внешний доступ" "External access"
    while IFS='|' read -r _ps_host _ps_port _ps_fwd _ps_enable; do
      [ "$_ps_enable" = "1" ] || continue
      _ps_url=$(external_display_url "$_ps_host" "$_ps_port")
      if [ "$_ps_fwd" = "1" ]; then
        _ps_state=$(pick 'порты проброшены' 'ports forwarded')
      else
        _ps_state=$(pick 'порты НЕ проброшены' 'ports NOT forwarded')
      fi
      printf '  %-46s %s\n' "$_ps_url" "$_ps_state"
      _ps_any="1"
    done <<EOF
$EXTERNAL_RECORDS
EOF
    if [ -n "$_ps_any" ]; then
      _ps_ports=$(external_required_ports | paste -sd',' - | sed 's/,/, /g')
      if [ "$EXTERNAL_SLUG_MODE" = "1" ]; then
        printf '\n  %s\n' "$(pick "Сервисы опубликованы по путям на порту Lampa: $EXTERNAL_SLUG_API/, $EXTERNAL_SLUG_TORRSERVER/, $EXTERNAL_SLUG_JACKETT/" "Services are published under paths on the Lampa port: $EXTERNAL_SLUG_API/, $EXTERNAL_SLUG_TORRSERVER/, $EXTERNAL_SLUG_JACKETT/")"
        printf '  %s\n' "$(pick "Достаточно пробросить на роутере TCP: $_ps_ports" "Forwarding these TCP ports on the router is enough: $_ps_ports")"
      else
        printf '\n  %s\n' "$(pick "Для внешнего доступа пробросьте на роутере TCP: $_ps_ports" "For external access forward these TCP ports on the router: $_ps_ports")"
        printf '  %s\n' "$(pick "Необязательно: Jackett $JACKETT_PORT и qBittorrent $QBITTORRENT_PORT — только для их интерфейсов." "Optional: Jackett $JACKETT_PORT and qBittorrent $QBITTORRENT_PORT are only needed for their web UIs.")"
      fi
    fi
  fi

  section "Настройки" "Settings"
  kv2 "PIN для скачивания:" "Download PIN:" "$DOWNLOAD_PIN"
  if [ "$PIN_MAX_ATTEMPTS" -gt 0 ] && [ "$PIN_LOCKOUT_SECONDS" -gt 0 ]; then
    if [ "$UI_LANG" = "en" ]; then
      _pin_policy="$PIN_MAX_ATTEMPTS attempts, $((PIN_LOCKOUT_SECONDS / 3600)) h lockout"
    else
      _pin_policy="$PIN_MAX_ATTEMPTS попыток, блокировка $((PIN_LOCKOUT_SECONDS / 3600)) ч"
    fi
  else
    _pin_policy=$(pick "без ограничения попыток" "unlimited attempts")
  fi
  kv2 "Защита PIN:" "PIN protection:" "$_pin_policy"
  kv2 "Сессия PIN:" "PIN session:" \
    "$(format_duration "$PIN_SESSION_SECONDS") ($PIN_SESSION_SECONDS $(pick 'сек.' 's'))"
  kv2 "qBittorrent:" "qBittorrent:" "$QBT_USER / $QBT_PASS"
  if [ -n "${JACKETT_ADMIN_PASS:-}" ]; then
    kv2 "Jackett admin:" "Jackett admin:" "$JACKETT_ADMIN_PASS"
  elif [ "${JACKETT_ADMIN_MODE:-}" = "none" ]; then
    kv2 "Jackett admin:" "Jackett admin:" "$(pick 'без пароля' 'no password')"
  fi
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    [ -n "$GATEWAY_UPSTREAM" ] || GATEWAY_UPSTREAM=$(build_upstream_url)
    kv2 "Gateway:" "Gateway:" "$GATEWAY_UPSTREAM ($GATEWAY_MODE)"
    if [ "$GATEWAY_MODE" = "selected" ]; then
      kv2 "Gateway hosts:" "Gateway hosts:" "${GATEWAY_HOSTS:-—}"
    fi
  fi
  if [ "${KILLSWITCH_ROUTE:-0}" = "1" ]; then
    kv2 "Kill switch:" "Kill switch:" \
      "$(pick "L3: $TORRENT_SUBNET -> $KILLSWITCH_GATEWAY" "L3: $TORRENT_SUBNET -> $KILLSWITCH_GATEWAY")"
  fi
  if [ -n "$INDEXER_ALLOWLIST" ]; then
    kv2 "Индексы:" "Indexers:" "$INDEXER_ALLOWLIST"
  fi
  kv2 "Индексы в Jackett:" "Indexers in Jackett:" "$(jackett_web_url "$ROOT")"
  printf '  %s%s%s\n' "$C_DIM" \
    "$(pick "Добавить индексы в браузере (капча, приватные): пункт 5 меню или ссылка выше" "Add indexers in the browser (captcha, private): menu option 5 or the link above")" "$C_RESET"
  printf '  %s%s%s\n' "$C_DIM" \
    "$(pick "Добавить простой индекс в терминале: sudo python3 $ROOT/scripts/indexer_tool.py browse" "Add a simple indexer in the terminal: sudo python3 $ROOT/scripts/indexer_tool.py browse")" "$C_RESET"

  printf '\n  %s%s%s\n' "$C_DIM" \
    "$(pick "Секреты: $ROOT/secrets/secrets.json и /etc/default/media-api" "Secrets: $ROOT/secrets/secrets.json and /etc/default/media-api")" "$C_RESET"
  if write_credentials_file; then
    printf '  %s%s%s\n' "$C_DIM" \
      "$(pick "Пароли сохранены: $CREDENTIALS_FILES" "Passwords saved to: $CREDENTIALS_FILES")" "$C_RESET"
  fi
  printf '  %s%s%s\n' "$C_DIM" \
    "$(pick 'Не публикуйте эти файлы и сгенерированный setup.js.' 'Do not publish these files or the generated setup.js.')" "$C_RESET"
  printf '  %s%s%s\n' "$C_DIM" \
    "$(pick "Правовая информация: $ROOT/DISCLAIMER.md · жалобы: me@entitybtw.ru" "Legal: $ROOT/DISCLAIMER.md · complaints: me@entitybtw.ru")" "$C_RESET"
  hr
  printf '\n'
}

select_language() {
  [ -n "$LAMPA_LANG" ] && return 0
  [ "$NONINTERACTIVE" = "1" ] && return 0
  tui_select "Language / Язык" "Выберите язык интерфейса / Choose the interface language" "1" <<EOF || true
1|Русский|Интерфейс и подсказки на русском|0
2|English|Interface and hints in English|0
EOF
  case "${TUI_RESULT:-1}" in
    2|en|EN|English|english) UI_LANG="en" ;;
    *) UI_LANG="ru" ;;
  esac
}

usage() {
  cat <<'EOF'
Lampa Media Stack installer

Usage:
  sh install.sh [options]

Options:
  -y, --yes                 Unattended mode; use defaults and install missing packages/Docker
      --non-interactive     Use defaults, but do not install missing dependencies automatically
      --lang ru|en          Interface language
      --mode fresh|existing|settings|update
                            Skip the menu and run the selected mode
  -h, --help                Show this help

Useful environment variables:
  LAMPA_INDEXERS / LAMPA_INDEXERS_FILE / LAMPA_INDEXERS_URL
  LAMPA_JACKETT_ADMIN_PASSWORD
                            Jackett admin password; "none" disables it
  LAMPA_EXTERNAL_ADDRESSES  Comma-separated external hosts (host or host:port)
  LAMPA_EXTERNAL_SLUGS      Publish external services under paths on the Lampa
                            port: 1 (defaults), 0 (off) or
                            "/api,/torr,/jackett" (custom prefixes)
  LAMPA_SKIP_PORT_CHECK=1   Skip the preflight port check
  LAMPA_SHA256, TORRSERVER_SHA256, REPO_ARCHIVE_SHA256
                            Verify downloaded files when set
  TORRSERVER_VERSION        TorrServer release tag (default: latest)
  LAMPA_URL, TORRSERVER_RELEASE, REPO_URL, REPO_ARCHIVE
                            Override download locations
EOF
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -y|--yes)
        ASSUME_YES=1
        NONINTERACTIVE=1
        ;;
      --non-interactive|--unattended)
        NONINTERACTIVE=1
        ;;
      --lang|--language)
        shift
        [ "$#" -gt 0 ] || die "--lang requires ru or en"
        case "$1" in
          ru|en) LAMPA_LANG="$1"; UI_LANG="$1" ;;
          *) die "Unsupported language: $1" ;;
        esac
        ;;
      --lang=*|--language=*)
        _value=${1#*=}
        case "$_value" in
          ru|en) LAMPA_LANG="$_value"; UI_LANG="$_value" ;;
          *) die "Unsupported language: $_value" ;;
        esac
        ;;
      --mode)
        shift
        [ "$#" -gt 0 ] || die "--mode requires fresh, existing, settings or update"
        LAMPA_MODE="$1"
        ;;
      --mode=*)
        LAMPA_MODE=${1#*=}
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help)"
        ;;
    esac
    shift
  done

  case "$LAMPA_MODE" in
    ''|fresh|existing|settings|update) ;;
    *) die "Unknown mode: $LAMPA_MODE" ;;
  esac

  banner prelang
  WORKDIR=$(mktemp -d)
  trap 'rm -rf "$WORKDIR"' EXIT INT TERM
  select_language
  need_root

  if [ -n "$LAMPA_MODE" ]; then
    MODE="$LAMPA_MODE"
  elif [ "$NONINTERACTIVE" = "1" ]; then
    MODE="fresh"
  else
    banner
    tui_select "$(pick 'Главное меню' 'Main menu')" \
      "$(pick 'Стрелки — выбор, Enter — подтвердить, q — выход' 'Arrow keys move, Enter confirms, q quits')" "1" <<EOF || true
1|$(pick "Установить с нуля" "Fresh install")|$(pick 'Новая установка со всеми вопросами' 'A new install with the full questionnaire')|0
2|$(pick "Настроить уже установленный экземпляр" "Configure an existing instance")|$(pick 'Полная или расширенная настройка' 'Full or advanced configuration')|0
3|$(pick "Изменить только настройки" "Change settings only")|$(pick 'IP, PIN, пути, порты, gateway, индексы' 'IP, PIN, paths, ports, gateway, indexers')|0
4|$(pick "Добавить индекс из каталога Jackett" "Add an indexer from the Jackett catalogue")|$(pick 'Каталог с поиском и навигацией' 'Searchable catalogue with arrow-key navigation')|0
5|$(pick "Настроить индексы в веб-интерфейсе Jackett" "Configure indexers in the Jackett web UI")|$(pick 'Для капчи и приватных трекеров' 'For captcha and private trackers')|0
6|$(pick "Обновить софт и плагин" "Update software and plugin")|$(pick 'Без повторной настройки' 'Without reconfiguring')|0
7|$(pick "Удалить Lampa" "Remove Lampa")|$(pick 'Только веб-интерфейс, файлы можно сохранить' 'Web UI only; files can be kept')|0
8|$(pick "Удалить стек" "Remove the stack")|$(pick 'Выбрать папки и данные галочками' 'Choose folders and data with checkboxes')|0
9|$(pick "Выход" "Exit")||0
EOF
    case "${TUI_RESULT:-9}" in
      1) MODE="fresh" ;;
      2) MODE="existing" ;;
      3) MODE="settings" ;;
      4) indexer_add_menu; exit 0 ;;
      5) indexer_web_menu; exit 0 ;;
      6) update_install; exit 0 ;;
      7) uninstall_lampa; exit 0 ;;
      8) uninstall_stack; exit 0 ;;
      9|q|Q) exit 0 ;;
      *) die2 "Неизвестный пункт: $TUI_RESULT" "Unknown option: $TUI_RESULT" ;;
    esac
  fi

  case "$MODE" in
    fresh) fresh_install ;;
    settings) settings_install ;;
    update) update_install ;;
    *) existing_install ;;
  esac
}

main "$@"
