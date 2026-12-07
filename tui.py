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
