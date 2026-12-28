"""Runs a suite that is written for asyncio a second time without its `async` and `await`, against loupe.sync_api."""

import argparse
import asyncio
import atexit
import functools
import inspect
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent), str(HERE.parent / "tools")]

from make_sync import RULES  # noqa: E402

RULES = (
    *RULES,
    (r"\basync_api\b", "sync_api"),
    (r"\basyncio\.sleep\b", "time.sleep"),
)

#: What `test_browser.py` was started with. Under `unittest discover` there is no loupe.
flags = argparse.Namespace(loupe_bin=None, no_sandbox=False)

loop = asyncio.new_event_loop()  # The same one for all tests, which can share a browser that way.
atexit.register(loop.close)


def run(result):
    """What a call gives, also when it is async."""
    return loop.run_until_complete(result) if inspect.isawaitable(result) else result


def blocking(test):
    @functools.wraps(test)
    def call(self):
        return run(test(self))

    return call


def load(name: str, module: dict) -> None:
    """Puts the tests of `name` into a module, twice."""
    path = HERE / name
    source = path.read_text("utf-8")
    without = source
    for pattern, replacement in RULES:
        without = re.sub(pattern, replacement, without)
    for flavour, text in (("Async", source), ("Sync", without)):
        space = {"__name__": f"{path.stem}_{flavour.lower()}", "__file__": str(path)}
        exec(compile(text, str(path), "exec"), space)
        for own in list(space.values()):
            if isinstance(own, type) and issubclass(own, unittest.TestCase) and own.__module__ == space["__name__"]:
                own.__name__ = own.__qualname__ = own.__name__ + flavour
                own.__module__ = module["__name__"]
                for key, test in list(vars(own).items()):
                    if key.startswith("test") and inspect.iscoroutinefunction(test):
                        setattr(own, key, blocking(test))
                module[own.__name__] = own
