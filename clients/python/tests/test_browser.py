"""The client with loupe and Chromium: python tests/test_browser.py --loupe-bin PATH [--no-sandbox] [arguments of unittest]."""

import argparse
import sys
import unittest

import both

if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--loupe-bin")
    parser.add_argument("--no-sandbox", action="store_true")
    _, sys.argv[1:] = parser.parse_known_args(namespace=both.flags)

both.load("browser_suite.py", globals())

if __name__ == "__main__":
    unittest.main()
