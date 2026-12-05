#!/usr/bin/env bash
# Quick health check for every service in the media stack.
set -u
fail=0

MEDIA_ROOT=${MEDIA_ROOT:-/opt/media}
MEDIA_API_PORT=${MEDIA_API_PORT:-8099}
export MEDIA_ROOT MEDIA_API_PORT
LAN_HOST=${LAN_HOST:-YOUR_LAN_IP}

check() {
  local name=$1 url=$2 pattern=${3:-}
  local body
  body=$(curl -fsS --max-time 20 "$url" 2>/dev/null) || {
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

check "Jellyfin"    "http://127.0.0.1:8096/health"
check "TorrServer"  "http://127.0.0.1:8090/echo"
check "TorrServer search" "http://127.0.0.1:8090/search/?query=%D0%BC%D0%B0%D1%82%D1%80%D0%B8%D1%86%D0%B0" '"Title"'

# The aggregate feed must contain the Russian trackers and the Knaben
# meta-search.  tracker is intentionally not required: media-api returns as
# soon as tracker, tracker and Knaben are in hand, so a slower foreign
# indexer may legitimately be absent from the first page.
# The aggregator returns as soon as the useful trackers answer, so a single
# cold query can legitimately miss one source while it is still solving
# Cloudflare.  Try a few different titles and accumulate the answers before
# declaring a source broken.
sources=""
missing=" tracker tracker.org Knaben"
for query in \
  "%D0%9C%D0%B5%D0%BD%D1%82%D0%B0%D0%BB%D0%B8%D1%81%D1%82" \
  "%D0%9A%D1%83%D1%85%D0%BD%D1%8F" \
  "%D0%A8%D0%B5%D1%80%D0%BB%D0%BE%D0%BA"; do
  part=$(curl -fsS --max-time 120 "http://127.0.0.1:8090/torznab/search/?query=$query" 2>/dev/null || true)
  sources="$sources
$part"
  missing=""
  for name in tracker tracker.org Knaben; do
    grep -q "$name" <<<"$sources" || missing="$missing $name"
  done
  [ -z "$missing" ] && break
done
if [ -z "$sources" ]; then
  echo "FAIL  Sources  (no answer)"
  fail=1
elif [ -n "$missing" ]; then
  echo "FAIL  Sources  (missing:$missing)"
  fail=1
else
  echo "ok    Sources (tracker, tracker, Knaben)"
fi

jackett_key=$(python3 -c 'import json,os; print(json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "jackett/config/Jackett/ServerConfig.json")))["APIKey"])' 2>/dev/null || true)
check "Jackett"     "http://127.0.0.1:9117/api/v2.0/indexers/tracker/results/torznab/api?apikey=${jackett_key}&t=caps" "<caps>"

indexer_dir=$MEDIA_ROOT/jackett/config/Jackett/Indexers
active_indexers=$(find "$indexer_dir" -maxdepth 1 -name '*.json' | wc -l)
missing_indexers=""
for name in tracker tracker tracker tracker tracker tracker; do
  [ -f "$indexer_dir/$name.json" ] || missing_indexers="$missing_indexers $name"
done
if [ "$active_indexers" -ge 10 ] && [ -z "$missing_indexers" ]; then
  echo "ok    Jackett indexers ($active_indexers active)"
else
  echo "FAIL  Jackett indexers (active=$active_indexers, missing:$missing_indexers)"
  fail=1
fi

# tracker needs ~64 seconds to solve Cloudflare on a cold start.  Jackett's
# 60-second default times out before the challenge finishes; 120 seconds is
# required.  media-tracker-warm.timer then keeps cf_clearance warm.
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

api_health=$(curl -fsS --max-time 30 "http://127.0.0.1:$MEDIA_API_PORT/health" 2>/dev/null || true)
if printf '%s' "$api_health" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
ok = (
    d.get("qbt") is True
    and int(d.get("torznab_indexers") or 0) >= 10
    and bool(d.get("knaben"))
    and bool(d.get("jackett_public"))
)
sys.exit(0 if ok else 1)
' 2>/dev/null; then
  echo "ok    Aggregator (Jackett + Knaben)"
else
  echo "FAIL  Aggregator (bad /health answer)"
  fail=1
fi

# The local player and its hls.js are served by media-api itself.  A missing
# player.html or hls.js silently breaks every local file, so check both.
check "Player page" "http://127.0.0.1:$MEDIA_API_PORT/player" "Плеер"
check "hls.js"      "http://127.0.0.1:$MEDIA_API_PORT/hls.js" "Hls"

# The warm timer rotates through real titles every 10 minutes, so the Cloudflare
# cookie never goes stale enough for a user search to pay the 64-second solve.
warm_state=$(python3 - <<'PY' 2>/dev/null
import json, time
try:
    import os
    d = json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "api/tracker-warm.json")))
    age = int(time.time()) - int(d.get("ts") or 0)
    print(d.get("status") or "unknown", age, d.get("elapsed") or 0, d.get("query") or "")
except Exception:
    print("missing 999999 0")
PY
)
read -r warm_status warm_age warm_elapsed warm_query <<<"$warm_state"
if [ "$warm_status" = "ok" ] && [ "$warm_age" -le 1800 ]; then
  echo "ok    tracker warm (${warm_age}s ago, ${warm_elapsed}s, ${warm_query})"
else
  echo "FAIL  tracker warm (status=$warm_status, age=${warm_age}s)"
  fail=1
fi
if systemctl is-enabled --quiet media-tracker-warm.timer && systemctl is-active --quiet media-tracker-warm.timer; then
  echo "ok    tracker warm timer"
else
  echo "FAIL  tracker warm timer is not active"
  fail=1
fi

# tracker must keep Cyrillic titles, otherwise Russian releases turn into
# unreadable stubs and the parser cannot match them.
strip=$(python3 - <<'PY' 2>/dev/null
import json
import os
d = json.load(open(os.path.join(os.environ["MEDIA_ROOT"], "jackett/config/Jackett/Indexers/tracker.json")))
print(next((x.get("value") for x in d if x.get("id") == "striprussianletters"), None))
PY
)
if [ "$strip" = "False" ]; then
  echo "ok    tracker Cyrillic (striprussianletters=false)"
else
  echo "FAIL  tracker Cyrillic (striprussianletters=$strip, want False)"
  fail=1
fi

cyrillic=$(curl -fsS --max-time 120 "http://127.0.0.1:8090/torznab/search/?query=%D0%9C%D0%B5%D0%BD%D1%82%D0%B0%D0%BB%D0%B8%D1%81%D1%82" 2>/dev/null || true)
if grep -q "Менталист" <<<"$cyrillic"; then
  echo "ok    tracker search (Cyrillic)"
else
  echo "FAIL  tracker search (no Cyrillic titles)"
  fail=1
fi

# AVI releases need the GStreamer transcode flag or playback fails with
# "unsupported container; only Matroska/WebM is supported: AVI".
gst=$(curl -fsS --max-time 20 "http://127.0.0.1:8090/gst/settings" 2>/dev/null || true)
if python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d["config"].get("TranscodeAVI") else 1)' <<<"$gst" 2>/dev/null; then
  echo "ok    GStreamer (TranscodeAVI=true)"
else
  echo "FAIL  GStreamer (TranscodeAVI is off)"
  fail=1
fi

check "Lampa"       "http://127.0.0.1/"
check "Lampa setup" "http://127.0.0.1/setup.js" "jackett_key"
check "Media API"   "http://127.0.0.1:$MEDIA_API_PORT/health" '"qbt": true'
check "Lampa plugin" "http://127.0.0.1/plugins/modification.js" "media: helper loaded"

echo
if [ "$fail" -ne 0 ]; then
  echo "Some services are unhealthy. Logs: ./stack.sh logs <service>"
  exit 1
fi

echo "All services are up."
echo "Lampa:      http://${LAN_HOST}/"
echo "Jellyfin:   http://${LAN_HOST}:8096/"
echo "Jackett:    http://${LAN_HOST}:9117/"
echo "TorrServer: http://${LAN_HOST}:8090/"
