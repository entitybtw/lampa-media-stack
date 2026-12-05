#!/usr/bin/env python3
"""Keep tracker's Cloudflare clearance warm.

Jackett caches every search answer for 35 minutes (CacheTtl=2100), so asking
the same title twice would not touch tracker at all.  This script rotates
through real, popular titles: consecutive runs use different queries, go
through Jackett -> tracker, and refresh ``cf_clearance`` before a user
search needs it.

A popular title can still be in Jackett's cache because someone searched it
recently.  When an answer arrives suspiciously fast, the script repeats the
request with a unique suffix, which is guaranteed to miss the cache and hit
the tracker.  The script only writes a status file and one log line; it never
prints the Jackett API key or tracker credentials.
"""

import fcntl
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

BASE = Path(os.environ.get("MEDIA_ROOT", "/opt/media"))
CONFIG = BASE / "jackett/config/Jackett/ServerConfig.json"
STATE = BASE / "api/tracker-warm.json"
LOCK = BASE / "api/.tracker-warm.lock"
JACKETT = os.environ.get(
    "JACKETT_TORZNAB",
    "http://127.0.0.1:9117/api/v2.0/indexers/tracker/results/torznab/api",
)
TIMEOUT = 150
CACHE_HIT_SECONDS = 0.2

# Popular Russian and foreign shows plus a few films.  All of them are
# searched often on tracker, so a warm run also leaves a useful cached
# answer for the next real request.  The list is long enough that a title is
# not repeated within Jackett's 35-minute cache window.
QUERIES = [
    "Кухня",
    "Менталист",
    "Очень странные дела",
    "Слово пацана",
    "Игра престолов",
    "Дом дракона",
    "Пацаны",
    "Во все тяжкие",
    "Шерлок",
    "Доктор Хаус",
    "Друзья",
    "Теория большого взрыва",
    "Ходячие мертвецы",
    "Ведьмак",
    "Мандалорец",
    "Андор",
    "Разделение",
    "Наследники",
    "Бесстыжие",
    "Интерны",
    "Универ",
    "Тайны следствия",
    "Великолепный век",
    "Мажор",
    "Полярный",
    "Фишер",
    "Кибердеревня",
    "Метод",
    "Топи",
    "Пищеблок",
    "Вампиры средней полосы",
    "Лихие",
    "Дети перемен",
    "Матрица",
    "Интерстеллар",
    "Дюна",
    "Аватар",
    "Оппенгеймер",
]


def read_state():
    try:
        data = json.loads(STATE.read_text())
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return {"next_index": 0, "runs": 0}


def write_state(data):
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    tmp.replace(STATE)


def query_jackett(key, query):
    params = urllib.parse.urlencode({"apikey": key, "t": "search", "q": query})
    request = urllib.request.Request(JACKETT + "?" + params)
    started = time.time()
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        body = response.read().decode("utf-8", "replace")
        http = response.status
    return http, body, time.time() - started


def main():
    override = sys.argv[1].strip() if len(sys.argv) > 1 else ""
    started = time.time()
    state = read_state()
    index = int(state.get("next_index") or 0) % len(QUERIES)
    query = override or QUERIES[index]
    if not override:
        state["next_index"] = (index + 1) % len(QUERIES)

    result = {
        "ts": int(started),
        "iso": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "query": query,
        "probe": "",
        "status": "error",
        "http": 0,
        "items": 0,
        "elapsed": 0.0,
        "runs": int(state.get("runs") or 0) + 1,
    }

    try:
        key = json.loads(CONFIG.read_text())["APIKey"]
        http, body, elapsed = query_jackett(key, query)
        result["http"] = http
        result["items"] = len(re.findall(r"<item>", body))
        result["elapsed"] = elapsed

        # 0.2 s is far below a real tracker answer (0.3-1 s warm, 50-65 s
        # cold) but far above a Jackett cache hit (~0.03 s).  A cache hit does
        # not refresh cf_clearance, so force a unique query through.
        if elapsed < CACHE_HIT_SECONDS:
            probe = "%s %s" % (query, uuid.uuid4().hex[:6])
            probe_http, probe_body, probe_elapsed = query_jackett(key, probe)
            result["probe"] = probe
            result["http"] = probe_http
            result["items"] = len(re.findall(r"<item>", probe_body))
            result["elapsed"] = round(elapsed + probe_elapsed, 3)
            http = probe_http
        else:
            result["elapsed"] = round(elapsed, 3)

        if result["http"] == 200:
            result["status"] = "ok"
        else:
            result["error"] = "HTTP %s" % result["http"]
    except Exception as exc:  # keep the timer green; state/flags carry the error
        result["error"] = ("%s: %s" % (type(exc).__name__, exc))[:300]

    result["elapsed"] = round(result["elapsed"], 3)
    write_state({**state, **result})
    print(
        "%s warm tracker q=%r probe=%r status=%s http=%s items=%d %.2fs%s"
        % (
            result["iso"],
            query,
            result["probe"],
            result["status"],
            result["http"],
            result["items"],
            result["elapsed"],
            (" error=" + result["error"]) if result.get("error") else "",
        ),
        flush=True,
    )
    return 0


if __name__ == "__main__":
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    with open(LOCK, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("warm tracker already running; skipping", flush=True)
            sys.exit(0)
        sys.exit(main())
