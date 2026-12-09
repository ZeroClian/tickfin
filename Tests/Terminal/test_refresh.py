import importlib.util
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("terminal_ui", ROOT / "scripts/preview-tui.py")
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)


class Screen:
    """Wait for two successive quotes without sending a key or changing any files."""
    def __init__(self):
        self.prices = []
        self.deadline = time.monotonic() + 4

    def timeout(self, delay): pass
    def erase(self): pass
    def refresh(self): pass
    def getmaxyx(self): return (24, 90)

    def addstr(self, y, x, text, *attrs):
        for price in ("101.00", "102.00"):
            if price in text and price not in self.prices:
                self.prices.append(price)

    def getch(self):
        if len(self.prices) == 2 or time.monotonic() >= self.deadline:
            return ord("q")
        time.sleep(0.02)
        return -1


class QuoteRefreshTests(unittest.TestCase):
    def test_watchlist_refreshes_twice_without_cache_changes_or_keypresses(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            reader = root / "reader"
            reader.write_text("""#!/usr/bin/env python3
import json, sys, time
from pathlib import Path
if sys.argv[1] == 'history':
    sys.exit(1)
counter = Path(__file__).with_name('count')
n = int(counter.read_text())+1 if counter.exists() else 1
counter.write_text(str(n))
row = dict(symbol='sh600519',alias='GZMT',name='贵州茅台',timestamp=f'2026-12-09 10:00:0{n}',
           price=f'{100+n}.00',change='+1.00',percent='+1.00%',previous='100.00',high='102.00',low='100.00',points=[])
print(json.dumps(dict(rows=[row], market='交易中', nextRefresh=time.time()+(0.15 if n==1 else 3600))))
""", encoding="utf-8")
            reader.chmod(0o755)
            screen = Screen()
            with patch.object(ui, "DATA", root), patch.object(ui, "palette", return_value=dict.fromkeys(
                    ["brand","selected","up","down","chart","rule"],0)), patch.object(ui.curses, "curs_set"):
                ui.interact(screen, str(reader), True, [])
            self.assertEqual(screen.prices, ["101.00", "102.00"])
            self.assertEqual((root / "count").read_text(), "2")
            self.assertFalse((root / "quotes-cache.json").exists())


if __name__ == "__main__":
    unittest.main()
