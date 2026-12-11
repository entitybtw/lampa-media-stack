#!/usr/bin/env python3
"""Configure Jackett indexers by name from its live Cardigann catalogue.

Jackett already ships a large catalogue of indexer definitions and exposes it
at ``/api/v2.0/indexers``.  This tool reads that list at runtime, so the
repository never stores tracker names, domains or credentials.  Adding an
indexer is then just a name: the tool fetches its configuration form, asks
only for the fields that actually need a value (usually a login or a passkey)
and lets Jackett test the result.

Typical use::

    indexer_tool.py list --search <part of a name>
    indexer_tool.py add <part of a name>
    indexer_tool.py test <part of a name>

Credentials go straight from the prompt to Jackett.  They are never printed
and never written to a file by this tool.
"""

import argparse
import base64
import difflib
import getpass
import http.cookiejar
import http.server
import json
import os
import re
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

DEFAULT_ROOT = Path(os.environ.get("MEDIA_ROOT", "/opt/media"))
DEFAULT_URL = os.environ.get("JACKETT_BASE", "http://127.0.0.1:9117")
TIMEOUT = float(os.environ.get("INDEXER_TOOL_TIMEOUT", "150"))
CAPTCHA_TIMEOUT = float(os.environ.get("INDEXER_CAPTCHA_TIMEOUT", "300"))
USER_AGENT = "lampa-media-stack-indexer-tool/1.0"

PASSWORD_PLACEHOLDER = "|||%%PREVJACKPASSWD%%|||"
CATALOGUE_PAGE_SIZE = 25
SECRET_ID_RE = re.compile(
    r"(pass(word|wd|phrase)?|"
    r"api[_-]?key|apikey|rss[_-]?key|passkey|token|secret|cookie|"
    r"uid|pid|auth)",
    re.I,
)
LOGIN_ID_RE = re.compile(r"(username|user|login|e-?mail|account)", re.I)
EDITABLE_TYPES = {
    "inputstring",
    "password",
    "inputselect",
    "inputbool",
    "inputcheckbox",
    "inputtags",
    "hiddendata",
}


class ToolError(RuntimeError):
    pass


class AuthRequired(ToolError):
    pass


class WebUIRequired(ToolError):
    """The indexer needs a browser (captcha or a login the API cannot solve)."""


def _field(item, *names):
    """Read a field from a Jackett DTO regardless of its casing."""
    if not isinstance(item, dict):
        return None
    lowered = {str(key).lower(): value for key, value in item.items()}
    for name in names:
        value = lowered.get(name.lower())
        if value is not None:
            return value
    return None


def _short(text, limit=160):
    value = re.sub(r"\s+", " ", str(text or "")).strip()
    return value[:limit]


def _normalize(text):
    return re.sub(r"[^0-9a-zа-яё]+", " ", str(text or "").lower().replace("ё", "е")).strip()


class Jackett:
    def __init__(self, base, media_root, password=None):
        self.base = (base or DEFAULT_URL).rstrip("/")
        self.media_root = Path(media_root or DEFAULT_ROOT)
        self.password = password
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.jar),
            urllib.request.HTTPRedirectHandler(),
        )
        self.opener.addheaders = [
            ("User-Agent", USER_AGENT),
            ("Accept", "application/json, text/plain, */*"),
        ]
        self.logged_in = False

    # -- HTTP ---------------------------------------------------------
    def request(self, method, path, data=None, form=False, allow_json=True):
        url = self.base + path
        body = None
        headers = {}
        if data is not None:
            if form:
                body = urllib.parse.urlencode(data).encode("utf-8")
                headers["Content-Type"] = "application/x-www-form-urlencoded"
            else:
                body = json.dumps(data, ensure_ascii=False).encode("utf-8")
                headers["Content-Type"] = "application/json"
        request = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with self.opener.open(request, timeout=TIMEOUT) as response:
                raw = response.read()
                status = response.status
                content_type = response.headers.get("Content-Type", "")
        except urllib.error.HTTPError as exc:
            raw = exc.read() if hasattr(exc, "read") else b""
            status = exc.code
            content_type = exc.headers.get("Content-Type", "") if exc.headers else ""
            if status in (401, 403):
                raise AuthRequired("Jackett требует авторизацию") from exc
            if status >= 400:
                raise ToolError(self._error_text(raw, status)) from exc
            raise
        except urllib.error.URLError as exc:
            raise ToolError(
                "Jackett недоступен по %s (%s). Запустите стек и попробуйте снова."
                % (self.base, exc.reason)
            ) from exc

        text = raw.decode("utf-8", "replace")
        if allow_json and text.strip() and "json" not in content_type.lower() \
                and text.lstrip()[:1] == "<":
            # An unauthenticated API call is redirected to the HTML login
            # page, which returns 200.  Treat non-JSON as "log in first".
            if "/UI/" in path:
                return status, text
            raise AuthRequired("Jackett требует авторизацию")
        return status, text

    def _error_text(self, raw, status):
        text = raw.decode("utf-8", "replace") if raw else ""
        try:
            data = json.loads(text)
            for key in ("message", "detail", "title", "error"):
                value = _field(data, key)
                if value:
                    return _short(value, 300)
        except (ValueError, TypeError):
            pass
        return _short(text, 300) or ("HTTP %s" % status)

    def get_json(self, path):
        _status, text = self.request("GET", path)
        try:
            return json.loads(text or "null")
        except ValueError as exc:
            raise AuthRequired("Jackett требует авторизацию") from exc

    # -- login --------------------------------------------------------
    def _server_password_set(self):
        config = self.media_root / "jackett" / "config" / "Jackett" / "ServerConfig.json"
        try:
            data = json.loads(config.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return False
        return bool(_field(data, "AdminPassword"))

    def _saved_admin_password(self):
        """Read the password the installer stored, so manual runs do not ask."""
        path = self.media_root / "secrets" / "secrets.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return ""
        return str(data.get("jackett_admin_password") or "")

    def _saved_admin_mode(self):
        path = self.media_root / "secrets" / "secrets.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return ""
        return str(data.get("jackett_admin_password_mode") or "")

    def login(self):
        if self.logged_in:
            return
        # The UI sets a test cookie and then an auth cookie.  Following the
        # redirects is enough when no admin password is configured.
        self.request("GET", "/UI/Login", allow_json=False)
        if self._can_list():
            self.logged_in = True
            return

        password = self.password
        if password is None:
            # The installer exports the generated password and also stores it
            # in secrets.json, so neither the installer nor a manual run needs
            # an interactive prompt.
            password = os.environ.get("JACKETT_ADMIN_PASSWORD", "")
        if not password:
            password = self._saved_admin_password()
        if not password and sys.stdin.isatty() and self._server_password_set():
            print("  Jackett защищён паролем администратора.")
            print("  Он записан в %s/secrets/credentials.txt" % self.media_root)
            try:
                password = getpass.getpass(
                    "  Пароль администратора Jackett (Enter — отмена): "
                )
            except (EOFError, OSError):
                password = ""
        if not password:
            raise ToolError(
                "Jackett не пустил без пароля. Пароль администратора записан в "
                "%s/secrets/credentials.txt; запустите через sudo или передайте "
                "его в JACKETT_ADMIN_PASSWORD." % self.media_root
            )
        self.request("POST", "/UI/Dashboard", {"password": password}, form=True, allow_json=False)
        if not self._can_list():
            raise ToolError("Неверный пароль администратора Jackett")
        self.password = None
        self.logged_in = True

    def set_admin_password(self, password):
        """Set Jackett's admin password through its own API (it hashes it)."""
        if not password:
            raise ToolError("Пустой пароль администратора Jackett")
        self.login()
        self.request(
            "POST", "/api/v2.0/server/AdminPassword", data=password,
            allow_json=False,
        )
        self.password = password
        self.logged_in = True

    def clear_admin_password(self):
        """Remove Jackett's admin password (empty value means no password)."""
        self.login()
        self.request(
            "POST", "/api/v2.0/server/AdminPassword", data="",
            allow_json=False,
        )
        self.password = None
        self.logged_in = True

    def _can_list(self):
        try:
            data = self.get_json("/api/v2.0/indexers")
        except AuthRequired:
            return False
        return isinstance(data, list)

    # -- catalogue ----------------------------------------------------
    def catalogue(self):
        data = self.get_json("/api/v2.0/indexers")
        if not isinstance(data, list):
            raise ToolError("Jackett вернул неожидаемый список индексов")
        items = []
        for entry in data:
            if not isinstance(entry, dict):
                continue
            indexer_id = str(_field(entry, "id") or "").strip()
            if not indexer_id:
                continue
            items.append(entry)
        return items

    def find(self, needle, configured_only=False):
        needle = str(needle or "").strip()
        wanted = _normalize(needle)
        matches = []
        for entry in self.catalogue():
            if configured_only and not _field(entry, "configured"):
                continue
            indexer_id = str(_field(entry, "id") or "")
            name = str(_field(entry, "name") or indexer_id)
            description = str(_field(entry, "description") or "")
            score = 0
            if needle:
                for value in (indexer_id, name):
                    text = _normalize(value)
                    if not text:
                        continue
                    if text == wanted:
                        score = max(score, 100)
                    elif text.startswith(wanted):
                        score = max(score, 80)
                    elif wanted in text:
                        score = max(score, 60)
                    else:
                        ratio = difflib.SequenceMatcher(None, wanted, text).ratio()
                        if ratio >= 0.62:
                            score = max(score, int(ratio * 50))
                if score and wanted in _normalize(description):
                    score += 2
            else:
                score = 1
            if score:
                matches.append((score, indexer_id, entry))
        matches.sort(key=lambda row: (-row[0], row[1].lower()))
        return [row[2] for row in matches]

    def config(self, indexer_id):
        return self.get_json(
            "/api/v2.0/indexers/%s/Config" % urllib.parse.quote(indexer_id)
        )

    def save_config(self, indexer_id, items):
        payload = []
        for item in items:
            if not isinstance(item, dict):
                continue
            item_id = _field(item, "id")
            if not item_id:
                continue
            if _item_type(item) in ("displayinfo", "displayimage"):
                continue
            entry = {"id": item_id}
            values = _field(item, "values")
            if values is not None:
                entry["values"] = values
            cookie = _field(item, "cookie")
            if cookie:
                entry["cookie"] = cookie
            if "value" in item:
                entry["value"] = item.get("value")
            payload.append(entry)
        self.request(
            "POST",
            "/api/v2.0/indexers/%s/Config" % urllib.parse.quote(indexer_id),
            payload,
        )
        return payload

    def test(self, indexer_id):
        try:
            status, text = self.request(
                "POST",
                "/api/v2.0/indexers/%s/test" % urllib.parse.quote(indexer_id),
            )
        except ToolError as exc:
            return False, str(exc)
        if status in (200, 204):
            return True, ""
        return False, _short(text, 400) or ("HTTP %s" % status)


def _print_catalogue(entries, title):
    print(title)
    if not entries:
        print("  ничего не найдено")
        return
    for entry in entries:
        indexer_id = str(_field(entry, "id") or "")
        name = str(_field(entry, "name") or indexer_id)
        kind = str(_field(entry, "type") or "")
        mark = "настроен" if _field(entry, "configured") else "не настроен"
        print("  %-28s %-45s %-14s %s" % (indexer_id[:28], name[:45], kind[:14], mark))


def _tui_path():
    """Return the shared arrow-key picker installed next to this script."""
    candidate = Path(__file__).resolve().with_name("tui.py")
    return candidate if candidate.is_file() else None


def _tui_pick(mode, title, hint, default, items, search=True):
    """Run tui.py.  Returns the chosen key, "" on cancel, None if unavailable."""
    tui = _tui_path()
    if not tui:
        return None
    payload = "".join(
        "%s|%s|%s|%s\n" % (
            key,
            str(label).replace("|", "/").replace("\n", " "),
            str(description).replace("|", "/").replace("\n", " "),
            1 if checked else 0,
        )
        for key, label, description, checked in items
    )
    command = [
        sys.executable, str(tui), "--mode", mode, "--title", title,
        "--hint", hint, "--default", default, "--lang", "ru",
    ]
    if search:
        command.append("--search")
    try:
        proc = subprocess.run(
            command, input=payload, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
    except OSError:
        return None
    if proc.returncode == 2:
        # No usable terminal: let the caller use its numbered fallback.
        return None
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def _choose(entries, auto):
    if not entries:
        raise ToolError("В каталоге Jackett нет такого индекса. Обновите Jackett и повторите.")
    if len(entries) == 1 or auto:
        return entries[0]
    shown = entries[:20]
    items = []
    for entry in shown:
        indexer_id = str(_field(entry, "id") or "")
        name = str(_field(entry, "name") or indexer_id)
        kind = str(_field(entry, "type") or "")
        mark = "настроен" if _field(entry, "configured") else "не настроен"
        items.append((indexer_id, "%s (%s)" % (name, indexer_id),
                      "%s · %s" % (kind, mark), False))
    picked = _tui_pick(
        "select", "Найдено несколько вариантов",
        "Стрелки — выбор, Enter — подтвердить, q — отмена",
        items[0][0], items, search=False,
    )
    if picked is not None:
        if not picked:
            raise KeyboardInterrupt
        for entry in shown:
            if str(_field(entry, "id") or "") == picked:
                return entry
        raise ToolError("Индекс не найден")
    print("Найдено несколько вариантов:")
    for number, entry in enumerate(shown, 1):
        indexer_id = str(_field(entry, "id") or "")
        name = str(_field(entry, "name") or indexer_id)
        kind = str(_field(entry, "type") or "")
        mark = "настроен" if _field(entry, "configured") else ""
        print("  %2d) %-28s %-45s %-12s %s" % (number, indexer_id, name[:45], kind, mark))
    if not sys.stdin.isatty():
        raise ToolError(
            "Подходящих индексов несколько. Укажите точнее или добавьте --yes "
            "для выбора первого."
        )
    answer = input("Номер (Enter = 1, q = отмена): ").strip()
    if answer.lower() in ("q", "quit", "exit"):
        raise KeyboardInterrupt
    try:
        number = int(answer or "1")
    except ValueError:
        number = 1
    if number < 1 or number > len(shown):
        raise ToolError("Нет такого номера")
    return shown[number - 1]


def _confirm(question):
    picked = _tui_pick(
        "select", question, "Стрелки — выбор, Enter — подтвердить",
        "2", [("1", "Да", "", False), ("2", "Нет", "", False)], search=False,
    )
    if picked is not None:
        return picked == "1"
    if not sys.stdin.isatty():
        return False
    try:
        answer = input(question + " (y/N): ").strip().lower()
    except EOFError:
        return False
    return answer in ("y", "yes", "д", "да")


def _entry_line(entry):
    indexer_id = str(_field(entry, "id") or "")
    name = str(_field(entry, "name") or indexer_id)
    kind = str(_field(entry, "type") or "")
    mark = "настроен" if _field(entry, "configured") else ""
    return "%-30s %-48s %-12s %s" % (
        indexer_id[:30], name[:48], kind[:12], mark,
    )


def _catalogue_sort(entries):
    return sorted(
        entries,
        key=lambda entry: str(
            _field(entry, "name") or _field(entry, "id") or ""
        ).lower(),
    )


def _filter_catalogue(entries, query):
    wanted = _normalize(query)
    if not wanted:
        return entries
    result = []
    for entry in entries:
        haystack = " ".join(
            str(_field(entry, name) or "")
            for name in ("id", "name", "description", "type")
        )
        if wanted in _normalize(haystack):
            result.append(entry)
    return result


def _choose_from_catalogue(client, entries):
    entries = _catalogue_sort(entries)
    items = []
    for entry in entries:
        indexer_id = str(_field(entry, "id") or "")
        name = str(_field(entry, "name") or indexer_id)
        kind = str(_field(entry, "type") or "")
        mark = "настроен" if _field(entry, "configured") else "не настроен"
        items.append((indexer_id, "%s (%s)" % (name, indexer_id),
                      "%s · %s" % (kind, mark), False))
    picked = _tui_pick(
        "select", "Каталог Jackett",
        "Нажмите / и начните вводить название. Стрелки — выбор, Enter — подтвердить.",
        "", items, search=True,
    )
    if picked is not None:
        if not picked:
            raise KeyboardInterrupt
        for entry in entries:
            if str(_field(entry, "id") or "") == picked:
                return entry
        raise ToolError("Индекс не найден в каталоге Jackett")
    page = 0
    query = ""
    while True:
        view = _filter_catalogue(entries, query)
        pages = max(
            1, (len(view) + CATALOGUE_PAGE_SIZE - 1) // CATALOGUE_PAGE_SIZE
        )
        if page >= pages:
            page = pages - 1
        start = page * CATALOGUE_PAGE_SIZE
        shown = view[start:start + CATALOGUE_PAGE_SIZE]
        heading = "Каталог Jackett"
        if query:
            heading += " по запросу «%s»" % query
        print(
            "\n%s — всего %d, страница %d/%d"
            % (heading, len(view), page + 1, pages)
        )
        if not view:
            print("  ничего не найдено")
        for offset, entry in enumerate(shown, 1):
            print("  %3d) %s" % (start + offset, _entry_line(entry)))
        if pages > 1:
            print("  n — следующая, p — предыдущая страница")
        print("  Введите номер, часть названия для поиска или q для выхода.")
        try:
            answer = input("  Выбор: ").strip()
        except EOFError:
            raise KeyboardInterrupt
        if not answer:
            continue
        low = answer.lower()
        if low in ("q", "quit", "exit", "отмена"):
            raise KeyboardInterrupt
        if low in ("n", "next", "д", "дальше"):
            if page + 1 < pages:
                page += 1
            else:
                print("  Это последняя страница.")
            continue
        if low in ("p", "prev", "previous", "ш", "назад"):
            if page > 0:
                page -= 1
            else:
                print("  Это первая страница.")
            continue
        if answer.isdigit():
            number = int(answer)
            # The list prints global numbers (page offset + position), but a
            # small number is also accepted as the position on the current
            # page, so "1" always means the first entry the user can see.
            if 1 <= number <= len(shown):
                return shown[number - 1]
            if start + 1 <= number <= start + len(shown):
                return shown[number - start - 1]
            if 1 <= number <= len(view):
                print(
                    "  Этот номер на странице %d."
                    % ((number - 1) // CATALOGUE_PAGE_SIZE + 1)
                )
                continue
            print("  Нет такого номера.")
            continue
        query = answer
        page = 0


def command_browse(client, args):
    """Pick one or more indexers from Jackett's full live catalogue."""
    entries = client.catalogue()
    if not entries:
        raise ToolError(
            "Jackett не вернул ни одного индекса. Обновите Jackett и повторите."
        )
    if not sys.stdin.isatty():
        raise ToolError(
            "Для выбора из списка нужен интерактивный терминал. "
            "Передайте название: indexer_tool.py add <часть названия>"
        )
    code = 0
    while True:
        entry = _choose_from_catalogue(client, entries)
        indexer_id = str(_field(entry, "id") or "")
        name = str(_field(entry, "name") or indexer_id)
        print("\n%s (%s)" % (name, indexer_id))
        description = _short(_field(entry, "description"), 300)
        if description:
            print(description)
        configured = bool(_field(entry, "configured"))
        if configured and not args.force:
            if _confirm("Индекс уже настроен. Изменить настройки?"):
                code = configure(
                    client, entry, force=True, overrides=args.set or [],
                )
            else:
                code = 0
        else:
            code = configure(
                client, entry, force=args.force, overrides=args.set or [],
            )
        _write_result(args.result, indexer_id, name, code)
        if not _confirm("Добавить ещё один индекс?"):
            return code
        # Refresh statuses so the next pick shows what is already configured.
        try:
            entries = client.catalogue()
        except ToolError:
            pass


def _item_id(item):
    return str(_field(item, "id") or "")


def _item_type(item):
    return str(_field(item, "type") or "").lower()


def _item_name(item):
    return str(_field(item, "name") or _item_id(item))


def _is_secret(item):
    return _item_type(item) == "password" or bool(SECRET_ID_RE.search(_item_id(item)))


def _is_editable(item):
    return _item_type(item) in EDITABLE_TYPES and bool(_item_id(item))


def _find_item(items, item_id):
    wanted = str(item_id or "").lower()
    for item in items:
        if _item_id(item).lower() == wanted:
            return item
    return None


def _set_value(item, value, raw_values=None):
    item_type = _item_type(item)
    if item_type == "inputcheckbox":
        if raw_values is not None:
            item["values"] = list(raw_values)
        elif value:
            item["values"] = [part.strip() for part in value.split(",") if part.strip()]
        else:
            item["values"] = []
        return
    if item_type == "inputtags":
        item["value"] = str(value or "")
        return
    item["value"] = value


def _option_text(item):
    options = _field(item, "options")
    if isinstance(options, list):
        pairs = []
        for option in options:
            if isinstance(option, dict):
                key = _field(option, "value", "id", "key")
                label = _field(option, "name", "label", "title") or key
                pairs.append("%s=%s" % (key, label))
        return ", ".join(str(pair) for pair in pairs)
    if isinstance(options, dict):
        return ", ".join("%s=%s" % (key, value) for key, value in options.items())
    return ""


def _prompt_value(item, secret):
    name = _item_name(item)
    if secret:
        return getpass.getpass("  %s: " % name)
    return input("  %s: " % name).strip()


def _apply_overrides(items, overrides):
    for pair in overrides:
        if "=" not in pair:
            raise ToolError("--set ждёт id=value, получено: %s" % pair)
        key, value = pair.split("=", 1)
        item = _find_item(items, key)
        if not item:
            raise ToolError("У индекса нет поля %s" % key)
        _set_value(item, value)


def _lan_ip():
    """Best-effort LAN address for a URL the operator can open elsewhere."""
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("8.8.8.8", 80))
            return sock.getsockname()[0]
        finally:
            sock.close()
    except OSError:
        return ""


def _jackett_web_url(client):
    """Return the Jackett dashboard URL reachable from a phone or laptop."""
    parsed = urllib.parse.urlsplit(client.base)
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    lan = _lan_ip()
    host = lan or parsed.hostname or "127.0.0.1"
    if (parsed.scheme or "http") == "https":
        netloc = host if port == 443 else "%s:%d" % (host, port)
    else:
        netloc = host if port == 80 else "%s:%d" % (host, port)
    return urllib.parse.urlunsplit(
        (parsed.scheme or "http", netloc, "/UI/Dashboard", "", "")
    )


def _web_ui_instructions(client):
    """Explain how to add a private indexer in Jackett's web UI.

    Private trackers ask for the account login/password (and often a captcha)
    that the terminal cannot know.  The installer generates or stores the
    Jackett admin password, so the operator only needs the URL and that
    password (or no password when it is disabled).
    """
    url = _jackett_web_url(client)
    password = os.environ.get("JACKETT_ADMIN_PASSWORD", "")
    if not password:
        password = client._saved_admin_password()
    lines = [
        "Это приватный трекер: Jackett попросит логин и пароль вашего аккаунта.",
        "Откройте веб-интерфейс Jackett: %s" % url,
    ]
    if password:
        lines.append("Пароль администратора Jackett: %s" % password)
    elif client._saved_admin_mode() == "none":
        lines.append("Пароль администратора Jackett не задан — вход без пароля.")
    else:
        lines.append(
            "Пароль администратора Jackett — в файле с паролями "
            "(%s/secrets/credentials.txt)." % client.media_root
        )
    lines.append(
        "Нажмите «Add indexer», найдите трекер, заполните его данные и «Save»."
    )
    lines.append("После сохранения вернитесь в терминал.")
    return "\n  ".join(lines)


class _CaptchaServer:
    """Serve the captcha image and accept the code from a phone or browser."""

    def __init__(self, data, content_type):
        self.data = data
        self.content_type = content_type
        self.code = ""
        self.event = threading.Event()
        self.httpd = None
        self.thread = None

    def start(self):
        data = self.data
        content_type = self.content_type
        holder = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send(self, status, body, ctype="text/html; charset=utf-8"):
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.path.startswith("/captcha"):
                    self._send(200, data, content_type)
                    return
                page = (
                    "<!doctype html><meta charset=utf-8>"
                    "<meta name=viewport content='width=device-width,initial-scale=1'>"
                    "<title>Капча Jackett</title>"
                    "<style>body{font-family:system-ui,sans-serif;margin:2rem;}"
                    "img{max-width:100%;image-rendering:pixelated;border:1px solid #ccc}"
                    "input{font-size:1.5rem;padding:.5rem;width:9rem;letter-spacing:.2em}"
                    "button{font-size:1.2rem;padding:.5rem 1rem}</style>"
                    "<h2>Введите код с картинки</h2>"
                    "<p style='color:#666'>Enter the code from the picture.</p>"
                    "<p><img src='/captcha' alt='captcha'></p>"
                    "<form method=post><input name=code autofocus "
                    "autocomplete=off inputmode=text> "
                    "<button type=submit>Готово</button></form>"
                    "<p style='color:#666'>После отправки вернитесь в терминал.</p>"
                ).encode("utf-8")
                self._send(200, page)

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length).decode("utf-8", "replace")
                fields = urllib.parse.parse_qs(body)
                code = (fields.get("code") or [""])[0].strip()
                if not code:
                    self._send(
                        400,
                        "<meta charset=utf-8><p>Пустой код. "
                        "<a href='/'>Назад</a></p>".encode("utf-8"),
                    )
                    return
                holder.code = code
                holder.event.set()
                self._send(
                    200,
                    "<!doctype html><meta charset=utf-8>"
                    "<h2>Готово</h2><p>Вернитесь в терминал — "
                    "установка продолжается.</p>".encode("utf-8"),
                )

        self.httpd = http.server.ThreadingHTTPServer(("", 0), Handler)
        self.thread = threading.Thread(
            target=self.httpd.serve_forever, daemon=True
        )
        self.thread.start()
        return self.httpd.server_address[1]

    def stop(self):
        if not self.httpd:
            return
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except OSError:
            pass


def _captcha_suffix(content_type, data):
    ctype = str(content_type or "").lower()
    for needle, suffix in (
        ("png", "png"), ("gif", "gif"), ("svg", "svg"),
        ("webp", "webp"), ("jpeg", "jpg"), ("jpg", "jpg"),
    ):
        if needle in ctype:
            return suffix
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if data.startswith(b"GIF8"):
        return "gif"
    if data.lstrip().startswith(b"<svg") or b"<svg" in data[:300]:
        return "svg"
    if data.startswith(b"RIFF") and b"WEBP" in data[:16]:
        return "webp"
    return "jpg"


def _captcha_prompt(client, items):
    """Return a captcha field to fill, or None.

    Captcha images are generated by the tracker during the config request.
    Jackett may return the image inline as a data URI or as a URL.  Save it so
    the operator can read it, then send the typed code back with the hidden
    cookie that came in the same answer.
    """
    image = None
    field = None
    for item in items:
        if _item_type(item) == "displayimage" and _field(item, "value"):
            image = str(_field(item, "value"))
        if _item_type(item) == "inputstring" and "captcha" in _item_id(item).lower():
            field = item
    if not field:
        return None
    if str(_field(field, "value") or "").strip():
        return field

    path = None
    shown_url = ""
    if image:
        match = re.match(r"data:image/([A-Za-z0-9.+-]+);base64,(.*)", image, re.S)
        if match:
            suffix = {"jpeg": "jpg", "svg+xml": "svg"}.get(
                match.group(1).lower(), match.group(1).lower()
            )
            path = Path(tempfile.gettempdir()) / ("jackett-captcha.%s" % suffix)
            try:
                path.write_bytes(base64.b64decode(match.group(2)))
                os.chmod(path, 0o644)
            except (OSError, ValueError):
                path = None
        else:
            url = image
            if url.startswith("/"):
                url = client.base + url
            if url.startswith("http://") or url.startswith("https://"):
                shown_url = url
                try:
                    req = urllib.request.Request(
                        url, headers={"User-Agent": USER_AGENT}
                    )
                    with client.opener.open(req, timeout=TIMEOUT) as resp:
                        data = resp.read()
                        ctype = resp.headers.get("Content-Type", "")
                    suffix = _captcha_suffix(ctype, data)
                    path = Path(tempfile.gettempdir()) / ("jackett-captcha.%s" % suffix)
                    path.write_bytes(data)
                    os.chmod(path, 0o644)
                except (OSError, urllib.error.URLError, ValueError):
                    path = None

    server = None
    if path:
        try:
            data = path.read_bytes()
            suffix = path.suffix.lstrip(".").lower()
            ctype = {
                "jpg": "image/jpeg", "jpeg": "image/jpeg",
                "png": "image/png", "gif": "image/gif",
                "svg": "image/svg+xml", "webp": "image/webp",
            }.get(suffix, "application/octet-stream")
            server = _CaptchaServer(data, ctype)
            port = server.start()
            lan = _lan_ip()
            print("  Откройте капчу в браузере:")
            if lan:
                print("    http://%s:%d/" % (lan, port))
            print("    http://127.0.0.1:%d/  (на самом сервере)" % port)
            print("  Введите код на странице и нажмите «Готово».")
        except OSError as exc:
            server = None
            print("  Не удалось открыть страницу капчи: %s" % exc)
    if path:
        print("  Файл капчи: %s" % path)
    if shown_url:
        print("  Или откройте картинку в браузере: %s" % shown_url)
    if not path and not shown_url:
        # Jackett did not expose the captcha image at all (some indexers do
        # this).  Typing a code blindly cannot work, so hand over to the web
        # UI instead of asking for one.
        raise WebUIRequired(
            "Jackett не отдал картинку капчи через API. Откройте веб-интерфейс "
            "Jackett, добавьте индекс там и вернитесь: %s" % _jackett_web_url(client)
        )

    code = ""
    if server is not None:
        print("  Можно также ввести код здесь в терминале.")
        deadline = time.time() + CAPTCHA_TIMEOUT
        while time.time() < deadline:
            if server.event.is_set():
                code = server.code
                break
            if sys.stdin.isatty():
                try:
                    ready, _, _ = select.select([sys.stdin], [], [], 0.5)
                except (OSError, ValueError):
                    ready = []
                if ready:
                    try:
                        line = sys.stdin.readline().strip()
                    except (EOFError, OSError):
                        line = ""
                    if line:
                        code = line
                        break
                    print("  Ввод отменён. Капчу можно пройти позже.")
                    break
            else:
                server.event.wait(0.5)
        server.stop()
    else:
        try:
            code = input("  Код с картинки (Enter = открыть Jackett в браузере): ").strip()
        except EOFError:
            code = ""
    if not code:
        raise ToolError(
            "Капча не введена. Индекс с капчей можно добавить через веб-интерфейс Jackett: %s/UI/Dashboard"
            % client.base
        )
    _set_value(field, code)
    print("  Код принят.")
    return field


def configure(client, entry, force=False, overrides=None, auto=False):
    indexer_id = str(_field(entry, "id") or "")
    name = str(_field(entry, "name") or indexer_id)
    configured = bool(_field(entry, "configured"))
    if configured and not force:
        ok, error = client.test(indexer_id)
        if ok:
            print("Индекс %s уже настроен и проходит проверку." % indexer_id)
        else:
            print("Индекс %s уже настроен, но проверка не прошла: %s" % (indexer_id, error))
        print("Чтобы изменить его данные, повторите с --force.")
        return 0

    private = str(_field(entry, "type") or "").lower() == "private"
    if private and not overrides:
        # A private tracker needs the operator's account login/password and
        # often a captcha.  Do not ask for those in the terminal: send the
        # operator to Jackett's web UI and give them the admin password.
        raise WebUIRequired(_web_ui_instructions(client))

    print("Читаю форму настроек %s (%s)…" % (name, indexer_id))
    items = client.config(indexer_id)
    if not isinstance(items, list):
        raise ToolError("Jackett вернул неожидаемую форму настроек")
    _apply_overrides(items, overrides or [])

    prompted = 0
    secret_items = []
    for item in items:
        if not _is_editable(item):
            continue
        item_id = _item_id(item).lower()
        item_type = _item_type(item)
        value = _field(item, "value")
        if item_type in ("displayinfo", "displayimage", "hiddendata"):
            continue
        secret = _is_secret(item)
        if secret:
            secret_items.append(item)
        # A private tracker usually needs a visible username as well as a
        # hidden password/key.  Public indexers may list an optional username,
        # so only ask when the indexer is actually private.
        login = bool(
            LOGIN_ID_RE.search(item_id) or LOGIN_ID_RE.search(_item_name(item))
        )
        placeholder = str(value or "") == PASSWORD_PLACEHOLDER
        empty = value in (None, "")
        if secret or (private and login and item_type == "inputstring"):
            if placeholder:
                continue
            if not empty:
                continue
            if not sys.stdin.isatty():
                if any(pair.lower().startswith(item_id + "=") for pair in (overrides or [])):
                    continue
                raise ToolError(
                    "Для %s нужно поле %s; передайте --set %s=..."
                    % (indexer_id, _item_name(item), _item_id(item))
                )
            print("%s: нужен %s" % (indexer_id, _item_name(item)))
            answer = _prompt_value(item, secret)
            if not answer:
                # Leave it empty; Jackett's test will say whether it was
                # really required, and the operator can retry with --force.
                continue
            _set_value(item, answer)
            prompted += 1
            continue
        if item_type == "inputselect" and empty:
            options = _option_text(item)
            if options:
                if not sys.stdin.isatty():
                    # A select with no value is often optional and Jackett
                    # fills in a default.  Leave it alone; the test below will
                    # report a real problem with a clear message.
                    continue
                print("  %s (%s)" % (_item_name(item), options))
                answer = input("  Значение (Enter = первое): ").strip()
                if answer:
                    _set_value(item, answer)
                    prompted += 1

    # Ask for the captcha last: the image is tied to the config request and
    # can expire while the operator types a login and password.
    captcha = _captcha_prompt(client, items)
    if captcha is not None:
        print("Капча получена, сохраняю настройки…")

    if not secret_items and not overrides and not prompted:
        print("Логин и ключи не требуются — отправляю настройки по умолчанию.")

    ok, error = _save_and_test(client, indexer_id, items)
    if not ok and sys.stdin.isatty():
        ok, error = _advanced_retry(client, indexer_id, items, error)
    if ok:
        print("Индекс %s настроен и отвечает." % indexer_id)
        return 0
    print("Индекс %s сохранён, но проверка не прошла: %s" % (indexer_id, error))
    print(
        "Проверьте данные или откройте форму в браузере: %s/UI/Dashboard"
        % client.base
    )
    return 2


def _save_and_test(client, indexer_id, items):
    try:
        client.save_config(indexer_id, items)
    except ToolError as exc:
        return False, str(exc)
    print("Проверяю индекс…")
    return client.test(indexer_id)


def _advanced_retry(client, indexer_id, items, previous_error):
    print("Проверка не прошла: %s" % previous_error)
    editable = [item for item in items if _is_editable(item) and _item_type(item) not in (
        "displayinfo", "displayimage", "hiddendata",
    )]
    if not editable:
        return False, previous_error
    print("Можно исправить поля вручную. Доступные поля:")
    for item in editable:
        item_id = _item_id(item)
        value = _field(item, "value")
        if _is_secret(item):
            shown = "(задано)" if value not in (None, "") and value != PASSWORD_PLACEHOLDER else "(пусто)"
        else:
            shown = value if value not in (None, "") else "(пусто)"
        options = _option_text(item)
        suffix = (" — " + options) if options else ""
        print("  %-22s %-30s %s%s" % (item_id, _item_name(item), shown, suffix))
    print("Введите id=value (Enter — закончить). Секретные значения не показываются.")
    changed = False
    while True:
        try:
            line = input("  id=value: ").strip()
        except EOFError:
            break
        if not line:
            break
        if "=" not in line:
            print("  нужен формат id=value")
            continue
        key, value = line.split("=", 1)
        item = _find_item(items, key)
        if not item:
            print("  нет поля %s" % key)
            continue
        _set_value(item, value)
        changed = True
    if not changed:
        return False, previous_error
    return _save_and_test(client, indexer_id, items)


def command_list(client, args):
    entries = client.find(args.search or "", configured_only=args.configured)
    title = "Каталог Jackett: %d индексов" % len(entries)
    if args.search:
        title = "Каталог Jackett по запросу «%s»: %d" % (args.search, len(entries))
    if args.configured:
        title += " (только настроенные)"
    _print_catalogue(entries[: args.limit], title)
    if len(entries) > args.limit:
        print("  … показаны первые %d" % args.limit)


def command_show(client, args, auto=False):
    entry = _choose(client.find(args.name), auto)
    indexer_id = str(_field(entry, "id") or "")
    print("%s (%s)" % (str(_field(entry, "name") or indexer_id), indexer_id))
    description = _short(_field(entry, "description"), 400)
    if description:
        print(description)
    print("Тип: %s" % (_field(entry, "type") or "неизвестно"))
    print("Настроен: %s" % ("да" if _field(entry, "configured") else "нет"))
    try:
        items = client.config(indexer_id)
    except ToolError as exc:
        print("Форма настроек недоступна: %s" % exc)
        return 0
    print("Поля:")
    for item in items:
        if not _is_editable(item):
            continue
        if _item_type(item) in ("displayinfo", "displayimage"):
            continue
        value = _field(item, "value")
        if _is_secret(item):
            shown = "(задано)" if value not in (None, "", PASSWORD_PLACEHOLDER) else "(пусто)"
        else:
            shown = value if value not in (None, "") else "(пусто)"
        options = _option_text(item)
        print("  %-22s %-30s %s%s" % (
            _item_id(item), _item_name(item), shown,
            (" — " + options) if options else "",
        ))
    return 0


def _write_result(path, indexer_id, name, status):
    """Record the indexer that was actually chosen.

    The installer wraps this tool and needs the exact ID to append it to
    media-api's allowlist.  Keeping the value in a file avoids mixing it with
    the interactive prompt output on stdout.
    """
    if not path:
        return
    try:
        Path(path).write_text(
            json.dumps(
                {"id": indexer_id, "name": name, "status": status},
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
    except OSError:
        pass


def command_add(client, args, auto=False):
    if not args.name and not auto:
        # No name: show the whole catalogue and let the user pick by number.
        return command_browse(client, args)
    entries = client.find(args.name or "")
    if not entries and args.name:
        raise ToolError(
            "«%s» не найден в каталоге Jackett. Проверьте название или обновите Jackett."
            % args.name
        )
    entry = _choose(entries, auto)
    indexer_id = str(_field(entry, "id") or "")
    name = str(_field(entry, "name") or indexer_id)
    code = configure(
        client, entry,
        force=args.force,
        overrides=args.set or [],
        auto=auto,
    )
    _write_result(args.result, indexer_id, name, code)
    return code


def command_test(client, args, auto=False):
    entry = _choose(client.find(args.name or ""), auto)
    indexer_id = str(_field(entry, "id") or "")
    if not _field(entry, "configured"):
        print("Индекс %s ещё не настроен." % indexer_id)
        return 2
    print("Проверяю %s…" % indexer_id)
    ok, error = client.test(indexer_id)
    if ok:
        print("Индекс %s отвечает." % indexer_id)
        return 0
    print("Проверка не прошла: %s" % error)
    return 2


def command_set_admin_password(client, args):
    password = args.password or os.environ.get("JACKETT_ADMIN_PASSWORD_NEW", "")
    if not password:
        try:
            password = sys.stdin.readline().strip()
        except (OSError, EOFError):
            password = ""
    if not password:
        raise ToolError(
            "Пустой пароль. Передайте его через stdin или "
            "JACKETT_ADMIN_PASSWORD_NEW."
        )
    client.set_admin_password(password)
    print("Пароль администратора Jackett установлен.")
    return 0


def command_clear_admin_password(client, args):
    client.clear_admin_password()
    print("Пароль администратора Jackett удалён.")
    return 0


def build_parser():
    parser = argparse.ArgumentParser(
        description="Добавление и проверка индексов Jackett по названию (живой каталог Cardigann)."
    )
    parser.add_argument("--url", default=DEFAULT_URL, help="адрес Jackett (по умолчанию %(default)s)")
    parser.add_argument(
        "--media-root", default=str(DEFAULT_ROOT),
        help="корень установки media stack (для чтения ServerConfig.json)",
    )
    parser.add_argument("--yes", action="store_true", help="брать первый подходящий индекс без вопроса")
    parser.add_argument(
        "--result", default="",
        help="записать id выбранного индекса в JSON-файл (для установщика)",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    listing = sub.add_parser("list", help="показать каталог Jackett")
    listing.add_argument("search", nargs="?", default="", help="часть названия")
    listing.add_argument("--configured", action="store_true", help="только настроенные")
    listing.add_argument("--limit", type=int, default=60, help="сколько строк показать")

    add = sub.add_parser("add", help="настроить индекс по названию")
    add.add_argument("name", nargs="?", default="", help="часть названия; пусто = выбрать из каталога")
    add.add_argument("--force", action="store_true", help="перезаписать уже настроенный индекс")
    add.add_argument(
        "--set", action="append", default=[], metavar="ID=VALUE",
        help="задать поле без вопроса (можно несколько раз)",
    )

    browse = sub.add_parser(
        "browse", help="выбрать один или несколько индексов из каталога Jackett"
    )
    browse.add_argument("--force", action="store_true", help="перезаписать уже настроенный индекс")
    browse.add_argument(
        "--set", action="append", default=[], metavar="ID=VALUE",
        help="задать поле без вопроса (можно несколько раз)",
    )

    test = sub.add_parser("test", help="проверить настроенный индекс")
    test.add_argument("name", nargs="?", default="", help="часть названия")

    show = sub.add_parser("show", help="показать поля индекса")
    show.add_argument("name", nargs="?", default="", help="часть названия")

    setpass = sub.add_parser(
        "set-admin-password",
        help="задать пароль администратора Jackett (читается из stdin)",
    )
    setpass.add_argument(
        "--password", default="",
        help="пароль (лучше не указывать: он останется в истории команд)",
    )

    sub.add_parser(
        "clear-admin-password",
        help="убрать пароль администратора Jackett (вход без пароля)",
    )

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    client = Jackett(args.url, args.media_root)
    try:
        client.login()
        if args.command == "list":
            command_list(client, args)
            return 0
        if args.command == "add":
            return command_add(client, args, args.yes)
        if args.command == "browse":
            return command_browse(client, args)
        if args.command == "test":
            if not args.name:
                args.name = input("Название индекса (часть названия): ").strip()
            return command_test(client, args, args.yes)
        if args.command == "show":
            if not args.name:
                args.name = input("Название индекса (часть названия): ").strip()
            return command_show(client, args, args.yes)
        if args.command == "set-admin-password":
            return command_set_admin_password(client, args)
        if args.command == "clear-admin-password":
            return command_clear_admin_password(client, args)
    except KeyboardInterrupt:
        print("\nОтменено.")
        return 130
    except EOFError:
        print("Ошибка: нужен интерактивный ввод (или передайте --set id=value).")
        return 2
    except WebUIRequired as exc:
        print("  Нужен веб-интерфейс Jackett.")
        print("  %s" % exc)
        print("  Откройте ссылку в браузере, добавьте индекс и нажмите Enter.")
        return 3
    except ToolError as exc:
        print("Ошибка: %s" % exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
