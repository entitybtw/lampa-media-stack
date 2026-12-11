#!/usr/bin/env bash
# Quick health check for every service in the media stack.
set -u
fail=0

MEDIA_ROOT=${MEDIA_ROOT:-/opt/media}
MEDIA_API_PORT=${MEDIA_API_PORT:-8099}
LAMPA_PORT=${LAMPA_PORT:-80}
JACKETT_PORT=${JACKETT_PORT:-9117}
TORRSERVER_PORT=${TORRSERVER_PORT:-8090}
JELLYFIN_PORT=${JELLYFIN_PORT:-8096}
JELLYFIN_ENABLED=${JELLYFIN_ENABLED:-0}
LAN_HOST=${LAN_HOST:-YOUR_LAN_IP}
QUICK=${HEALTH_QUICK:-0}
export MEDIA_ROOT MEDIA_API_PORT

check() {
  local name=$1 url=$2 pattern=${3:-}
  local body max=20
  [ "$QUICK" = "1" ] && max=5
  body=$(curl -fsS --max-time "$max" "$url" 2>/dev/null) || {
    echo "FAIL  $name  ($url)"
    fail=1
    return
  }
  if [ -n "$pattern" ] && ! grep -q "$pattern" <<<"$body"; then
    echo "FAIL  $name  (unexpected answer)"
    fail=1
    return
  fi
  echo "ok    $name"
}

# Jackett is restarted by an update and can take a few seconds to open its
# port again.  Wait for the web UI before testing the API, otherwise a normal
# restart looks like a broken stack.
jackett_wait() {
  local i=0 max=45 code
  [ "$QUICK" = "1" ] && max=20
  while [ "$i" -lt "$max" ]; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
      "http://127.0.0.1:$JACKETT_PORT/UI/Login" 2>/dev/null || true)
    case "$code" in
      200|204|301|302|401|403) return 0 ;;
    esac
    i=$((i + 1))
    sleep 1
  done
  return 1
}

if [ "$JELLYFIN_ENABLED" = "1" ]; then
  check "Jellyfin" "http://127.0.0.1:$JELLYFIN_PORT/health"
fi
check "TorrServer" "http://127.0.0.1:$TORRSERVER_PORT/echo"

# TorrServer's built-in torrent search is optional and off by default, so it must
# not fail the stack.  Its Torznab client is what the installer points at
# media-api; when it is enabled it is a useful second end-to-end check.
ts_settings=$(curl -sS --max-time 10 -X POST -H 'Content-Type: application/json' \
  -d '{"action":"get"}' "http://127.0.0.1:$TORRSERVER_PORT/settings" 2>/dev/null || true)
ts_torznab=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("unknown"); sys.exit(0)
urls = d.get("TorznabUrls") or []
print("on" if d.get("EnableTorznabSearch") and urls else "off")
' <<<"$ts_settings" 2>/dev/null || echo unknown)
if [ "$QUICK" = "1" ]; then
  echo "skip  TorrServer Torznab (quick mode)"
elif [ "$ts_torznab" = "off" ]; then
  echo "skip  TorrServer Torznab (not configured; Lampa searches through media-api)"
elif [ "$ts_torznab" = "unknown" ]; then
  echo "warn  TorrServer Torznab (settings are not readable)"
else
  ts_answer=$(curl -sS --max-time 120 \
    "http://127.0.0.1:$TORRSERVER_PORT/torznab/search/?query=%D0%9A%D1%83%D1%85%D0%BD%D1%8F" 2>/dev/null || true)
  if python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if isinstance(d,list) and d else 1)' \
       <<<"$ts_answer" 2>/dev/null; then
    echo "ok    TorrServer Torznab"
  else
    echo "warn  TorrServer Torznab (enabled but returned no releases)"
  fi
fi

indexer_dir="$MEDIA_ROOT/jackett/config/Jackett/Indexers"
indexers=""
if [ -d "$indexer_dir" ]; then
  indexers=$(for f in "$indexer_dir"/*.json; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .json)
    case "$name" in
      *.bak|*.disabled) continue ;;
    esac
    printf '%s\n' "$name"
  done | sort)
fi
indexer_count=$(printf '%s\n' "$indexers" | sed '/^$/d' | wc -l | tr -d ' ')
if [ "$indexer_count" -gt 0 ]; then
  echo "ok    Jackett indexers ($indexer_count configured)"
else
  echo "warn  Jackett indexers (none configured yet)"
fi

jackett_key=$(python3 -c 'import json,os; print(json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "jackett/config/Jackett/ServerConfig.json")))["APIKey"])' 2>/dev/null || true)
if [ -z "$jackett_key" ]; then
  echo "FAIL  Jackett (no API key)"
  fail=1
elif ! jackett_wait; then
  echo "FAIL  Jackett (not responding on 127.0.0.1:$JACKETT_PORT)"
  fail=1
else
  check "Jackett" "http://127.0.0.1:$JACKETT_PORT/api/v2.0/indexers/all/results/torznab/api?apikey=${jackett_key}&t=caps" "<caps>"
fi

# The aggregate feed should answer with at least one release.  This is the
# same path Lampa uses: media-api fans the query out to Jackett.  A cold
# indexer can legitimately miss the first query, so try a few titles.
sources=""
if [ "$indexer_count" -eq 0 ]; then
  echo "skip  Sources (no indexers configured yet)"
elif [ "$QUICK" = "1" ]; then
  echo "skip  Sources (quick mode)"
else
for query in "Менталист" "Кухня" "Шерлок"; do
  part=$(curl -fsS --max-time 120 --get --data-urlencode "q=$query" \
    "http://127.0.0.1:$MEDIA_API_PORT/torznab/api" 2>/dev/null || true)
  sources="$sources
$part"
  grep -q "<item>" <<<"$sources" && break
done
if [ -z "$sources" ]; then
  echo "FAIL  Sources  (no answer from media-api)"
  fail=1
elif ! grep -q "<item>" <<<"$sources"; then
  echo "FAIL  Sources  (media-api returned no releases)"
  fail=1
else
  echo "ok    Sources (media-api returns releases)"
fi
fi

# A cold indexer can take ~64 seconds to solve Cloudflare.  Jackett's 60-second
# default times out before the challenge finishes; 120 seconds is required.
flare_timeout=$(python3 - <<'PY' 2>/dev/null
import json
import os
print(json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "jackett/config/Jackett/ServerConfig.json"))).get("FlareSolverrMaxTimeout"))
PY
)
if [ "$flare_timeout" = "120000" ]; then
  echo "ok    Jackett FlareSolverr timeout (120000 ms)"
else
  echo "FAIL  Jackett FlareSolverr timeout ($flare_timeout ms, want 120000)"
  fail=1
fi

api_timeout=30
[ "$QUICK" = "1" ] && api_timeout=5
api_health=$(curl -fsS --max-time "$api_timeout" "http://127.0.0.1:$MEDIA_API_PORT/health" 2>/dev/null || true)
api_state=$(printf '%s' "$api_health" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("bad"); sys.exit(0)
if d.get("qbt") is not True or not d.get("jackett_public"):
    print("bad"); sys.exit(0)
if int(d.get("torznab_indexers") or 0) <= 0:
    print("noindexers"); sys.exit(0)
print("ok")
' 2>/dev/null || true)
case "$api_state" in
  ok)
    echo "ok    Aggregator (Jackett)" ;;
  noindexers)
    echo "skip  Aggregator (media-api is up; add indexers to enable search)" ;;
  *)
    echo "FAIL  Aggregator (bad /health answer)"
    fail=1 ;;
esac

# The local player and its hls.js are served by media-api itself.  A missing
# player.html or hls.js silently breaks every local file, so check both.
check "Player page" "http://127.0.0.1:$MEDIA_API_PORT/player" "Плеер"
check "hls.js" "http://127.0.0.1:$MEDIA_API_PORT/hls.js" "Hls"

# The warm timer rotates through real titles every 10 minutes, so the
# Cloudflare cookie never goes stale enough for a user search to pay the
# cold-start solve.
warm_state=$(python3 - <<'PY' 2>/dev/null
import json, time
try:
    import os
    d = json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "api/indexer-warm.json")))
    age = int(time.time()) - int(d.get("ts") or 0)
    print(d.get("status") or "unknown", age, d.get("elapsed") or 0, d.get("query") or "")
except Exception:
    print("missing 999999 0")
PY
)
read -r warm_status warm_age warm_elapsed warm_query <<<"$warm_state"
if [ "$warm_status" = "ok" ] && [ "$warm_age" -le 1800 ]; then
  echo "ok    Indexer warm (${warm_age}s ago, ${warm_elapsed}s, ${warm_query})"
elif [ "$warm_status" = "no-indexer" ]; then
  echo "skip  Indexer warm (no configured indexer)"
elif [ "$warm_status" = "missing" ] || [ "$warm_status" = "unknown" ]; then
  # The timer starts two minutes after boot and then runs every ten minutes.
  # A fresh install legitimately has no status file yet.
  echo "skip  Indexer warm (not run yet; the timer will warm it)"
else
  # A failed warm only costs a slower first search; the timer retries it.
  echo "warn  Indexer warm (status=$warm_status, age=${warm_age}s)"
fi
if systemctl is-enabled --quiet media-indexer-warm.timer && systemctl is-active --quiet media-indexer-warm.timer; then
  echo "ok    Indexer warm timer"
else
  echo "FAIL  Indexer warm timer is not active"
  fail=1
fi

# Some indexers transliterate Cyrillic titles unless this option is disabled.
# Check the first configured indexer that exposes it, without naming any
# particular indexer.
strip=""
for f in "$indexer_dir"/*.json; do
  [ -f "$f" ] || continue
  case "$f" in
    *.bak|*.disabled) continue ;;
  esac
  value=$(python3 - "$f" <<'PY' 2>/dev/null
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(0)
for item in data:
    if isinstance(item, dict) and item.get("id") == "striprussianletters":
        print(item.get("value"))
        break
PY
)
  if [ -n "$value" ]; then
    strip="$value"
    break
  fi
done
if [ -z "$strip" ]; then
  echo "skip  Cyrillic option (no indexer exposes it)"
elif [ "$strip" = "False" ]; then
  echo "ok    Cyrillic titles (striprussianletters=false)"
else
  # The installer rewrites this option, but an indexer added in Jackett's web
  # UI can keep the default.  Warn instead of failing the whole stack.
  echo "warn  Cyrillic titles (striprussianletters=$strip, want False)"
fi

cyrillic=""
if [ "$QUICK" = "1" ]; then
  echo "skip  Cyrillic search (quick mode)"
else
cyrillic=$(curl -fsS --max-time 120 --get --data-urlencode "q=Менталист" \
  "http://127.0.0.1:$MEDIA_API_PORT/torznab/api" 2>/dev/null || true)
if grep -q "Менталист" <<<"$cyrillic"; then
  echo "ok    Cyrillic search"
else
  echo "warn  Cyrillic search (no Cyrillic titles in the first answer)"
fi
fi

# AVI releases need the GStreamer transcode flag or playback fails with
# "unsupported container; only Matroska/WebM is supported: AVI".
gst_timeout=20
[ "$QUICK" = "1" ] && gst_timeout=5
gst=$(curl -fsS --max-time "$gst_timeout" "http://127.0.0.1:$TORRSERVER_PORT/gst/settings" 2>/dev/null || true)
if python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d["config"].get("TranscodeAVI") else 1)' <<<"$gst" 2>/dev/null; then
  echo "ok    GStreamer (TranscodeAVI=true)"
else
  # AVI is a niche container; the rest of the stack is healthy without this
  # flag.  Keep it visible as a warning instead of failing the whole check.
  echo "warn  GStreamer (TranscodeAVI is off; AVI playback may fail)"
fi

check "Lampa" "http://127.0.0.1:$LAMPA_PORT/" "Lampa"
check "Lampa setup" "http://127.0.0.1:$LAMPA_PORT/setup.js" "jackett_key"
check "Media API" "http://127.0.0.1:$MEDIA_API_PORT/health" '"qbt": true'
check "Lampa plugin" "http://127.0.0.1:$LAMPA_PORT/plugins/modification.js" "media: helper loaded"

echo
if [ "$fail" -ne 0 ]; then
  echo "Some services are unhealthy. Logs: docker compose logs <service>"
  exit 1
fi

echo "All services are up."
echo "Lampa:      http://${LAN_HOST}:${LAMPA_PORT}/"
if [ "$JELLYFIN_ENABLED" = "1" ]; then
  echo "Jellyfin:   http://${LAN_HOST}:${JELLYFIN_PORT}/"
fi
echo "Jackett:    http://${LAN_HOST}:${JACKETT_PORT}/"
echo "TorrServer: http://${LAN_HOST}:${TORRSERVER_PORT}/"
