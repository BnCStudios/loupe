"""Writes loupe/sync_api.py, which is loupe/async_api.py without its `async` and `await`. With --check, only compares."""

import re
import sys
from pathlib import Path

HEADER = "# Made from async_api.py by tools/make_sync.py. Change that file, and run this program again.\n"
RULES = (
    (r"\basync (def|with) ", r"\1 "),
    (r"\bawait ", ""),
    (r"\b__a(enter|exit)__\b", r"__\1__"),
    (r"\bAsync(?=Connection\b)", "Sync"),
    (r"\basync_playwright\b", "sync_playwright"),
    (r"over loupe, for asyncio", "over loupe, for programs without asyncio"),
)


def make_sync(source: str) -> str:
    for pattern, replacement in RULES:
        source = re.sub(pattern, replacement, source)
    return HEADER + source


if __name__ == "__main__":
    package = Path(__file__).resolve().parent.parent / "loupe"
    text = make_sync((package / "async_api.py").read_text("utf-8"))
    if "--check" not in sys.argv:
        (package / "sync_api.py").write_bytes(text.encode("utf-8"))
    elif (package / "sync_api.py").read_text("utf-8") != text:
        sys.exit("loupe/sync_api.py is not up to date, run tools/make_sync.py")
