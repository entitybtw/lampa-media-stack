#!/usr/bin/env sh
# Lampa media stack installer.
#
#   curl -fsSL https://git.entitybtw.ru/entitybtw/lampa-media-stack/raw/main/install.sh | sudo sh
#   sudo sh install.sh
#
# The script contains no indexer names or tracker domains.  It discovers the
# indexers that are already configured in Jackett and lets the user choose
# which of them this installation should use.  Secrets are written only to
# the install root and /etc/default/media-api, never into this repository.

set -eu

REPO_URL="${REPO_URL:-https://git.entitybtw.ru/entitybtw/lampa-media-stack.git}"
REPO_ARCHIVE="${REPO_ARCHIVE:-${REPO_URL%.git}/archive/main.tar.gz}"
LAMPA_URL="${LAMPA_URL:-https://github.com/yumata/lampa/archive/refs/heads/main.tar.gz}"
TORRSERVER_RELEASE="${TORRSERVER_RELEASE:-https://github.com/YouROK/TorrServer/releases/latest/download}"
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
TS_ARCH=""
TORRSERVER_BINARY=""
WORKDIR=""
SRC=""
COMPOSE=""

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------

TTY=""
if ( : </dev/tty ) 2>/dev/null; then
  TTY="/dev/tty"
fi

UI_LANG="ru"

log() {
  printf '  %s\n' "$*"
}

warn() {
  printf '  ! %s\n' "$*" >&2
}

die() {
  if [ "$UI_LANG" = "en" ]; then
    printf '\nError: %s\n' "$*" >&2
  else
    printf '\nОшибка: %s\n' "$*" >&2
  fi
  exit 1
}

ask() {
  _prompt=$1
  _default=${2-}
  if [ -n "$TTY" ]; then
    printf '%s' "$_prompt" >"$TTY"
    IFS= read -r ANSWER <"$TTY" || ANSWER=""
  else
    printf '%s' "$_prompt"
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
  if [ -n "$TTY" ]; then
    printf '%s' "$_prompt" >"$TTY"
    if command -v stty >/dev/null 2>&1; then
      stty -echo <"$TTY" 2>/dev/null || true
      IFS= read -r ANSWER <"$TTY" || ANSWER=""
      stty echo <"$TTY" 2>/dev/null || true
      printf '\n' >"$TTY"
    else
      IFS= read -r ANSWER <"$TTY" || ANSWER=""
    fi
  else
    printf '%s' "$_prompt"
    IFS= read -r ANSWER || ANSWER=""
  fi
  if [ -z "$ANSWER" ]; then
    ANSWER="$_default"
  fi
  return 0
}

confirm() {
  if [ "${2:-n}" = "y" ]; then
    ask "$1 [Y/n]: " "y"
    case "$ANSWER" in
      n|N|no|NO|No|нет|Нет|н|Н) return 1 ;;
      *) return 0 ;;
    esac
  fi
  ask "$1 [y/N]: " "n"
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

check_prerequisites() {
  _missing=""
  for _cmd in curl tar python3 ffmpeg ffprobe; do
    command -v "$_cmd" >/dev/null 2>&1 || _missing="$_missing $_cmd"
  done
  if [ -n "$_missing" ]; then
    log2 "Не найдены:$_missing" "Missing:$_missing"
    if confirm2 "Установить недостающие пакеты (python3, ffmpeg, curl, tar)?" "Install the missing packages (python3, ffmpeg, curl, tar)?"; then
      install_pkgs python3 ffmpeg curl tar || die2 "Не удалось установить пакеты:$_missing" "Could not install packages:$_missing"
    else
      die2 "Установите вручную:$_missing" "Install them manually:$_missing"
    fi
  fi

  if ! command -v docker >/dev/null 2>&1; then
    if confirm2 "Docker не найден. Установить Docker?" "Docker was not found. Install Docker?"; then
      curl -fsSL https://get.docker.com | sh || die2 "Не удалось установить Docker" "Could not install Docker"
      systemctl enable --now docker >/dev/null 2>&1 || true
    else
      die2 "Docker обязателен" "Docker is required"
    fi
  fi

  if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE="docker-compose"
  else
    die2 "Нужен Docker Compose v2 (docker compose) или docker-compose" "Docker Compose v2 (docker compose) or docker-compose is required"
  fi

  if ! command -v systemctl >/dev/null 2>&1; then
    warn2 "systemd не найден: media-api не будет установлен как служба" "systemd was not found: media-api will not be installed as a service"
  fi
}

# --------------------------------------------------------------------------
# Source files
# --------------------------------------------------------------------------

prepare_source() {
  _dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || pwd)
  if [ -f "$_dir/media_api.py" ] && [ -f "$_dir/modification.js" ]; then
    SRC="$_dir"
    return 0
  fi
  if command -v git >/dev/null 2>&1; then
    if git clone --depth 1 "$REPO_URL" "$WORKDIR/repo" >/dev/null 2>&1; then
      SRC="$WORKDIR/repo"
      return 0
    fi
  fi
  for _url in "$REPO_ARCHIVE" "${REPO_URL%.git}/archive/refs/heads/main.tar.gz"; do
    if curl -fsSL "$_url" -o "$WORKDIR/repo.tar.gz" 2>/dev/null; then
      mkdir -p "$WORKDIR/repo"
      tar -xzf "$WORKDIR/repo.tar.gz" -C "$WORKDIR/repo" --strip-components=1 2>/dev/null || continue
      SRC="$WORKDIR/repo"
      return 0
    fi
  done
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
  log2 "Скачиваю Lampa..." "Downloading Lampa..."
  curl -fsSL "$LAMPA_URL" -o "$_tmp/lampa.tar.gz" || die2 "Не удалось скачать Lampa" "Could not download Lampa"
  tar -xzf "$_tmp/lampa.tar.gz" -C "$_tmp" --strip-components=1 || die2 "Не удалось распаковать Lampa" "Could not unpack Lampa"
  cp -a "$_tmp/." "$_html/"
  log2 "Lampa: файлы установлены" "Lampa: files installed"
}

install_torrserver_binary() {
  case "$(uname -m)" in
    x86_64|amd64) TS_ARCH="amd64" ;;
    aarch64|arm64) TS_ARCH="arm64" ;;
    armv7l|armv7) TS_ARCH="arm7" ;;
    i386|i686) TS_ARCH="386" ;;
    *) die2 "Неизвестная архитектура: $(uname -m)" "Unknown architecture: $(uname -m)" ;;
  esac
  TORRSERVER_BINARY="TorrServer-gst-linux-$TS_ARCH"
  _bin="$ROOT/torrserver-gst/$TORRSERVER_BINARY"
  mkdir -p "$ROOT/torrserver-gst"
  if [ -x "$_bin" ]; then
    log2 "TorrServer: бинарник уже есть" "TorrServer: binary already present"
    return 0
  fi
  log2 "Скачиваю TorrServer ($TS_ARCH)..." "Downloading TorrServer ($TS_ARCH)..."
  curl -fL "$TORRSERVER_RELEASE/$TORRSERVER_BINARY" -o "$_bin" || die2 "Не удалось скачать TorrServer" "Could not download TorrServer"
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
  python3 - "$_conf" "$QBT_USER" "$QBT_PASS" <<'PY'
import base64
import hashlib
import os
import sys

path, user, password = sys.argv[1:4]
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
    "HostHeaderValidation=false",
    "CSRFProtection=false",
    "Address=*",
    "ServerDomains=*",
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
  $COMPOSE $_profiles up -d --build
}

compose_restart() {
  cd "$ROOT"
  $COMPOSE restart "$@" >/dev/null 2>&1 || true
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
  $COMPOSE $_profiles up -d
}

# Recreate the dispatcher so it picks up a rewritten gateway.env.
compose_reload_gateway() {
  [ "$GATEWAY_ENABLED" = "1" ] || return 0
  cd "$ROOT"
  $COMPOSE --profile gateway up -d --no-deps gateway-proxy >/dev/null 2>&1 || \
    $COMPOSE --profile gateway up -d gateway-proxy >/dev/null 2>&1 || true
}

wait_for_file() {
  _file=$1
  _name=$2
  _tries=${3:-90}
  _i=0
  while [ "$_i" -lt "$_tries" ]; do
    [ -f "$_file" ] && return 0
    _i=$((_i + 1))
    sleep 1
  done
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
      200|204|301|302|401|403) return 0 ;;
    esac
    _i=$((_i + 1))
    sleep 1
  done
  warn2 "$_name не отвечает: $_url" "$_name is not responding: $_url"
  return 1
}

# --------------------------------------------------------------------------
# Indexers
# --------------------------------------------------------------------------

indexer_dir() {
  printf '%s/jackett/config/Jackett/Indexers\n' "$ROOT"
}

list_indexers() {
  _dir=$(indexer_dir)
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

select_indexers() {
  _current=${1-}
  _list=$(list_indexers)
  if [ -z "$_list" ]; then
    lprintf '\n  В Jackett пока нет добавленных индексов.\n' '\n  No indexers have been added to Jackett yet.\n'
    lprintf '  Откройте http://%s:%s/ , добавьте нужные индексы и вернитесь сюда.\n' '  Open http://%s:%s/ , add the indexers you need and come back here.\n' "$LAN_IP" "$JACKETT_PORT"
    ask2 "  Нажмите Enter, чтобы проверить снова, или введите ID через запятую: " "  Press Enter to check again, or enter comma-separated IDs: " ""
    _manual=$ANSWER
    if [ -n "$_manual" ]; then
      INDEXER_ALLOWLIST=$(printf '%s' "$_manual" | tr -d ' ' | tr ',' '\n' | sed '/^$/d' | paste -sd, -)
      INDEXER_PRIORITY="$INDEXER_ALLOWLIST"
      return 0
    fi
    _list=$(list_indexers)
    if [ -z "$_list" ]; then
      warn2 "Индексы не найдены. Их можно добавить позже и перезапустить установщик." "No indexers found. You can add them later and re-run the installer."
      INDEXER_ALLOWLIST=""
      INDEXER_PRIORITY=""
      return 0
    fi
  fi

  show_indexers "$_list"
  if [ -n "$_current" ]; then
    log2 "Сейчас используются: $_current" "Currently used: $_current"
  fi
  ask2 "  Выберите номера через запятую, 'all' или оставьте пустым для всех: " "  Choose numbers separated by commas, 'all', or leave empty for all: " ""
  _choice=$ANSWER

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
    lprintf '\n  Срок жизни сессии PIN (сколько действует ввод PIN):\n' '\n  PIN session lifetime (how long an entered PIN stays valid):\n'
    lprintf '    1) секунды\n' '    1) seconds\n'
    lprintf '    2) минуты\n' '    2) minutes\n'
    lprintf '    3) часы\n' '    3) hours\n'
    lprintf '    4) дни\n' '    4) days\n'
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

  lprintf '\n  Куда отправлять трафик выбранных индексов:\n' '\n  Where to send traffic for the selected indexers:\n'
  lprintf '    1) Локальный адрес этой машины + порт прокси/VPN-клиента\n' '    1) A local address of this machine + the proxy/VPN client port\n'
  lprintf '    2) Отдельный (удалённый) gateway host:port\n' '    2) A separate (remote) gateway host:port\n'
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
  lprintf '\n=== Установка с нуля ===\n\n' '\n=== Fresh install ===\n\n'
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

  ask2 "URL публичного мета-поиска (необязательно, можно оставить пустым): " "Public meta-search URL (optional, leave empty to disable): " "$META_SEARCH_BASE"
  META_SEARCH_BASE=$ANSWER
  if [ -n "$META_SEARCH_BASE" ]; then
    ask2 "Название мета-поиска в интерфейсе [$META_SEARCH_NAME]: " "Meta-search display name [$META_SEARCH_NAME]: " "$META_SEARCH_NAME"
    META_SEARCH_NAME=$ANSWER
  fi

  ask_gateway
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
    printf '\n'
    lprintf '  Шаги настройки:\n' '  Configuration steps:\n'
    lprintf '    1) Порты\n' '    1) Ports\n'
    lprintf '    2) Папки медиатеки\n' '    2) Media directories\n'
    lprintf '    3) Логин/пароль qBittorrent\n' '    3) qBittorrent username/password\n'
    lprintf '    4) PIN для скачивания\n' '    4) Download PIN\n'
    lprintf '    5) Защита PIN\n' '    5) PIN protection\n'
    lprintf '    6) Срок сессии PIN\n' '    6) PIN session lifetime\n'
    lprintf '    7) Мета-поиск\n' '    7) Meta-search\n'
    lprintf '    8) Gateway/прокси\n' '    8) Gateway/proxy\n'
    lprintf '    9) Индексы Jackett\n' '    9) Jackett indexers\n'
    lprintf '    0) Готово, применить\n\n' '    0) Done, apply\n\n'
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
      0|q|Q) break ;;
      *) warn2 "Неизвестный шаг: $ANSWER" "Unknown step: $ANSWER" ;;
    esac
  done
}

existing_questionnaire() {
  lprintf '\n=== Настройка уже установленного экземпляра ===\n\n' '\n=== Configure an existing instance ===\n\n'
  ask2 "Корень установки [$DEFAULT_ROOT]: " "Install root [$DEFAULT_ROOT]: " "$DEFAULT_ROOT"
  ROOT=$ANSWER
  [ -d "$ROOT" ] || die2 "Каталог не найден: $ROOT" "Directory not found: $ROOT"

  load_existing_settings

  _ip=$(detect_ip)
  ask2 "LAN-адрес сервера [$_ip]: " "Server LAN address [$_ip]: " "$_ip"
  LAN_IP=$ANSWER

  lprintf '\n  Что сделать?\n' '\n  What would you like to do?\n'
  lprintf '    1) Полная настройка (все шаги)\n' '    1) Full configuration (all steps)\n'
  lprintf '    2) Advanced: выбрать отдельные шаги\n' '    2) Advanced: choose individual steps\n'
  lprintf '    3) Применить без изменений\n\n' '    3) Apply without changes\n\n'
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
  lprintf '\n=== Изменение настроек ===\n\n' '\n=== Change settings ===\n\n'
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
  cp "$SRC/gateway_proxy.py" "$ROOT/scripts/gateway_proxy.py"
  chmod +x "$ROOT/scripts/prepare-lampa.py" "$ROOT/scripts/health.sh" "$ROOT/scripts/warm_indexer.py"

  install_lampa_files
  cp "$SRC/modification.js" "$ROOT/lampa/html/plugins/modification.js"
  cp "$SRC/docker-compose.example.yml" "$ROOT/docker-compose.yml"
  cp "$SRC/torrserver-gst/Dockerfile" "$ROOT/torrserver-gst/Dockerfile"
  cp "$SRC/torrserver-gst/docker-entrypoint.sh" "$ROOT/torrserver-gst/docker-entrypoint.sh"
  install_torrserver_binary

  write_compose_env
  write_secrets
  write_qbt_config
  write_gateway_env

  log2 "Запускаю Docker-стек..." "Starting the Docker stack..."
  compose_up || die2 "docker compose завершился с ошибкой" "docker compose failed"

  log2 "Жду Jackett..." "Waiting for Jackett..."
  wait_for_file "$ROOT/jackett/config/Jackett/ServerConfig.json" "Jackett" 120 || true
  write_jackett_config || warn2 "Не удалось записать конфигурацию Jackett; настройте прокси вручную" "Could not write the Jackett configuration; configure the proxy manually"
  compose_restart jackett
  wait_for_http "http://127.0.0.1:$JACKETT_PORT/" "Jackett" 120 || true

  select_indexers ""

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

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now media-api.service >/dev/null 2>&1 || warn2 "Не удалось запустить media-api" "Could not start media-api"
    systemctl enable --now media-indexer-warm.timer >/dev/null 2>&1 || true
  fi

  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

existing_install() {
  existing_questionnaire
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
  cp "$SRC/gateway_proxy.py" "$ROOT/scripts/gateway_proxy.py"
  cp "$SRC/modification.js" "$ROOT/lampa/html/plugins/modification.js"
  chmod +x "$ROOT/scripts/prepare-lampa.py" "$ROOT/scripts/health.sh" "$ROOT/scripts/warm_indexer.py"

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

  _restart=""
  [ "$_h_qbt" != "$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")" ] && _restart="$_restart qbittorrent"
  [ "$_h_jack" != "$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")" ] && _restart="$_restart jackett"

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

  log2 "Применяю настройки..." "Applying the settings..."
  compose_apply || warn2 "docker compose завершился с ошибкой" "docker compose failed"
  if [ "$_rebuild" = "1" ]; then
    log2 "Пересобираю TorrServer (это может занять несколько минут)..." \
      "Rebuilding TorrServer (this can take a few minutes)..."
    ( cd "$ROOT" && $COMPOSE build torrserver && $COMPOSE up -d torrserver ) || \
      warn2 "Не удалось пересобрать TorrServer" "Could not rebuild TorrServer"
  fi
  [ -n "$_restart" ] && compose_restart $_restart
  if [ "$_media_restart" = "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || warn2 "Не удалось перезапустить media-api" "Could not restart media-api"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now media-indexer-warm.timer >/dev/null 2>&1 || true
  fi

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

  log2 "Проверяю стек..." "Checking the stack..."
  MEDIA_ROOT="$ROOT" MEDIA_API_PORT="$MEDIA_API_PORT" LAN_HOST="$LAN_IP" \
    LAMPA_PORT="$LAMPA_PORT" JACKETT_PORT="$JACKETT_PORT" TORRSERVER_PORT="$TORRSERVER_PORT" \
    JELLYFIN_PORT="$JELLYFIN_PORT" JELLYFIN_ENABLED="$INSTALL_JELLYFIN" \
    HEALTH_QUICK=1 bash "$ROOT/scripts/health.sh" || true

  print_summary
}

settings_install() {
  settings_questionnaire
  check_prerequisites
  prepare_source

  mkdir -p "$ROOT/scripts" "$ROOT/secrets" "$ROOT/api"
  for _f in gateway_proxy.py health.sh prepare-lampa.py warm_indexer.py; do
    [ -f "$ROOT/scripts/$_f" ] || cp "$SRC/$_f" "$ROOT/scripts/$_f"
  done
  chmod +x "$ROOT/scripts/health.sh" "$ROOT/scripts/prepare-lampa.py" \
    "$ROOT/scripts/warm_indexer.py" 2>/dev/null || true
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

  _restart=""
  [ "$_h_qbt" != "$(file_hash "$ROOT/qbittorrent/config/qBittorrent/qBittorrent.conf")" ] && _restart="$_restart qbittorrent"
  [ "$_h_jack" != "$(file_hash "$ROOT/jackett/config/Jackett/ServerConfig.json")" ] && _restart="$_restart jackett"
  if [ "$_h_compose" != "$(file_hash "$ROOT/.env")" ]; then
    _restart="$_restart torrserver"
  fi

  log2 "Применяю настройки..." "Applying the settings..."
  compose_apply || warn2 "docker compose завершился с ошибкой" "docker compose failed"
  [ -n "$_restart" ] && compose_restart $_restart
  if [ "$_h_api" != "$(file_hash "/etc/default/media-api")" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl restart media-api.service >/dev/null 2>&1 || warn2 "Не удалось перезапустить media-api" "Could not restart media-api"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now media-indexer-warm.timer >/dev/null 2>&1 || true
  fi

  log2 "Генерирую setup.js..." "Generating setup.js..."
  MEDIA_ROOT="$ROOT" MEDIA_LAN_IP="$LAN_IP" JACKETT_PORT="$JACKETT_PORT" \
    TORRSERVER_PORT="$TORRSERVER_PORT" MEDIA_API_PORT="$MEDIA_API_PORT" \
    python3 "$ROOT/scripts/prepare-lampa.py" || warn2 "Не удалось сгенерировать setup.js" "Could not generate setup.js"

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
  if [ "$1" = "80" ]; then
    _probe="http://127.0.0.1/"
  else
    _probe="http://127.0.0.1:$1/"
  fi
  _code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$_probe" 2>/dev/null || true)
  case "$_code" in
    200|204|301|302|401|403) printf '%s' 'OK' ;;
    *) printf '%s' '--' ;;
  esac
}

print_summary() {
  _lampa_url=$(host_url "$LAMPA_PORT")
  _api_url=$(host_url "$MEDIA_API_PORT")
  _jackett_url=$(host_url "$JACKETT_PORT")
  _ts_url=$(host_url "$TORRSERVER_PORT")
  _qbt_url=$(host_url "$QBITTORRENT_PORT")
  _lampa_state=$(service_state "$LAMPA_PORT")
  _api_state=$(service_state "$MEDIA_API_PORT")
  _jackett_state=$(service_state "$JACKETT_PORT")
  _ts_state=$(service_state "$TORRSERVER_PORT")
  _qbt_state=$(service_state "$QBITTORRENT_PORT")
  _jellyfin_url=""
  _jellyfin_state=""
  if [ "$INSTALL_JELLYFIN" = "1" ]; then
    _jellyfin_url=$(host_url "$JELLYFIN_PORT")
    _jellyfin_state=$(service_state "$JELLYFIN_PORT")
  fi

  printf '\n'
  printf '============================================================\n'
  lprintf '  Готово. Стек запущен.\n' '  Done. The stack is running.\n'
  printf '%s\n' '------------------------------------------------------------'
  lprintf '  Открыть Lampa:  %s\n' '  Open Lampa:     %s\n' "$_lampa_url"
  printf '\n'
  if [ "$UI_LANG" = "en" ]; then
    printf '  %-14s %-46s %s\n' "Service" "URL" "Status"
  else
    printf '  %-14s %-46s %s\n' "Сервис" "Адрес" "Статус"
  fi
  printf '  %-14s %-46s %s\n' "Lampa" "$_lampa_url" "$_lampa_state"
  printf '  %-14s %-46s %s\n' "media-api" "$_api_url" "$_api_state"
  printf '  %-14s %-46s %s\n' "Jackett" "$_jackett_url" "$_jackett_state"
  printf '  %-14s %-46s %s\n' "TorrServer" "$_ts_url" "$_ts_state"
  printf '  %-14s %-46s %s\n' "qBittorrent" "$_qbt_url" "$_qbt_state"
  if [ -n "$_jellyfin_url" ]; then
    printf '  %-14s %-46s %s\n' "Jellyfin" "$_jellyfin_url" "$_jellyfin_state"
  fi
  if printf '%s %s %s %s %s %s' "$_lampa_state" "$_api_state" "$_jackett_state" "$_ts_state" "$_qbt_state" "$_jellyfin_state" | grep -q -- '--'; then
    printf '\n'
    lprintf '  Некоторые сервисы ещё не отвечают. Проверьте: bash %s/scripts/health.sh\n' '  Some services are not responding yet. Check: bash %s/scripts/health.sh\n' "$ROOT"
  fi
  printf '\n'
  lprintf '  PIN для скачивания: %s\n' '  Download PIN:        %s\n' "$DOWNLOAD_PIN"
  if [ "$PIN_MAX_ATTEMPTS" -gt 0 ] && [ "$PIN_LOCKOUT_SECONDS" -gt 0 ]; then
    lprintf '  Защита PIN:         %s попыток, блокировка %s ч\n' '  PIN protection:     %s attempts, %s h lockout\n' "$PIN_MAX_ATTEMPTS" "$((PIN_LOCKOUT_SECONDS / 3600))"
  else
    lprintf '  Защита PIN:         без ограничения попыток\n' '  PIN protection:     unlimited attempts\n'
  fi
  lprintf '  Сессия PIN:         %s (%s сек)\n' '  PIN session:        %s (%s s)\n' "$(format_duration "$PIN_SESSION_SECONDS")" "$PIN_SESSION_SECONDS"
  printf '  qBittorrent:        %s / %s\n' "$QBT_USER" "$QBT_PASS"
  if [ "$GATEWAY_ENABLED" = "1" ]; then
    [ -n "$GATEWAY_UPSTREAM" ] || GATEWAY_UPSTREAM=$(build_upstream_url)
    printf '  Gateway:            %s (%s)\n' "$GATEWAY_UPSTREAM" "$GATEWAY_MODE"
    if [ "$GATEWAY_MODE" = "selected" ]; then
      printf '  Gateway hosts:      %s\n' "${GATEWAY_HOSTS:-—}"
    fi
  fi
  if [ -n "$INDEXER_ALLOWLIST" ]; then
    lprintf '  Индексы:            %s\n' '  Indexers:           %s\n' "$INDEXER_ALLOWLIST"
  fi
  printf '\n'
  lprintf '  Секреты лежат в %s/secrets/secrets.json и /etc/default/media-api.\n' '  Secrets are stored in %s/secrets/secrets.json and /etc/default/media-api.\n' "$ROOT"
  lprintf '  Не публикуйте эти файлы и сгенерированный setup.js.\n' '  Do not publish these files or the generated setup.js.\n'
  printf '============================================================\n\n'
}

select_language() {
  printf '\n  Language / Язык:\n'
  printf '    1) Русский\n'
  printf '    2) English\n\n'
  ask "  Выберите / Choose [1]: " "1"
  case "$ANSWER" in
    2|en|EN|English|english) UI_LANG="en" ;;
    *) UI_LANG="ru" ;;
  esac
}

main() {
  select_language
  need_root
  WORKDIR=$(mktemp -d)
  trap 'rm -rf "$WORKDIR"' EXIT INT TERM

  printf '\n'
  printf '============================================================\n'
  printf '  Lampa media stack\n'
  lprintf '  Установка и настройка\n' '  Installation and configuration\n'
  printf '============================================================\n\n'
  lprintf '  1) Установить с нуля\n' '  1) Fresh install\n'
  lprintf '  2) Настроить уже установленный экземпляр (полная / advanced)\n' '  2) Configure an existing instance (full / advanced)\n'
  lprintf '  3) Изменить только настройки (PIN, пути, порты, gateway, индексы)\n' '  3) Change settings only (PIN, paths, ports, gateway, indexers)\n'
  lprintf '  4) Выход\n\n' '  4) Exit\n\n'
  ask2 "Выберите пункт [1]: " "Choose an option [1]: " "1"
  case "$ANSWER" in
    1) MODE="fresh" ;;
    2) MODE="existing" ;;
    3) MODE="settings" ;;
    4|q|Q) exit 0 ;;
    *) die2 "Неизвестный пункт: $ANSWER" "Unknown option: $ANSWER" ;;
  esac

  case "$MODE" in
    fresh) fresh_install ;;
    settings) settings_install ;;
    *) existing_install ;;
  esac
}

main "$@"
