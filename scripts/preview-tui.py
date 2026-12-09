#!/usr/bin/env python3
"""Tickfin 自选与分时。直接联网刷新 A 股和 ETF 行情。"""

import argparse
import curses
import json
import os
import shutil
import subprocess
import sys
import time
import threading
import unicodedata
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DATA = Path.home() / "Library/Application Support/StockBar"
BLOCKS = "▁▂▃▄▅▆▇█"
MISSING = "—"


def build_reader():
    base = ["swift", "build", "--package-path", str(ROOT), "--build-system", "native"]
    build = subprocess.run(base + ["--product", "TickfinTerminalData"], capture_output=True)
    if build.returncode:
        raise RuntimeError((build.stdout + build.stderr).decode(errors="replace").strip())
    directory = subprocess.check_output(base + ["--show-bin-path"], text=True, stderr=subprocess.PIPE).strip()
    return str(Path(directory) / "TickfinTerminalData")


def read_rows(reader, *args):
    result = subprocess.run([reader, *map(str, args)], capture_output=True, text=True)
    if result.returncode:
        raise ValueError(result.stderr.strip() or "行情读取失败")
    return json.loads(result.stdout)


class PendingRead:
    """Drain both pipes while the terminal keeps handling keystrokes."""
    def __init__(self, reader, *args):
        self.process = subprocess.Popen([reader, *map(str, args)], stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True)
        self.worker = threading.Thread(target=self._read, daemon=True)
        self.worker.start()

    def _read(self):
        self.output, self.error = self.process.communicate()

    def ready(self):
        return not self.worker.is_alive()

    def result(self):
        if self.process.returncode:
            raise ValueError(self.error.strip() or "行情读取失败")
        return json.loads(self.output)

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.worker.join()


class LiveQuotes:
    def __init__(self, reader, symbols):
        self.reader = reader
        self.symbols = symbols
        self.version = None
        self.pending = None
        self.next_refresh = 0
        self.rows = []
        self.market = ""
        self.warning = ""
        self.checked_at = ""

    def close(self):
        if self.pending is not None:
            self.pending.close()
            self.pending = None

    def update(self, force=False):
        if not self.symbols:
            try:
                version = (DATA / "state.json").stat().st_mtime_ns
            except FileNotFoundError:
                version = None
            if version != self.version:
                self.close()
                self.version, force = version, True
        if self.pending is not None and self.pending.ready():
            pending, self.pending = self.pending, None
            self.checked_at = time.strftime("%H:%M:%S")
            # A reader error should remain visible and be retried without spinning.
            self.next_refresh = time.time() + 15
            try:
                response = pending.result()
                previous = {row["symbol"]: row for row in self.rows}
                rows = response["rows"]
                regressed = False
                for row in rows:
                    old = previous.get(row["symbol"])
                    if old and old["timestamp"] > row["timestamp"]:
                        regressed = True
                        # Keep the last accepted quote and any updated display alias.
                        for key in ("timestamp", "price", "previous", "high", "low", "change", "percent"):
                            row[key] = old[key]
                self.rows = rows
                self.market = response["market"]
                self.warning = response.get("warning") or ("部分报价沿用上次结果" if regressed else "")
                self.next_refresh = response.get("nextRefresh") or float("inf")
            except (OSError, ValueError) as exc:
                self.warning = "刷新失败 · " + str(exc)
        if self.pending is None and (force or time.time() >= self.next_refresh):
            self.pending = PendingRead(self.reader, "snapshot", DATA, *self.symbols)


def cells(text):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def clip(text, width):
    result = []
    for char in text:
        if not char.isprintable():
            char = " "
        width -= cells(char)
        if width < 0:
            break
        result.append(char)
    return "".join(result)


def field(value, width, right=False):
    value = clip(value, width)
    padding = " " * (width - cells(value))
    return padding + value if right else value + padding


def market_minute(stamp):
    minutes = int(stamp[:2]) * 60 + int(stamp[2:])
    return (0, minutes - 570) if minutes < 720 else (1, minutes - 780)


def series_columns(points, half):
    columns = [[] for _ in range(2 * half + 1)]
    for stamp, value in points:
        session, minute = market_minute(stamp)
        x = session * (half + 1) + round(minute * (half - 1) / 120)
        columns[x].append(float(value))
    return columns


def spark(points):
    if not points:
        return MISSING
    values = [float(value) for _, value in points]
    lo, hi = min(values), max(values)
    def block(bucket):
        if not bucket:
            return " "
        return BLOCKS[round(7 * (bucket[-1] - lo) / (hi - lo))] if hi > lo else BLOCKS[3]
    return "".join(block(bucket) for bucket in series_columns(points, 6))


def table(rows, width, revealed, selected=None, histories=None):
    # Fixed numeric columns keep prices aligned while scrolling or changing focus.
    name_width = 14 if width >= 62 else 10
    def line(mark, label, price, pct, change, extra):
        parts = [mark + field(label, name_width), field(price, 9, True), field(pct, 8, True)]
        if width >= 52:
            parts.append(field(change, 9, True))
        if width >= 68:
            parts.append(extra)
        return "  ".join(parts)
    yield line("  ", "名称" if revealed else "代号", "现价", "涨跌幅", "涨跌额", "当日分时")
    for i, row in enumerate(rows):
        trace = row["points"] or (histories or {}).get(row["symbol"], [])
        yield line("› " if i == selected else "  ", row["name" if revealed else "alias"],
                   row["price"], row["percent"], row["change"], spark(trace) if width >= 68 else "")


def price_chart(points, width, height, selected=None):
    # Each cell contains two columns by four dots. Only contiguous minutes are connected.
    half = (width - 12) // 2
    chart_width = 2 * half + 1
    dots = [[0] * chart_width for _ in range(height)]
    bits = ((1, 2, 4, 64), (8, 16, 32, 128))
    prices = [float(price) for _, price in points]
    low, high = min(prices), max(prices)
    precision = len(points[0][1].partition(".")[2])
    def position(stamp, price):
        session, minute = market_minute(stamp)
        x = 2 * session * (half + 1) + round(minute * (2 * half - 1) / 120)
        y = round((high - price) / (high - low) * (4 * height - 1)) if high > low else height * 2
        return x, y
    def dot(x, y):
        dots[y // 4][x // 2] |= bits[x % 2][y % 4]
    last = None
    for (stamp, _), value in zip(points, prices):
        session, minute = market_minute(stamp)
        x, y = position(stamp, value)
        dot(x, y)
        if last and last[0] == session and minute - last[1] == 1:
            px, py = last[2:]
            distance = max(abs(x - px), abs(y - py))
            for j in range(1, distance):
                dot(round(px + (x - px) * j / distance), round(py + (y - py) * j / distance))
        last = session, minute, x, y
    lines = []
    for i, row in enumerate(dots):
        label = ""
        if i == 0 or i == height - 1:
            label = f"{high if i == 0 else low:.{precision}f}"
        pixels = "".join(chr(0x2800 + cell) if cell else " " for cell in row)
        lines.append(f"{label:>8} │{pixels}")
    axis = "09:30" + "11:30".rjust(half - 5) + " " + "13:00" + "15:00".rjust(half - 5)
    if selected is not None:
        x, _ = position(points[selected][0], prices[selected])
        lines.append(" " * (10 + x // 2) + "▲")
    return lines + [" " * 10 + axis]


class History:
    def __init__(self, reader):
        self.reader = reader
        self.rows = {}
        self.process = None
        self.key = None
        self.last_attempt = 0
        self.message = ""

    def close(self):
        if self.process is not None:
            self.process.close()
            self.process = None

    def update(self, row, force=False):
        key = (row["symbol"], row["timestamp"][:10])
        if self.key != key:
            self.close()
            self.key, self.last_attempt, self.message = key, 0, ""
        if self.process is not None and self.process.ready():
            try:
                result = self.process.result()[0]
            except (ValueError, OSError):
                self.message = "分时读取失败 · r 重试"
            else:
                if key[1] and result["timestamp"][:10] != key[1]:
                    self.message = "分时与报价交易日不同"
                elif not result["points"]:
                    self.message = "暂无分时数据"
                else:
                    self.rows[key] = (result, row["timestamp"])
                    self.message = ""
            self.process = None
        entry = self.rows.get(key)
        # A finished session does not need another chart request while the quote is unchanged.
        refresh = not entry or entry[1] != row["timestamp"]
        if self.process is None and (force or (refresh and time.monotonic() - self.last_attempt >= 60)):
            self.process = PendingRead(self.reader, "history", key[0])
            self.last_attempt = time.monotonic()
            self.message = "正在读取分时…"
        return entry[0] if entry else None


def palette():
    light = curses.A_BOLD
    styles = dict(brand=light, selected=curses.A_REVERSE, up=light, down=light, chart=light, rule=0)
    if not curses.has_colors() or "NO_COLOR" in os.environ:
        return styles
    try:
        curses.start_color()
        curses.use_default_colors()
        for index, (role, color) in enumerate([("brand", curses.COLOR_CYAN), ("up", curses.COLOR_RED),
                                                ("down", curses.COLOR_GREEN), ("chart", curses.COLOR_CYAN)], 1):
            curses.init_pair(index, color, -1)
            styles[role] = curses.color_pair(index) | light
    except curses.error:
        pass
    return styles


def interact(screen, reader, live, rows, symbols=()):
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    styles = palette()
    screen.timeout(300 if live else -1)
    history = History(reader)
    feed = LiveQuotes(reader, symbols) if live else None
    selected, offset = 0, 0
    detail, revealed, cursor_time = False, False, None
    error, reload_now = "", False
    try:
        while True:
            if live:
                prior = rows[selected]["symbol"] if rows else None
                try:
                    feed.update(reload_now)
                    rows, error = feed.rows, feed.warning
                except OSError as exc:
                    error = "刷新失败 · " + str(exc)
                selected = next((i for i, row in enumerate(rows) if row["symbol"] == prior), 0)
                if not rows or rows[selected]["symbol"] != prior:
                    detail, revealed, cursor_time = False, False, None
            h, cols = screen.getmaxyx()
            w = min(100, cols - 3)
            screen.erase()
            def put(y, text, attr=0, x=1):
                if 0 <= y < h and x < cols - 1:
                    screen.addstr(y, x, clip(text, min(w, cols - 1 - x)), attr)
            row = rows[selected] if rows else None
            series = row if not live else None
            if live and row:
                series = history.update(row, reload_now)
            reload_now = False
            points = series["points"] if series else []
            cursor = len(points) - 1
            if cursor_time and points:
                cursor = min(range(len(points)), key=lambda i: abs(int(points[i][0]) - int(cursor_time)))
            if w < 35 or h < 12:
                put(0, "请放大终端 · q 退出")
            else:
                title = "TICKFIN   /   " + ("分时" if detail else "自选")
                put(0, title, styles["brand"])
                badge = ("联网行情 · " + (feed.market or "查询中")) if live else "历史样本"
                put(0, badge, x=w - cells(badge) + 1)
                put(1, "─" * w, styles["rule"])
                if not rows:
                    put(3, error or ("正在获取行情…" if live and feed.pending else "暂无自选 · 可运行 Tickfin.command 600519"))
                    put(5, "r 刷新  q 退出")
                else:
                    stamp = row["timestamp"] or "等待行情"
                    if live and w >= 64:
                        check = "正在查询" if feed.pending else "本机查询 " + feed.checked_at
                        stamp += "   ·   " + check
                    if not detail:
                        put(2, f"自选 {len(rows)}   ·   选中报价 {stamp}")
                        limit = max(1, min(len(rows), h - 10))
                        offset = min(max(offset, selected - limit + 1), selected, max(0, len(rows) - limit))
                        visible = rows[offset:offset + limit]
                        traces = {r["symbol"]: history.rows[(r["symbol"], r["timestamp"][:10])][0]["points"]
                                  for r in visible if (r["symbol"], r["timestamp"][:10]) in history.rows}
                        for i, line in enumerate(table(visible, w, revealed, selected - offset, traces)):
                            active = i == selected - offset + 1
                            put(4 + i, line, styles["selected"] if active else (curses.A_BOLD if i == 0 else 0))
                            if i and not active:
                                pct = visible[i-1]["percent"]
                                if pct != MISSING:
                                    value = line.find(pct, 12)
                                    if value >= 0:
                                        put(4+i, pct, styles["down" if pct.startswith("-") else "up"], 1 + cells(line[:value]))
                        y = 6 + len(visible)
                    else:
                        put(2, "报价 " + stamp)
                        y = 4
                    label = clip(row["name" if revealed else "alias"], 18)
                    put(y, f'{label}   {row["price"]}   {row["percent"]}', curses.A_BOLD)
                    if detail:
                        put(y+1, f'昨收 {row["previous"]}   高 {row["high"]}   低 {row["low"]}')
                    else:
                        put(y+1, "当日分时")
                    chart_y = y + 2
                    if detail and points:
                        t, value = points[cursor]
                        put(chart_y, f'分时 {series["timestamp"][:10]} {t[:2]}:{t[2:]}   {value}', styles["brand"])
                        chart_y += 1
                    chart_height = min(8 if detail else 5, h - chart_y - (5 if detail else 4))
                    if w >= 40 and chart_height >= 2 and points:
                        for i, line in enumerate(price_chart(points, w, chart_height, cursor if detail else None)):
                            put(chart_y + i, line, styles["chart"] if i < chart_height else 0)
                    elif not points:
                        put(chart_y, history.message or "暂无分时数据")
                    if error or (points and history.message and live):
                        put(h - 3, error or history.message)
                    hints = "←→ 逐分  Esc 返回" if detail else "↑↓ 选择  Enter 分时"
                    keys = hints + ("  n 名称  r 刷新  q 退出" if live else "  n 名称  q 退出")
                    if cells(keys) > w:
                        keys = ("←→ 逐分  Esc 返回" if detail else "↑↓ 选择  ↵ 分时") + "  n 名称  q 退出"
                    put(h - 2, keys)
            screen.refresh()
            key = screen.getch()
            if key == ord("q"):
                break
            if key == ord("r"):
                reload_now = live
            if not row:
                continue
            if key == ord("n"):
                revealed = not revealed
            elif not detail:
                if key in (curses.KEY_DOWN, curses.KEY_UP):
                    selected = max(0, min(len(rows) - 1, selected + (1 if key == curses.KEY_DOWN else -1)))
                elif key in (10, 13, curses.KEY_ENTER):
                    detail, cursor_time = True, None
            elif key == 27:
                detail, revealed, cursor_time = False, False, None
            elif points and key in (curses.KEY_LEFT, curses.KEY_RIGHT):
                index = max(0, min(len(points) - 1, cursor + (1 if key == curses.KEY_RIGHT else -1)))
                cursor_time = points[index][0] if index < len(points) - 1 else None
    finally:
        history.close()
        if feed:
            feed.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--local", action="store_true", help="使用已保存的自选，直接联网刷新（默认）")
    mode.add_argument("--demo", action="store_true", help="查看固定的历史行情样本")
    parser.add_argument("--once", action="store_true", help="打印一次行情后退出")
    parser.add_argument("symbols", nargs="*", metavar="代码", help="本次关注的股票或 ETF，如 600519 159915")
    args = parser.parse_args()
    if args.symbols and args.demo:
        parser.error("--demo 仅展示固定样本")
    reader = build_reader()
    interactive = not args.once and sys.stdin.isatty() and sys.stdout.isatty() and os.getenv("TERM") not in (None, "dumb")
    rows = read_rows(reader, "demo", ROOT / "docs/fixtures") if args.demo else []
    if interactive:
        curses.wrapper(interact, reader, not args.demo, rows, args.symbols)
        return
    warning = ""
    heading = "历史样本"
    if not args.demo:
        response = read_rows(reader, "snapshot", DATA, *args.symbols)
        rows, warning = response["rows"], response.get("warning")
        heading = "联网行情 · " + response["market"]
    print("TICKFIN  /  自选    " + heading)
    if rows:
        for line in table(rows, shutil.get_terminal_size().columns - 3, False):
            print(line)
        stamps = [row["timestamp"] for row in rows if row["timestamp"]]
        if stamps:
            print("最早报价", min(stamps))
    else:
        print("暂无自选 · 可运行 Tickfin.command 600519")
    if warning:
        print(warning, file=sys.stderr)
        if not any(row["timestamp"] for row in rows):
            sys.exit(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
