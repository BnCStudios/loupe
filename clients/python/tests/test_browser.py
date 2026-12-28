"""The client with loupe and Chromium. Needs LOUPE_BIN: python -m unittest discover -s tests -p "test_browser.py"."""

import unittest

import both

both.load("browser_suite.py", globals())

if __name__ == "__main__":
    unittest.main()
