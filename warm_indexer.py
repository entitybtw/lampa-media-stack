#!/usr/bin/env python3
"""Keep a Jackett indexer's Cloudflare clearance warm.

Jackett caches every search answer, so asking the same title twice would not
touch the indexer at all.  This script rotates through real, popular titles:
consecutive runs use different queries, go through Jackett, and refresh the
clearance cookie before a user search needs it.

The indexer is chosen from ``WARM_INDEXER`` or, when it is empty, from the
first indexer configured in Jackett.  The script only writes a status file and
one log line; it never prints the Jackett API key or indexer credentials.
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
INDEXERS = BASE / "jackett/config/Jackett/Indexers"
STATE = BASE / "api/indexer-warm.json"
LOCK = BASE / "api/.indexer-warm.lock"
JACKETT_BASE = os.environ.get("JACKETT_BASE", "http://127.0.0.1:9117").rstrip("/")
TIMEOUT = float(os.environ.get("WARM_TIMEOUT", "150"))
CACHE_HIT_SECONDS = 0.2

# Popular titles are searched often, so a warm run also leaves a useful
# cached answer for the next real request.  The list is long enough that a
# title is not repeated within Jackett's cache window.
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


def configured_indexers():
    """Return configured indexer ids without reading their credentials."""
    names = []
    try:
        for entry in sorted(INDEXERS.glob("*.json")):
            if entry.name.endswith(".bak") or entry.name.endswith(".disabled"):
                continue
            names.append(entry.stem)
    except OSError:
        pass
    return names


def pick_indexer():
    wanted = (os.environ.get("WARM_INDEXER") or "").strip()
    if wanted:
        return wanted
    allow = [
        part.strip()
        for part in (os.environ.get("INDEXER_ALLOWLIST") or "").split(",")
        if part.strip()
    ]
    if allow:
        return allow[0]
    names = configured_indexers()
    return names[0] if names else ""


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


def query_jackett(key, indexer, query):
    url = "%s/api/v2.0/indexers/%s/results/torznab/api" % (
        JACKETT_BASE,
        urllib.parse.quote(indexer),
    )
    params = urllib.parse.urlencode({"apikey": key, "t": "search", "q": query})
    request = urllib.request.Request(url + "?" + params)
    started = time.time()
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        body = response.read().decode("utf-8", "replace")
        http = response.status
    return http, body, time.time() - started


def main():
    override = sys.argv[1].strip() if len(sys.argv) > 1 else ""
    started = time.time()
    indexer = pick_indexer()
    state = read_state()

    result = {
        "ts": int(started),
        "iso": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "indexer": indexer,
        "query": "",
        "probe": "",
        "status": "error",
        "http": 0,
        "items": 0,
        "elapsed": 0.0,
        "runs": int(state.get("runs") or 0) + 1,
    }

    if not indexer:
        result["status"] = "no-indexer"
        result["error"] = "no configured indexer"
        write_state({**state, **result})
        print("%s warm indexer: no configured indexer" % result["iso"], flush=True)
        return 0

    index = int(state.get("next_index") or 0) % len(QUERIES)
    query = override or QUERIES[index]
    if not override:
        state["next_index"] = (index + 1) % len(QUERIES)
    result["query"] = query

    try:
        key = json.loads(CONFIG.read_text())["APIKey"]
        http, body, elapsed = query_jackett(key, indexer, query)
        result["http"] = http
        result["items"] = len(re.findall(r"<item>", body))
        result["elapsed"] = elapsed

        # A Jackett cache hit is much faster than a real indexer answer and
        # does not refresh the clearance cookie, so force a unique query.
        if elapsed < CACHE_HIT_SECONDS:
            probe = "%s %s" % (query, uuid.uuid4().hex[:6])
            probe_http, probe_body, probe_elapsed = query_jackett(key, indexer, probe)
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
        "%s warm indexer=%s q=%r probe=%r status=%s http=%s items=%d %.2fs%s"
        % (
            result["iso"],
            indexer,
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
            print("warm indexer already running; skipping", flush=True)
            sys.exit(0)
        sys.exit(main())
