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
INSTALL_JELLYFIN="0"
MOVIES_DIR=""
SERIES_DIR=""
MUSIC_DIR=""
INCOMING_DIR=""
QBT_USER="admin"
QBT_PASS=""
QBT_USER_OLD=""
QBT_PASS_OLD=""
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

section() {
  printf '\n  %s%s%s\n' "$C_BOLD$C_CYAN" "$(pick "$1" "$2")" "$C_RESET"
  hr
}

ok_line() {
  printf '  %s✔%s %s\n' "$C_GREEN" "$C_RESET" "$(pick "$1" "$2")"
}

menu_opt() {
  printf '  %s%s)%s %s\n' "$C_BOLD$C_CYAN" "$1" "$C_RESET" "$(pick "$2" "$3")"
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
  if [ "$UI_LANG" = "en" ]; then
    confirm "$2" "${3:-n}"
  else
    confirm "$1" "${3:-n}"
  fi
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
    return 0
  fi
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
}

LAMPA_OVERRIDE_MARKER="# Managed by install.sh: Lampa was removed."

# Stop and remove the Lampa container and keep Compose from recreating it.
# Media, downloads and the library are not touched.
uninstall_lampa() {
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

stack_chk() {
  if [ "$1" = "1" ]; then printf 'x'; else printf ' '; fi
}

stack_toggle() {
  case "$1" in
    1) STACK_DEL_CONTAINERS=$((1 - STACK_DEL_CONTAINERS)) ;;
    2) STACK_DEL_APP=$((1 - STACK_DEL_APP)) ;;
    3) STACK_DEL_LAMPA=$((1 - STACK_DEL_LAMPA)) ;;
    4) STACK_DEL_SECRETS=$((1 - STACK_DEL_SECRETS)) ;;
    5) STACK_DEL_SYSTEMD=$((1 - STACK_DEL_SYSTEMD)) ;;
    6) STACK_DEL_JACKETT=$((1 - STACK_DEL_JACKETT)) ;;
    7) STACK_DEL_QBT=$((1 - STACK_DEL_QBT)) ;;
    8) STACK_DEL_JELLYFIN=$((1 - STACK_DEL_JELLYFIN)) ;;
    9) STACK_DEL_MEDIA=$((1 - STACK_DEL_MEDIA)) ;;
    10) STACK_DEL_DOWNLOADS=$((1 - STACK_DEL_DOWNLOADS)) ;;
    11) STACK_DEL_IMAGES=$((1 - STACK_DEL_IMAGES)) ;;
    12) STACK_DEL_EMPTY=$((1 - STACK_DEL_EMPTY)) ;;
  esac
}

stack_show_menu() {
  printf '\n  %sЧто удалить? Введите номер, чтобы переключить галочку.%s\n' "$C_BOLD" "$C_RESET"
  printf '    [%s]  1) Контейнеры и сеть этого стека (не все Docker)\n' "$(stack_chk "$STACK_DEL_CONTAINERS")"
  printf '         %s\n' "Только сервисы media: lampa, jackett, qbittorrent, torrserver, flaresolverr, jellyfin, gateway-proxy."
  printf '    [%s]  2) Файлы приложения (api, scripts, torrserver, torrserver-gst, compose)\n' "$(stack_chk "$STACK_DEL_APP")"
  printf '    [%s]  3) Lampa и её файлы\n' "$(stack_chk "$STACK_DEL_LAMPA")"
  printf '    [%s]  4) Секреты и .env\n' "$(stack_chk "$STACK_DEL_SECRETS")"
  printf '    [%s]  5) Службы media-api (systemd)\n' "$(stack_chk "$STACK_DEL_SYSTEMD")"
  printf '    [%s]  6) Настройки Jackett (индексы и аккаунты)\n' "$(stack_chk "$STACK_DEL_JACKETT")"
  printf '    [%s]  7) Настройки qBittorrent (торренты и сессии)\n' "$(stack_chk "$STACK_DEL_QBT")"
  printf '    [%s]  8) Настройки Jellyfin\n' "$(stack_chk "$STACK_DEL_JELLYFIN")"
  printf '    [%s]  9) Медиатека\n' "$(stack_chk "$STACK_DEL_MEDIA")"
  printf '         %s\n' "$STACK_MOVIES"
  printf '         %s\n' "$STACK_SERIES"
  printf '         %s\n' "$STACK_MUSIC"
  printf '    [%s] 10) Недокачанные загрузки (%s)\n' "$(stack_chk "$STACK_DEL_DOWNLOADS")" "$STACK_DOWNLOADS"
  printf '    [%s] 11) Docker-образы стека\n' "$(stack_chk "$STACK_DEL_IMAGES")"
  printf '    [%s] 12) Удалить опустевшие каталоги\n' "$(stack_chk "$STACK_DEL_EMPTY")"
  printf '\n'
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

  while :; do
    stack_show_menu
    ask2 "  Номер (a — применить, q — отмена) [a]: " \
      "  Number (a - apply, q - cancel) [a]: " "a"
    case "$ANSWER" in
      a|A) stack_apply; return 0 ;;
      q|Q) log2 "Удаление стека отменено" "Stack removal cancelled"; return 0 ;;
      1|2|3|4|5|6|7|8|9|10|11|12) stack_toggle "$ANSWER" ;;
      *) warn2 "Неизвестный пункт: $ANSWER" "Unknown option: $ANSWER" ;;
    esac
  done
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
EOF
  chmod 600 "$ROOT/.env"
}

write_secrets() {
  mkdir -p "$ROOT/secrets"
  cat >"$ROOT/secrets/secrets.json" <<EOF
{
  "download_pin": "$DOWNLOAD_PIN",
  "pin_max_attempts": $PIN_MAX_ATTEMPTS,
  "pin_lockout_seconds": $PIN_LOCKOUT_SECONDS,
  "pin_session_seconds": $PIN_SESSION_SECONDS,
  "qbittorrent_user": "$QBT_USER",
  "qbittorrent_password": "$QBT_PASS"
}
EOF
  chmod 600 "$ROOT/secrets/secrets.json"
}

write_qbt_config() {
  _conf="$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf"
  mkdir -p "$(dirname "$_conf")"
  backup_file "$_conf"
  _domains=${QBT_SERVER_DOMAINS:-localhost,127.0.0.1,$LAN_IP}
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
INDEXER_CACHE_TTL="${INDEXER_CACHE_TTL:-180}"
INDEXER_ALLOWLIST="$INDEXER_ALLOWLIST"
INDEXER_PRIORITY="$INDEXER_PRIORITY"
META_SEARCH_BASE="$META_SEARCH_BASE"
META_SEARCH_NAME="$META_SEARCH_NAME"
META_SEARCH_TIMEOUT="${META_SEARCH_TIMEOUT:-5}"
META_SEARCH_CACHE_TTL="${META_SEARCH_CACHE_TTL:-300}"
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

show_indexers() {
  _list=$1
  _n=0
  lprintf '\n  Настроенные индексы Jackett:\n' '\n  Configured Jackett indexers:\n'
  while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    _n=$((_n + 1))
    printf '    %2d) %s\n' "$_n" "$_id"
  done <<EOF
$_list
EOF
  printf '\n'
}

# Open Jackett's live catalogue from the installer.  The tool prints the
# tracker list with numbers and explanations, asks for logins/passkeys only
# where they are needed, and writes nothing to this repository.
browse_indexers_now() {
  _tool="$ROOT/scripts/indexer_tool.py"
  [ -f "$_tool" ] || return 1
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

  printf '\n'
  lprintf '  Добавьте индекс в веб-интерфейсе Jackett:\n' \
    '  Add an indexer in the Jackett web UI:\n'
  printf '    %s%s%s\n\n' "$C_BOLD$C_BCYAN" "$_jww_url" "$C_RESET"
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
      ask2 "  Вариант [1]: " "  Option [1]: " "1"
      case "$ANSWER" in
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

  while :; do
    show_indexers "$_list"
    if [ -n "$_current" ]; then
      log2 "Сейчас используются: $_current" "Currently used: $_current"
    fi
    lprintf '  Добавить ещё индексы в веб-интерфейсе: %s\n' \
      '  Add more indexers in the Jackett web UI: %s\n' "$(jackett_web_url "$ROOT")"
    ask2 "  Выберите номера через запятую, 'all', 'w' (веб-интерфейс) или оставьте пустым для всех: " \
      "  Choose numbers separated by commas, 'all', 'w' (web UI), or leave empty for all: " ""
    _choice=$ANSWER
    case "$_choice" in
      w|W|web|Web|веб|Веб)
        jackett_web_wait "$ROOT" || true
        _list=$(list_indexers)
        continue
        ;;
    esac
    break
  done

  if [ -z "$_choice" ] || [ "$_choice" = "all" ] || [ "$_choice" = "ALL" ] || [ "$_choice" = "все" ]; then
    INDEXER_ALLOWLIST=$(printf '%s\n' "$_list" | paste -sd, -)
    INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
    return 0
  fi

  if printf '%s' "$_choice" | grep -q '[^0-9, ]'; then
    # The user typed indexer IDs directly.
    INDEXER_ALLOWLIST=$(printf '%s' "$_choice" | tr -d ' ' | tr ',' '\n' | sed '/^$/d' | paste -sd, -)
    INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
    return 0
  fi

  _selected=""
  _i=0
  while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    _i=$((_i + 1))
    _hit=0
    for _want in $(printf '%s' "$_choice" | tr ',' ' '); do
      if [ "$_want" = "$_i" ]; then
        _hit=1
      fi
    done
    if [ "$_hit" = "1" ]; then
      if [ -z "$_selected" ]; then
        _selected="$_id"
      else
        _selected="$_selected,$_id"
      fi
    fi
  done <<EOF
$_list
EOF
  if [ -z "$_selected" ]; then
    warn2 "Ничего не выбрано; использую все индексы." "Nothing selected; using all indexers."
    _selected=$(printf '%s\n' "$_list" | paste -sd, -)
  fi
  INDEXER_ALLOWLIST="$_selected"
  INDEXER_PRIORITY="$_selected"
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
  if ! jackett_ensure_running "$_root"; then
    return 0
  fi

  printf '\n'
  lprintf '  Как добавить индекс?\n' '  How would you like to add an indexer?\n'
  lprintf '    1) В веб-интерфейсе Jackett — рекомендуется для капчи и приватных трекеров.\n' \
    '    1) In the Jackett web UI - recommended for captcha and private trackers.\n'
  lprintf '    2) В терминале — для простых публичных индексов.\n' \
    '    2) In the terminal - for simple public indexers.\n'
  lprintf '    3) Назад.\n' '    3) Back.\n'
  printf '\n'
  ask2 "  Вариант [1]: " "  Option [1]: " "1"
  case "$ANSWER" in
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
  _root=${ROOT:-$DEFAULT_ROOT}
  ask2 "Корень установки [$_root]: " "Install root [$_root]: " "$_root"
  _root=$ANSWER
  [ -d "$_root" ] || { warn2 "Каталог не найден: $_root" "Directory not found: $_root"; return 0; }
  _port=$(env_get "$_root/.env" JACKETT_PORT 2>/dev/null || true)
  [ -n "$_port" ] || _port="$JACKETT_PORT"
  JACKETT_PORT=$_port
  ROOT=$_root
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
  if command -v ip >/dev/null 2>&1; then
    ip -o -4 addr show scope global 2>/dev/null | awk '{split($4, a, "/"); if (a[1] != "") print a[1]}'
  fi
  if command -v hostname >/dev/null 2>&1; then
    hostname -I 2>/dev/null | tr ' ' '\n'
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
  cat >"$_gfile" <<EOF
GATEWAY_LISTEN=0.0.0.0:8123
GATEWAY_MODE=$GATEWAY_MODE
GATEWAY_HOSTS=$GATEWAY_HOSTS
GATEWAY_UPSTREAM=$GATEWAY_UPSTREAM
EOF
  chmod 600 "$_gfile"
}

select_gateway_indexers() {
  _list=$(list_indexers)
  if [ -z "$_list" ]; then
    GATEWAY_INDEXERS=""
    return 0
  fi
  show_indexers "$_list"
  if [ -n "$GATEWAY_INDEXERS" ]; then
    log2 "Сейчас через gateway: $GATEWAY_INDEXERS" "Currently through the gateway: $GATEWAY_INDEXERS"
    ask2 "  Номера индексов через gateway (пусто = оставить текущие, all = все): " "  Index numbers through the gateway (empty = keep current, all = all): " ""
  else
    ask2 "  Номера индексов через gateway (all или пусто = все): " "  Index numbers through the gateway (all or empty = all): " ""
  fi
  _choice=$ANSWER
  if [ -z "$_choice" ]; then
    if [ -n "$GATEWAY_INDEXERS" ]; then
      return 0
    fi
    GATEWAY_INDEXERS=$(printf '%s\n' "$_list" | paste -sd, -)
    return 0
  fi
  case "$_choice" in
    all|ALL|все|Все)
      GATEWAY_INDEXERS=$(printf '%s\n' "$_list" | paste -sd, -)
      return 0
      ;;
  esac
  if printf '%s' "$_choice" | grep -q '[^0-9, ]'; then
    GATEWAY_INDEXERS=$(printf '%s' "$_choice" | tr -d ' ' | tr ',' '\n' | sed '/^$/d' | paste -sd, -)
    return 0
  fi
  _selected=""
  _i=0
  while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    _i=$((_i + 1))
    _hit=0
    for _want in $(printf '%s' "$_choice" | tr ',' ' '); do
      if [ "$_want" = "$_i" ]; then
        _hit=1
      fi
    done
    if [ "$_hit" = "1" ]; then
      if [ -z "$_selected" ]; then
        _selected="$_id"
      else
        _selected="$_selected,$_id"
      fi
    fi
  done <<EOF
$_list
EOF
  if [ -z "$_selected" ]; then
    GATEWAY_INDEXERS=$(printf '%s\n' "$_list" | paste -sd, -)
  else
    GATEWAY_INDEXERS="$_selected"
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
    menu_opt 1 "секунды" "seconds"
    menu_opt 2 "минуты" "minutes"
    menu_opt 3 "часы" "hours"
    menu_opt 4 "дни" "days"
    printf '\n'
    ask2 "  Единица [$_unit]: " "  Unit [$_unit]: " "$_unit"
    case "$ANSWER" in
      1|2|3|4) _unit=$ANSWER ;;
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

ask_gateway() {
  _gw_default="n"
  [ "$GATEWAY_ENABLED" = "1" ] && _gw_default="y"
  if ! confirm2 "  Настроить gateway/прокси для доступа к индексерам?" "  Configure a gateway/proxy for indexer access?" "$_gw_default"; then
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
    TS_PROXYURL=""
    TS_PROXYMODE="tracker"
    MEDIA_API_PROXY=""
    return 0
  fi

  GATEWAY_ENABLED="1"
  ask2 "  Тип gateway (http/socks5/socks4) [$GATEWAY_TYPE]: " "  Gateway type (http/socks5/socks4) [$GATEWAY_TYPE]: " "$GATEWAY_TYPE"
  case "$ANSWER" in
    http|HTTP) GATEWAY_TYPE="http" ;;
    socks5|SOCKS5|socks5h|SOCKS5H) GATEWAY_TYPE="socks5" ;;
    socks4|SOCKS4|socks4a|SOCKS4A) GATEWAY_TYPE="socks4" ;;
    *) warn2 "Неизвестный тип, использую http" "Unknown type, using http"; GATEWAY_TYPE="http" ;;
  esac

  section "Куда отправлять трафик выбранных индексов" "Where to send traffic for the selected indexers"
  menu_opt 1 "Локальный адрес этой машины + порт прокси/VPN-клиента" "A local address of this machine + the proxy/VPN client port"
  menu_opt 2 "Отдельный (удалённый) gateway host:port" "A separate (remote) gateway host:port"
  printf '\n'
  ask2 "  Вариант [1]: " "  Option [1]: " "1"
  _where=$ANSWER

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

  if confirm2 "  Применять gateway ко всем индексерам?" "  Apply the gateway to all indexers?"; then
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

  if confirm2 "  Применить gateway к TorrServer (tracker-трафик)?" "  Apply the gateway to TorrServer (tracker traffic)?"; then
    GATEWAY_TORRSERVER="1"
  else
    GATEWAY_TORRSERVER="0"
    TS_PROXYURL=""
    TS_PROXYMODE="tracker"
  fi

  MEDIA_API_PROXY=""
  GATEWAY_MEDIA_API="0"
  if [ "$GATEWAY_TYPE" = "http" ]; then
    if confirm2 "  Применить gateway к прямым запросам media-api?" "  Apply the gateway to media-api direct requests?"; then
      GATEWAY_MEDIA_API="1"
      MEDIA_API_PROXY="$GATEWAY_UPSTREAM"
    fi
  else
    warn2 "media-api без сторонних библиотек умеет только HTTP-прокси; для SOCKS он не настраивается." "media-api uses only the standard library and supports HTTP proxies only; SOCKS is not configured for it."
  fi
}

fresh_questionnaire() {
  section "Установка с нуля" "Fresh install"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  case "$ROOT" in
    /*) ;;
    *) die2 "Нужен абсолютный путь" "An absolute path is required" ;;
  esac

  _ip=$(detect_ip)
  ask2 "LAN-адрес сервера [$_ip]: " "Server LAN address [$_ip]: " "$_ip"
  LAN_IP=$ANSWER

  ask2 "Часовой пояс [$TZ_DEFAULT]: " "Time zone [$TZ_DEFAULT]: " "$TZ_DEFAULT"
  TZ_DEFAULT=$ANSWER

  if confirm2 "Установить Jellyfin (опционально)?" "Install Jellyfin (optional)?"; then
    INSTALL_JELLYFIN="1"
  else
    INSTALL_JELLYFIN="0"
  fi
  ask_ports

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

  # Indexers are chosen after Jackett starts, from its live catalogue: the
  # installer prints the list and asks for numbers.  Meta-search and gateway
  # stay in "Change settings only" so a fresh install has no extra URLs.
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

  INDEXER_ALLOWLIST=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  INDEXER_PRIORITY=$(env_get "$_envfile" INDEXER_PRIORITY)
  [ -n "$INDEXER_PRIORITY" ] || INDEXER_PRIORITY="$INDEXER_ALLOWLIST"

  _secrets="$ROOT/secrets/secrets.json"
  if [ -f "$_secrets" ]; then
    QBT_USER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("qbittorrent_user") or "admin")' "$_secrets" 2>/dev/null || echo admin)
    QBT_PASS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("qbittorrent_password") or "")' "$_secrets" 2>/dev/null || echo "")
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
  _gfile="$ROOT/secrets/gateway.env"
  if [ -f "$_gfile" ]; then
    _g_upstream=$(env_get "$_gfile" GATEWAY_UPSTREAM)
    if [ -n "$_g_upstream" ]; then
      GATEWAY_ENABLED="1"
      GATEWAY_UPSTREAM="$_g_upstream"
      GATEWAY_MODE=$(env_get "$_gfile" GATEWAY_MODE)
      [ -n "$GATEWAY_MODE" ] || GATEWAY_MODE="selected"
      GATEWAY_HOSTS=$(env_get "$_gfile" GATEWAY_HOSTS)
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
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    log2 "Сейчас включён gateway: $GATEWAY_TYPE $GATEWAY_HOST:$GATEWAY_PORT ($GATEWAY_MODE)" "Gateway is enabled: $GATEWAY_TYPE $GATEWAY_HOST:$GATEWAY_PORT ($GATEWAY_MODE)"
  else
    log2 "Gateway сейчас выключен" "Gateway is currently disabled"
  fi
  ask_gateway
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
    menu_opt 1 "Порты" "Ports"
    menu_opt 2 "Папки медиатеки" "Media directories"
    menu_opt 3 "Логин/пароль qBittorrent" "qBittorrent username/password"
    menu_opt 4 "PIN для скачивания" "Download PIN"
    menu_opt 5 "Защита PIN" "PIN protection"
    menu_opt 6 "Срок сессии PIN" "PIN session lifetime"
    menu_opt 7 "Мета-поиск" "Meta-search"
    menu_opt 8 "Gateway/прокси" "Gateway/proxy"
    menu_opt 9 "Индексы Jackett" "Jackett indexers"
    menu_opt 10 "Добавить индекс из каталога Jackett" "Add an indexer from the Jackett catalogue"
    menu_opt 0 "Готово, применить" "Done, apply"
    printf '\n'
    ask2 "  Шаг [0]: " "  Step [0]: " "0"
    case "$ANSWER" in
      1) step_ports ;;
      2) step_directories ;;
      3) step_qbt ;;
      4) step_pin ;;
      5) step_pin_policy ;;
      6) step_pin_session ;;
      7) step_meta ;;
      8) step_gateway ;;
      9) step_indexers ;;
      10) indexer_add_menu ;;
      0|q|Q) break ;;
      *) warn2 "Неизвестный шаг: $ANSWER" "Unknown step: $ANSWER" ;;
    esac
  done
}

existing_questionnaire() {
  section "Настройка уже установленного экземпляра" "Configure an existing instance"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _ip=$(detect_ip)
  ask2 "LAN-адрес сервера [$_ip]: " "Server LAN address [$_ip]: " "$_ip"
  LAN_IP=$ANSWER

  section "Что сделать?" "What would you like to do?"
  menu_opt 1 "Полная настройка (все шаги)" "Full configuration (all steps)"
  menu_opt 2 "Advanced: выбрать отдельные шаги" "Advanced: choose individual steps"
  menu_opt 3 "Применить без изменений" "Apply without changes"
  printf '\n'
  ask2 "  Вариант [1]: " "  Option [1]: " "1"
  case "$ANSWER" in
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
      step_indexers
      ;;
  esac

  [ -n "$INDEXER_ALLOWLIST" ] || INDEXER_ALLOWLIST=$(env_get "$_envfile" INDEXER_ALLOWLIST)
  [ -n "$INDEXER_PRIORITY" ] || INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
  finalize_gateway_hosts
}

settings_questionnaire() {
  section "Изменение настроек" "Change settings"
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _ip=$(env_get "/etc/default/media-api" JACKETT_PUBLIC | sed 's|^[a-zA-Z]*://||; s|:.*||; s|/.*||')
  [ -n "$_ip" ] || _ip=$(detect_ip)
  ask2 "LAN-адрес сервера [$_ip]: " "Server LAN address [$_ip]: " "$_ip"
  LAN_IP=$ANSWER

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

  compose_up || die2 "docker compose завершился с ошибкой" "docker compose failed"

  log2 "Жду Jackett..." "Waiting for Jackett..."
  wait_for_file "$ROOT/jackett/config/Jackett/ServerConfig.json" "Jackett" 120 || true
  write_jackett_config || warn2 "Не удалось записать конфигурацию Jackett; настройте прокси вручную" "Could not write the Jackett configuration; configure the proxy manually"
  compose_restart jackett
  if jackett_ensure_running; then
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
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

  start_media_api || true
  configure_torrserver_torznab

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

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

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
  for _f in gateway_proxy.py health.sh prepare-lampa.py warm_indexer.py indexer_tool.py; do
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

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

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
  section "Обновление софта и плагина" "Update software and plugin"
  _uq_root=$(env_get "/etc/default/media-api" MEDIA_ROOT 2>/dev/null || true)
  [ -n "$_uq_root" ] || _uq_root="$DEFAULT_ROOT"
  ask2 "Корень установки [$_uq_root]: " "Install root [$_uq_root]: " "$_uq_root"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _uq_ip=$(env_get "/etc/default/media-api" JACKETT_PUBLIC | sed 's|^[a-zA-Z]*://||; s|:.*||; s|/.*||')
  [ -n "$_uq_ip" ] || _uq_ip=$(detect_ip)
  ask2 "LAN-адрес сервера [$_uq_ip]: " "Server LAN address [$_uq_ip]: " "$_uq_ip"
  LAN_IP=$ANSWER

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

  log2 "Генерирую setup.js..." "Generating setup.js..."
  if MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
     TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
     python3 "$ROOT/scripts/prepare-lampa.py"; then
    ok_line "setup.js обновлён: перезагрузите Lampa (Ctrl+F5)" \
      "setup.js updated: reload Lampa (Ctrl+F5)"
  else
    warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"
  fi

  if [ "$_h_plugin" != "$(file_hash "$ROOT/lampa/html/plugins/modification.js")" ]; then
    ok_line "Плагин Lampa обновлён" "Lampa plugin updated"
  fi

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
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    [ -n "$GATEWAY_UPSTREAM" ] || GATEWAY_UPSTREAM=$(build_upstream_url)
    kv2 "Gateway:" "Gateway:" "$GATEWAY_UPSTREAM ($GATEWAY_MODE)"
    if [ "$GATEWAY_MODE" = "selected" ]; then
      kv2 "Gateway hosts:" "Gateway hosts:" "${GATEWAY_HOSTS:-—}"
    fi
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
  printf '\n  %sLanguage / Язык%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
  printf '  %s1)%s Русский\n' "$C_BOLD$C_CYAN" "$C_RESET"
  printf '  %s2)%s English\n\n' "$C_BOLD$C_CYAN" "$C_RESET"
  ask "  Выберите / Choose [1]: " "1"
  case "$ANSWER" in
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
  select_language
  need_root
  WORKDIR=$(mktemp -d)
  trap 'rm -rf "$WORKDIR"' EXIT INT TERM

  if [ -n "$LAMPA_MODE" ]; then
    MODE="$LAMPA_MODE"
  elif [ "$NONINTERACTIVE" = "1" ]; then
    MODE="fresh"
  else
    banner
    menu_opt 1 "Установить с нуля" "Fresh install"
    menu_opt 2 "Настроить уже установленный экземпляр (полная / advanced)" "Configure an existing instance (full / advanced)"
    menu_opt 3 "Изменить только настройки (PIN, пути, порты, gateway, индексы)" "Change settings only (PIN, paths, ports, gateway, indexers)"
    menu_opt 4 "Добавить индекс из каталога Jackett" "Add an indexer from the Jackett catalogue"
    menu_opt 5 "Настроить индексы в веб-интерфейсе Jackett" "Configure indexers in the Jackett web UI"
    menu_opt 6 "Обновить софт и плагин (без перенастройки)" "Update software and plugin (without reconfiguring)"
    menu_opt 7 "Удалить Lampa (веб-интерфейс)" "Remove Lampa (web UI)"
    menu_opt 8 "Удалить стек (выбрать папки и данные)" "Remove the stack (choose folders and data)"
    menu_opt 9 "Выход" "Exit"
    printf '\n'
    ask2 "Выберите пункт [1]: " "Choose an option [1]: " "1"
    case "$ANSWER" in
      1) MODE="fresh" ;;
      2) MODE="existing" ;;
      3) MODE="settings" ;;
      4) indexer_add_menu; exit 0 ;;
      5) indexer_web_menu; exit 0 ;;
      6) update_install; exit 0 ;;
      7) uninstall_lampa; exit 0 ;;
      8) uninstall_stack; exit 0 ;;
      9|q|Q) exit 0 ;;
      *) die2 "Неизвестный пункт: $ANSWER" "Unknown option: $ANSWER" ;;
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
