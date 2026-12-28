"""Against mock_loupe.py, which refuses whatever the protocol of `loupe --pipe` does not allow. Run by test_mock.py, see both.py."""

import asyncio  # noqa: F401
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

from both import run

from loupe.async_api import Error, ExpectationError, TimeoutError, async_playwright, expect

MOCK = Path(__file__).resolve().parent / "mock_loupe.py"
NONE = 2**32 - 1


class MockTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.log = self.folder / "log"

    async def start(self, **steps):
        """A page of a mock that does the steps, given by method with `_` for the dot."""
        self.playwright = await async_playwright().start()
        self.addCleanup(lambda: run(self.playwright.stop()))
        self.browser = await self.playwright.chromium.launch(loupe_path=self.command(**steps))
        self.context = await self.browser.new_context()
        self.page = await self.context.new_page()
        self.seen = len(self.requests())
        return self.page

    def command(self, **steps):
        script = self.folder / "script"
        script.write_text(json.dumps({name.replace("_", ".", 1): own for name, own in steps.items()}), "utf-8")
        return [sys.executable, str(MOCK), str(self.log), str(script)]

    def requests(self):
        return [json.loads(line) for line in self.log.read_text("utf-8").splitlines()] if self.log.exists() else []

    def sent(self, *without):
        """What was sent since the last time, as (method, params), without requests for the address."""
        new, self.seen = self.requests()[self.seen :], len(self.requests())
        return [(own["method"], own.get("params")) for own in new if "method" in own and own["method"] not in ("page.url", *without)]


class ProtocolTest(MockTest):
    async def check(self, call, method, **params):
        """The call sends just this, for the page and with the default limit unless there is another one."""
        result = await call
        if method.startswith(("page.", "locator.", "expect.")) and method != "page.unroute":
            params.setdefault("timeoutMs", 5000 if method.startswith("expect.") else 30000)
        own = {"context": "c1"} if method.startswith("context.") else {"page": "p1"}
        self.assertEqual(self.sent(), [(method, {**own, **params})])
        return result

    async def test_a_launch_says_hello_and_goodbye(self):
        async with async_playwright() as p:
            browser = await p.chromium.launch(
                executable_path="/bin/chrome", args=["--lang=de"], timeout=1500.2, chromium_sandbox=False, headless=True, loupe_path=self.command()
            )
            process = browser._connection.process
            self.assertIsNone(process.poll())
            await browser.close()
            await browser.close()
            self.assertEqual(process.poll(), 0)
        first, *rest = self.requests()
        self.assertEqual((first["method"], first["params"]["protocolVersion"]), ("initialize", 1))
        self.assertEqual(
            [(own.get("method"), own.get("params")) for own in rest],
            [
                ("browser.launch", {"args": ["--lang=de"], "timeoutMs": 1501, "executable": "/bin/chrome", "hasNoSandbox": True}),
                ("browser.close", {"browser": "b1"}),
                ("shutdown", {}),
            ],
        )

    async def test_the_sandbox_stays_on(self):
        await self.start()
        self.assertEqual(self.requests()[1]["params"], {"args": [], "timeoutMs": 30000})

    async def test_leaving_closes_what_is_left(self):
        async with async_playwright() as p:
            browsers = [await p.chromium.launch(loupe_path=self.command()) for _ in range(2)]
            async with await browsers[0].new_context() as context:
                async with await context.new_page() as page:
                    self.assertFalse(page.is_closed())
                self.assertTrue(page.is_closed())
                self.assertEqual(context.pages, [])
            self.assertEqual(browsers[0].contexts, [])
        self.assertEqual([own._connection.process.poll() for own in browsers], [0, 0])
        with self.assertRaisesRegex(Error, "closed"):
            await browsers[0].new_context()

    async def test_a_browser_that_already_runs(self):
        async with async_playwright() as p:
            browser = await p.chromium.connect_over_cdp("http://127.0.0.1:9222", timeout=0, loupe_path=self.command())
            self.assertEqual(len(browser.contexts), 1)
            await browser.contexts[0].clear_cookies()
            await browser.contexts[0].new_page()  # Of the size that its user likes.
        self.assertEqual([own["method"] for own in self.requests()[4:6]], ["context.newPage", "browser.close"])
        self.assertEqual(
            [own["params"] for own in self.requests()[1:4]],
            [{"endpoint": "http://127.0.0.1:9222", "timeoutMs": NONE}, {"browser": "b1"}, {"context": "c0"}],
        )

    async def test_contexts(self):
        await self.start()
        page = await self.browser.new_page(viewport={"width": 300, "height": 200})
        self.assertEqual(
            self.sent(),
            [
                ("browser.newContext", {"browser": "b1"}),
                ("context.newPage", {"context": "c1"}),
                ("page.setViewport", {"page": "p1", "width": 300, "height": 200, "timeoutMs": 30000}),
            ],
        )
        self.assertIs(page.context, self.browser.contexts[1])
        await page.close()
        self.assertEqual(self.sent(), [("context.close", {"context": "c1"})])
        self.assertEqual(self.browser.contexts, [self.context])
        state = {
            "cookies": [{"name": "a", "value": "b", "domain": "x.test", "path": "/", "expires": -1, "httpOnly": True, "secure": False, "sameSite": "Lax"}],
            "origins": [{"origin": "http://x.test", "localStorage": [{"name": "k", "value": "v"}]}],
        }
        path = self.folder / "state.json"
        path.write_text(json.dumps(state), "utf-8")
        for given in (state, path, str(path)):
            context = await self.browser.new_context(storage_state=given, no_viewport=True)
            await context.new_page()
            self.assertEqual(self.sent(), [("browser.newContext", {"browser": "b1", "storageState": state}), ("context.newPage", {"context": "c1"})])

    async def test_cookies_and_storage(self):
        await self.start()
        context = self.context
        self.assertEqual(
            await self.check(context.cookies(), "context.cookies"), [{"name": "a", "value": "b", "domain": "x.test", "path": "/", "expires": -1}]
        )
        cookie = {"name": "a", "value": "b", "url": "http://x.test/"}
        await self.check(context.add_cookies([{**cookie, "sameSite": None}]), "context.addCookies", cookies=[cookie])
        await self.check(context.clear_cookies(), "context.clearCookies")
        path = self.folder / "new" / "state.json"
        state = await self.check(context.storage_state(path=path), "context.storageState", origins=[])
        self.assertEqual(state, {"cookies": [{"name": "a", "value": "b"}], "origins": [{"origin": "http://x.test", "localStorage": []}]})
        self.assertEqual(json.loads(path.read_text("utf-8")), state)

    async def test_storage_of_all_origins_that_were_seen(self):
        await self.start()
        async with await self.browser.new_context(storage_state={"origins": [{"origin": "http://old.test"}]}) as context:
            page = await context.new_page()
            for url in ("http://x.test/a", "https://y.test:8443?b", "http://x.test/c", "about:blank"):
                await page.goto(url)
            await page.close()
            self.sent()
            await self.check(context.storage_state(), "context.storageState", origins=["http://old.test", "http://x.test", "https://y.test:8443"])

    async def test_pages(self):
        page = await self.start()
        self.assertEqual(self.requests()[4]["params"], {"page": "p1", "width": 1280, "height": 720, "timeoutMs": 30000})
        await self.check(page.goto("http://x.test"), "page.goto", url="http://x.test/", waitUntil="load")
        self.assertEqual(page.url, "http://x.test/")
        await self.check(page.goto("http://x.test/a", wait_until="domcontentloaded", timeout=0.1), "page.goto", url="http://x.test/a", waitUntil="domcontentloaded", timeoutMs=1)
        self.assertEqual(await self.check(page.title(), "page.title"), "the title")
        self.assertEqual(await self.check(page.content(), "page.content"), "<html></html>")
        self.assertEqual(await self.check(page.evaluate("1 + 1"), "page.evaluate", expression="1 + 1"), 42)
        await self.check(page.evaluate("(x) => x;", {"a": [1, None, "\u00fc"]}), "page.evaluate", function="(x) => x", arg={"a": [1, None, "\u00fc"]})
        await self.check(page.wait_for_function("window.x", timeout=7), "page.waitForFunction", expression="window.x", timeoutMs=7)
        await self.check(page.wait_for_function("(x) => x", arg=0), "page.waitForFunction", function="(x) => x", arg=0)
        path = self.folder / "new" / "page.png"
        self.assertEqual(await self.check(page.screenshot(path=path, timeout=9), "page.screenshot", timeoutMs=9), b"\x89PNG")
        self.assertEqual(path.read_bytes(), b"\x89PNG")
        await self.check(page.set_viewport_size({"width": 1, "height": 2}), "page.setViewport", width=1, height=2)
        first = {"css": "li", "first": True}
        self.assertEqual(repr(await self.check(page.wait_for_selector("li"), "locator.waitFor", locator=first, state="visible")), "<Locator locator('li').first>")
        self.assertIsNone(await self.check(page.wait_for_selector("li", state="hidden", timeout=5), "locator.waitFor", locator=first, state="hidden", timeoutMs=5))
        self.assertIsNone(await self.check(page.wait_for_selector("li", state="detached", strict=True), "locator.waitFor", locator={"css": "li"}, state="detached"))
        await self.check(page.close(), "page.close")
        await page.close()
        self.assertEqual(self.sent(), [])
        with self.assertRaisesRegex(Error, "closed"):
            await page.title()

    async def test_waiting_for_an_address_and_its_page(self):
        page = await self.start(page_waitForURL=[{"sleep": 0.2}] * 2, page_waitForFunction=[{}] * 3 + [{"error": ["Timeout", ""]}])
        for url, options, ready in (
            ("**/a", {}, "document.readyState === 'complete'"),
            ("**/a", {"wait_until": "domcontentloaded"}, "document.readyState !== 'loading'"),
            (re.compile("blank"), {"wait_until": "load"}, "document.readyState === 'complete'"),
        ):
            await page.wait_for_url(url, timeout=5000, **options)
            *first, (method, params) = self.sent()
            self.assertEqual(first, [("page.waitForURL", {"page": "p1", "url": url, "timeoutMs": 5000})] if isinstance(url, str) else [])
            self.assertEqual((method, params["expression"]), ("page.waitForFunction", ready))
            # The clock of Python 3.9 goes on in steps of 16 ms on Windows.
            self.assertTrue(0 < params["timeoutMs"] <= (4850 if first else 5000), params)
        with self.assertRaisesRegex(TimeoutError, "page.wait_for_url: about:blank was not loaded in time"):
            await page.wait_for_url("**/a")

    async def test_limits(self):
        page = await self.start()
        self.context.set_default_timeout(100)
        await self.check(page.title(), "page.title", timeoutMs=100)
        page.set_default_timeout(0)
        await self.check(page.locator("a").click(), "locator.click", locator={"css": "a"}, timeoutMs=NONE)
        await self.check(page.locator("a").click(timeout=1.01), "locator.click", locator={"css": "a"}, timeoutMs=2)
        await self.check(page.locator("a").click(timeout=float("inf")), "locator.click", locator={"css": "a"}, timeoutMs=NONE)
        await self.check(page.close(), "page.close", timeoutMs=NONE)
        for wrong in (-1, "5", True, float("nan")):
            with self.assertRaisesRegex(Error, "milliseconds"):
                self.context.set_default_timeout(wrong)

    async def test_locators(self):
        page = await self.start()
        for locator, params, shown in (
            (page.locator("css=a[href='>>']"), {"css": "a[href='>>']"}, """locator("css=a[href='>>']")"""),
            (page.locator("text=Sign in"), {"text": "Sign in"}, "locator('text=Sign in')"),
            (page.locator("text='Sign \\'in'"), {"text": "Sign 'in", "exact": True}, None),
            (page.locator("data-testid= a "), {"testId": "a"}, "locator('data-testid= a ')"),
            (page.locator('"Sign in"'), {"text": "Sign in", "exact": True}, None),
            (page.get_by_role("button"), {"role": "button"}, "get_by_role('button')"),
            (page.get_by_role("button", name="Save", exact=True).first, {"role": "button", "name": "Save", "exact": True, "first": True}, "get_by_role('button', name='Save', exact=True).first"),
            (page.get_by_text("a", exact=False).last, {"text": "a", "last": True}, "get_by_text('a', exact=False).last"),
            (page.get_by_label("a", exact=True).nth(2), {"label": "a", "exact": True, "nth": 2}, "get_by_label('a', exact=True).nth(2)"),
            (page.get_by_test_id("a").nth(-1), {"testId": "a", "last": True}, "get_by_test_id('a').nth(-1)"),
            (page.locator("a").nth(1).first.last.nth(0), {"css": "a", "nth": 1}, "locator('a').nth(1)"),
        ):
            self.assertEqual(await self.check(locator.count(), "locator.count", locator=params), 3)
            self.assertIn(shown or "locator", repr(locator))

    async def test_actions(self):
        page = await self.start()
        for target, own in ((page.locator("a"), {"css": "a"}), (page, {"css": "a", "first": True})):

            def act(name, *args, **options):
                return getattr(target, name)(*(["a"] if target is page else []), *args, **options)

            await self.check(act("click"), "locator.click", locator=own)
            await self.check(act("check", timeout=5), "locator.check", locator=own, timeoutMs=5)
            await self.check(act("uncheck"), "locator.uncheck", locator=own)
            await self.check(act("fill", ""), "locator.fill", locator=own, value="")
            await self.check(act("press", "Control+A"), "locator.press", locator=own, key="Control+A")
            await self.check(act("select_option", "x"), "locator.selectOption", locator=own, values=["x"])
            await self.check(act("select_option", ["x", "y"], label="z"), "locator.selectOption", locator=own, values=["x", "y", "z"])
            self.assertEqual(await self.check(act("text_content"), "locator.textContent", locator=own), "some  text")
            self.assertEqual(await self.check(act("input_value"), "locator.inputValue", locator=own), "some value")
            self.assertIs(await self.check(act("is_visible"), "locator.isVisible", locator=own), True)
            for name, args in (("click", ()), ("fill", ("x",)), ("press", ("x",)), ("check", ()), ("uncheck", ()), ("select_option", ("x",))):
                with self.assertRaisesRegex(Error, "'force' is not supported by the loupe client"):
                    await act(name, *args, force=True)
        await self.check(page.click("a", strict=True), "locator.click", locator={"css": "a"})
        await self.check(page.locator("a").wait_for(), "locator.waitFor", locator={"css": "a"}, state="visible")
        await self.check(page.locator("a").wait_for(state="attached"), "locator.waitFor", locator={"css": "a"}, state="attached")

    async def test_expectations_of_the_daemon(self):
        page = await self.start()
        own = {"css": "a"}
        text = expect(page.locator("a"))
        await self.check(text.to_be_visible(), "expect.visible", locator=own)
        await self.check(text.not_to_be_hidden(timeout=5), "expect.visible", locator=own, timeoutMs=5)
        await self.check(text.to_be_hidden(), "expect.hidden", locator=own)
        await self.check(text.not_to_be_visible(), "expect.hidden", locator=own)
        await self.check(text.to_have_text("x"), "expect.text", locator=own, expected={"exact": "x"})
        await self.check(text.to_contain_text("x"), "expect.text", locator=own, expected={"contains": "x"})
        await self.check(text.to_have_value("x"), "expect.value", locator=own, expected="x")
        await self.check(expect(page).to_have_url("**/x"), "expect.url", url="**/x")

    async def test_expectations_of_the_client(self):
        waits = [{"result": {"text": "wait"}}] * 2
        page = await self.start(locator_textContent=[*waits, {}], locator_inputValue=[{"result": {"value": "wait"}}, {}])
        locator = page.locator("a")
        await expect(locator).to_have_text(re.compile("^some  t"))
        sent = self.sent()
        self.assertEqual([method for method, _ in sent], ["locator.textContent"] * 3)
        self.assertTrue(all(0 < params["timeoutMs"] <= 5000 for _, params in sent), sent)
        await expect(locator).not_to_have_text("some")
        await expect(locator).not_to_contain_text("wait")
        await expect(locator).to_contain_text(re.compile("text"))
        await expect(locator).not_to_have_value("wait")
        await expect(locator).to_have_value(re.compile("value$"))
        await expect(page).not_to_have_url("**/x")
        await expect(page).to_have_url(re.compile("^about:"))
        await page.wait_for_url(lambda url: url == "about:blank")
        self.sent()
        for call, message in (
            (lambda: expect(locator).not_to_have_text(" some text ", timeout=150), "not to have text ' some text ', but it was 'some  text'"),
            (lambda: expect(locator).not_to_contain_text("me te", timeout=1), "not to contain text"),
            (lambda: expect(locator).to_have_text(re.compile("^text"), timeout=1), "to have text /"),
            (lambda: expect(locator).not_to_have_value("some value", timeout=1), "not to have value 'some value'"),
            (lambda: expect(page).not_to_have_url("about:*", timeout=1), "not to be at 'about:\\*', but it was 'about:blank'"),
            (lambda: expect(page).to_have_url(re.compile("^x"), timeout=1), "to be at /"),
        ):
            with self.assertRaisesRegex(AssertionError, message):
                await call()
        with self.assertRaisesRegex(TimeoutError, "but it was 'about:blank'"):
            await page.wait_for_url(re.compile("^x"), timeout=150)
        for wrong in (["a"], None, 5):
            with self.assertRaisesRegex(Error, "not supported"):
                await expect(locator).to_have_text(wrong)
        with self.assertRaisesRegex(Error, "not supported"):
            expect("a")

    async def test_a_page_that_is_missing_or_loading_does_not_hold(self):
        page = await self.start(locator_textContent=[{"error": ["BrowserRefused", "loading"]}, {"error": ["ElementNotFound", "nothing matches"]}, {"error": ["AmbiguousLocator", "2 elements"]}])
        started = time.monotonic()
        with self.assertRaisesRegex(Error, "strict mode violation"):
            await expect(page.locator("a")).not_to_have_text("x")
        self.assertLess(time.monotonic() - started, 4)

    async def test_what_is_not_supported_fails_at_once(self):
        page = await self.start()
        calls = [
            lambda: self.playwright.chromium.launch(headless=False, loupe_path=["no such program"]),
            lambda: self.playwright.chromium.launch(channel="chrome", loupe_path=["no such program"]),
            lambda: self.playwright.chromium.connect_over_cdp("x", headers={}, loupe_path=["no such program"]),
            lambda: self.browser.new_context(user_agent="x"),
            lambda: self.browser.new_page(locale="de"),
            lambda: self.context.cookies(urls=["x"]),
            lambda: self.context.clear_cookies(name="x"),
            lambda: self.context.storage_state(indexed_db=True),
            lambda: self.context.add_cookies([{"name": "a", "value": "b", "partitionKey": "c"}]),
            lambda: self.browser.new_context(storage_state={"origins": [{"origin": "x", "indexedDB": [{"name": "x"}]}]}),
            lambda: page.goto("x", wait_until="networkidle"),
            lambda: page.goto("x", wait_until="commit"),
            lambda: page.goto("x", referer="y"),
            lambda: page.screenshot(full_page=True),
            lambda: page.screenshot(clip={}),
            lambda: page.wait_for_function("x", polling=5),
            lambda: page.wait_for_url("x", wait_until="networkidle"),
            lambda: page.wait_for_url("x", wait_until="commit"),
            lambda: page.route(re.compile("x"), print),
            lambda: page.route(lambda url: True, print),
            lambda: page.route("x", print, times=1),
            lambda: page.close(run_before_unload=True),
            lambda: page.get_by_role("button", name=re.compile("x")),
            lambda: page.get_by_role("button", checked=True),
            lambda: page.get_by_text(re.compile("x")),
            lambda: page.get_by_label(re.compile("x")),
            lambda: page.get_by_test_id(re.compile("x")),
            lambda: page.locator("a", has_text="x"),
            lambda: page.locator("a").first.nth(1),
            lambda: page.locator("a").nth(-2),
            lambda: page.select_option("a", index=1, value="x"),
            lambda: page.wait_for_selector("a", force=True),
            lambda: expect(page.locator("a")).to_have_text("x", ignore_case=True),
            lambda: expect(page.locator("a")).to_contain_text("x", use_inner_text=True),
            lambda: expect(page.locator("a")).to_be_visible(visible=False),
            lambda: expect(page).to_have_url("x", ignore_case=True),
        ]
        for selector in ("//a", "..", "(//a)[1]", "xpath=//a", "id=a", "role=button", "internal:text=a", "a >> b", "text=/a/i", "a:has-text('b')", "a:visible", ":text('a')", "li:nth-match(a, 1)"):
            calls.append(lambda selector=selector: page.click(selector))
        for number, call in enumerate(calls):
            with self.subTest(number=number), self.assertRaisesRegex(Error, "is not supported by the loupe client") as caught:
                await call()
            self.assertEqual(caught.exception.kind, "Unsupported")
        self.assertEqual(self.sent(), [])

    async def test_what_cannot_be_sent(self):
        page = await self.start()
        for call in (
            lambda: page.evaluate("(x) => x", {1, 2}),
            lambda: page.evaluate("(x) => x", float("nan")),
            lambda: page.evaluate("\ud800"),
            lambda: page.evaluate("1 + 1", 5),
            lambda: page.locator("a").select_option(),
        ):
            with self.assertRaises(Error) as caught:
                await call()
            self.assertEqual(caught.exception.kind, "InvalidArgument")
        self.assertEqual(self.sent(), [])
        self.assertEqual(await page.title(), "the title")

    async def test_what_the_daemon_could_not_read(self):
        page = await self.start()
        deep = []
        for _ in range(130):
            deep = [deep]
        for value, message in (("\u00fc" * 2_100_000, "longer than 4194304 bytes"), (deep, "nested deeper than 128")):
            with self.assertRaisesRegex(Error, "page.evaluate: .*" + message) as caught:
                await page.evaluate("(x) => x", value)
            self.assertEqual(caught.exception.kind, "InvalidArgument")
        await page.evaluate("(x) => x", ['[' * 200, '\\"' + '{' * 200])
        self.assertEqual([method for method, _ in self.sent()], ["page.evaluate"])

    async def test_what_cannot_be_finished_is_closed_again(self):
        await self.start(page_setViewport=[{}] + [{"error": ["Timeout", "too slow"]}] * 2)
        with self.assertRaisesRegex(TimeoutError, "too slow"):
            await self.context.new_page()
        self.assertEqual(self.context.pages, [self.page])
        with self.assertRaisesRegex(TimeoutError, "too slow"):
            await self.browser.new_page()
        self.assertEqual(self.browser.contexts, [self.context])
        await self.context.cookies()
        self.assertEqual(
            [method for method, _ in self.sent("page.setViewport", "context.cookies")],
            ["context.newPage", "page.close", "browser.newContext", "context.newPage", "page.close", "context.close"],
        )


class ErrorTest(MockTest):
    async def test_errors_keep_kind_and_detail(self):
        kinds = ("Timeout", "ElementNotFound", "ElementNotClickable", "ElementNotReady", "PageUnreachable", "PressInterrupted", "Unheard")
        page = await self.start(page_title=[{"error": [kind, "the reason"]} for kind in kinds])
        for kind in kinds:
            with self.assertRaises(Error) as caught:
                await page.title()
            error = caught.exception
            self.assertEqual((error.kind, error.detail, str(error)), (kind, "the reason", f"page.title: {kind}: the reason"))
            self.assertEqual(error.message, str(error))
            self.assertEqual(isinstance(error, TimeoutError), kind in kinds[:4])

    async def test_a_locator_that_is_ambiguous(self):
        page = await self.start(locator_click=[{"error": ["AmbiguousLocator", 'locator("li") matches 2 elements']}])
        with self.assertRaisesRegex(Error, r'strict mode violation: locator\("li"\) matches 2 elements') as caught:
            await page.locator("li").click()
        self.assertEqual(caught.exception.kind, "AmbiguousLocator")

    async def test_an_expectation_that_fails(self):
        page = await self.start(expect_text=[{"error": ["ExpectationFailed", "expected this, but it was that"]}, {"error": ["AmbiguousLocator", "two"]}])
        with self.assertRaisesRegex(AssertionError, "^expected this, but it was that$"):
            await expect(page.locator("a")).to_have_text("x")
        with self.assertRaisesRegex(Error, "strict mode violation"):
            await expect(page.locator("a")).to_have_text("x")

    async def test_a_picture_of_a_failure(self):
        fails = {"error": ["ElementNotFound", "nothing matches"]}
        steps = {
            "locator_click": [fails], "locator_waitFor": [fails], "locator_textContent": [fails] * 50, "page_evaluate": [fails],
            "expect_visible": [{"error": ["ExpectationFailed", "it is not visible"]}, {"error": ["AmbiguousLocator", "two"]}], "expect_url": [{"error": ["ExpectationFailed", "it is at b"]}],
        }  # fmt: skip
        self.seen = 0
        for is_on in (True, False):
            async with async_playwright() as p:
                options = {"failure_screenshots": True} if is_on else {}
                browser = await p.chromium.launch(loupe_path=self.command(**steps), **options)
                page = await browser.new_page(no_viewport=True)
                css = {"css": "a"}
                for call, kind, reason, locator in (
                    (lambda: page.locator("a").click(), TimeoutError, "nothing matches", css),
                    (lambda: page.wait_for_selector("a"), TimeoutError, "nothing matches", {**css, "first": True}),
                    (lambda: expect(page.locator("a")).to_be_visible(), ExpectationError, "it is not visible", css),
                    (lambda: expect(page.locator("a")).to_be_visible(), Error, "two", css),
                    (lambda: expect(page.locator("a")).not_to_have_text("x", timeout=150), ExpectationError, "not to have text", css),
                    (lambda: expect(page).to_have_url("a"), ExpectationError, "it is at b", None),
                ):
                    self.sent()
                    with self.assertRaises(kind) as caught:
                        await call()
                    self.assertEqual(caught.exception.screenshot, b"\x89PNG" if is_on else None)
                    # Not one for each time that it was tried.
                    asked = [params for method, params in self.sent() if method == "page.failureScreenshot"]
                    self.assertEqual(len(asked), 1 if is_on else 0)
                    for params in asked:
                        self.assertEqual((params["page"], params.get("locator")), ("p1", locator))
                        self.assertIn(reason, params["reason"])
                with self.assertRaises(Error) as caught:
                    await page.evaluate("1")
                self.assertIsNone(caught.exception.screenshot)

    async def test_a_picture_that_cannot_be_had_hides_no_error(self):
        steps = {"locator_click": [{"error": ["WrongElement", "why"]}] * 2, "page_failureScreenshot": [{"error": ["PageCrashed", ""]}, {"exit": 3}]}
        async with async_playwright() as p:
            browser = await p.chromium.launch(loupe_path=self.command(**steps), failure_screenshots=True)
            page = await browser.new_page(no_viewport=True)
            for _ in range(2):
                with self.assertRaisesRegex(Error, "why") as caught:
                    await page.locator("a").click()
                self.assertEqual((caught.exception.kind, caught.exception.screenshot), ("WrongElement", None))
            self.assertEqual(browser._connection.process.wait(10), 3)

    async def test_an_error_without_an_id_is_about_the_oldest_request(self):
        page = await self.start(page_title=[{"null_id": ["ParseError", "nested too deep"]}])
        with self.assertRaisesRegex(Error, "page.title: ParseError: nested too deep"):
            await page.title()
        self.assertEqual(await page.title(), "the title")

    async def test_the_address_is_asked_for_right_behind(self):
        page = await self.start(page_goto=[{"wait_for": 1}], locator_click=[{"wait_for": 1}])
        await page.goto("http://x.test/a")  # Would not return if the client waited.
        self.assertEqual(page.url, "http://x.test/a")
        await page.locator("a").click()
        self.assertEqual([own["method"] for own in self.requests()[self.seen :]], ["page.goto", "page.url", "locator.click", "page.url"])

    async def test_an_address_that_fails_does_not_fail_the_call(self):
        ready = {"result": {"url": "http://x.test/late"}}
        page = await self.start(page_url=[{}, {"error": ["Timeout", ""]}, {"error": ["BrowserRefused", "loading"]}, {"error": ["BrowserRefused", "loading"]}, ready])
        await page.locator("a").click()
        self.assertEqual(page.url, "about:blank")
        await page.locator("a").click()
        self.assertEqual(page.url, "http://x.test/late")

    async def test_events_that_were_lost_are_told(self):
        lost = {"error": ["EventsLost", "a dialog"]}
        page = await self.start(page_url=[{}, lost, lost, {"error": ["RouteFailed", "http://x.test/"]}], locator_click=[{}, {"error": ["Timeout", "hidden"]}])
        with self.assertRaisesRegex(Error, "a dialog") as caught:
            await page.locator("a").click()
        self.assertEqual(caught.exception.kind, "EventsLost")
        with self.assertRaisesRegex(TimeoutError, "hidden"):
            await page.locator("a").click()
        self.sent()
        with self.assertRaisesRegex(Error, "a dialog"):
            await page.title()
        self.assertEqual(self.sent(), [])
        with self.assertRaisesRegex(Error, "RouteFailed"):
            await page.title()
        await page.title()

    async def test_lines_in_pieces_and_long_ones(self):
        long = "\u00fc\u2028" * 400_000
        page = await self.start(page_title=[{"result": {"title": long}}, {"result": {"title": "\u00fc" * 50}, "pieces": True}])
        self.assertEqual(await page.title(), long)
        self.assertEqual(await page.title(), "\u00fc" * 50)

    async def test_both_sides_write_much_at_once(self):
        size = 3_000_000
        page = await self.start(page_evaluate=[{"stderr": "e" * size, "result": {"value": "v" * size}}])
        self.assertEqual(await page.evaluate("(x) => x", "a" * size), "v" * size)
        self.assertEqual(len(self.sent()[0][1]["arg"]), size)

    async def test_the_death_of_the_daemon(self):
        page = await self.start(page_title=[{"exit": 3, "stderr": "out of luck\n"}])
        with self.assertRaisesRegex(Error, "(?s)exit code 3.*out of luck") as caught:
            await page.title()
        self.assertEqual(caught.exception.kind, "DaemonExited")
        with self.assertRaisesRegex(Error, "out of luck"):
            await page.title()
        self.assertEqual((page.is_closed(), self.context.pages, self.browser.contexts), (True, [], []))
        with self.assertRaisesRegex(Error, "out of luck"):
            await self.context.new_page()
        await self.context.close()
        await self.browser.close()

    async def test_no_thread_outlives_the_daemon(self):
        page = await self.start(page_title=[{"exit": 3}])
        with self.assertRaises(Error):
            await page.title()
        until = time.monotonic() + 5
        while any(own.name == "loupe" for own in threading.enumerate()) and time.monotonic() < until:
            await asyncio.sleep(0.01)
        self.assertEqual([own for own in threading.enumerate() if own.name == "loupe"], [])

    async def test_programs_that_are_not_loupe(self):
        async with async_playwright() as p:
            for command, message in (
                ([sys.executable, "-c", "print('Hello')"], "does not speak the protocol.*Hello"),
                ([sys.executable, "-c", "import sys; sys.exit('no such option')"], "(?s)exit code 1.*no such option"),
                (["no-such-program-here"], "did not start: no-such-program-here"),
            ):
                with self.assertRaisesRegex(Error, message):
                    await p.chromium.launch(loupe_path=command)
            old = {name: os.environ.pop(name, None) for name in ("LOUPE_BIN", "PATH")}
            try:
                os.environ["PATH"] = str(self.folder)
                with self.assertRaisesRegex(Error, "there is no loupe: .*LOUPE_BIN"):
                    await p.chromium.launch()
                os.environ["LOUPE_BIN"] = str(self.folder / "not-here")
                with self.assertRaisesRegex(Error, "not-here"):
                    await p.chromium.launch()
            finally:
                for name, value in old.items():
                    os.environ.pop(name, None)
                    if value is not None:
                        os.environ[name] = value

    async def test_a_daemon_that_does_not_answer_is_ended(self):
        silent = [sys.executable, "-c", "import time; time.sleep(60)"]
        started, real = [], subprocess.Popen

        def popen(*args, **options):
            started.append(real(*args, **options))
            return started[-1]

        with mock.patch.object(subprocess, "Popen", popen):
            async with async_playwright() as p:
                for command, method in ((silent, "initialize"), (self.command(browser_launch=[{"sleep": 60}]), "browser.launch")):
                    begin = time.monotonic()
                    with self.assertRaisesRegex(TimeoutError, method + ": loupe does not answer"):
                        await p.chromium.launch(loupe_path=command, timeout=100)
                    self.assertLess(time.monotonic() - begin, 20)
                self.assertEqual(p._browsers, [])
        self.assertEqual([own.poll() is None for own in started], [False, False])

    async def test_ctrl_c_is_not_for_the_daemon_on_windows(self):
        with mock.patch.object(subprocess, "Popen", wraps=subprocess.Popen) as popen:
            await self.start()
        flags = subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP if sys.platform == "win32" else 0
        self.assertEqual(popen.call_args[1]["creationflags"], flags)

    async def test_a_browser_that_does_not_start_leaves_no_daemon(self):
        async with async_playwright() as p:
            with self.assertRaisesRegex(Error, "BrowserNotFound"):
                await p.chromium.launch(loupe_path=self.command(browser_launch=[{"error": ["BrowserNotFound", ""]}]))
            self.assertEqual([own["method"] for own in self.requests()], ["initialize", "browser.launch", "shutdown"])
            self.assertEqual(p._browsers, [])


ASKED = {"url": "http://x.test/api", "method": "POST", "headers": [{"name": "X-A", "value": "1"}, {"name": "x-a", "value": "2"}], "postData": "a=1", "resourceType": "XHR"}


class RouteTest(MockTest):
    def decisions(self):
        return [own["params"]["decision"] for own in self.requests() if own.get("method") == "route.decide"]

    async def test_decisions(self):
        path = self.folder / "a.json"
        path.write_bytes(b"\xff")
        json_type = {"contentType": "application/json"}
        header = [{"name": "X", "value": "y"}]
        cases = [
            (lambda route: route.fulfill(), {"fulfill": {}}),
            (lambda route: route.fulfill(status=404, headers={"X": "y"}, content_type="text/plain", body="hi"), {"fulfill": {"status": 404, "headers": header, "contentType": "text/plain", "body": "hi"}}),
            (lambda route: route.fulfill(body=b"\xff"), {"fulfill": {"bodyBase64": "/w=="}}),
            (lambda route: route.fulfill(json=[1]), {"fulfill": {"body": "[1]", **json_type}}),
            (lambda route: route.fulfill(json=0, headers={"content-type": "x/y"}), {"fulfill": {"body": "0", "headers": [{"name": "content-type", "value": "x/y"}]}}),
            (lambda route: route.fulfill(path=path), {"fulfill": {"bodyBase64": "/w==", **json_type}}),
            (lambda route: route.continue_(), {"continue": {}}),
            (lambda route: route.continue_(url="http://y.test/", method="PUT", headers={"X": "y"}, post_data="b"), {"continue": {"url": "http://y.test/", "method": "PUT", "headers": header, "postData": "b"}}),
            (lambda route: route.continue_(post_data=b"\xff", headers={}), {"continue": {"postDataBase64": "/w==", "headers": []}}),
            (lambda route: route.continue_(post_data={"a": 1}), {"continue": {"postData": '{"a": 1}'}}),
            (lambda route: route.abort(), {"abort": "Failed"}),
            (lambda route: route.abort("blockedbyclient"), {"abort": "BlockedByClient"}),
        ]
        page = await self.start(page_goto=[{"routes": [ASKED] * len(cases)}])
        left = [handler for handler, _ in cases]
        requests = []

        async def handler(route, request):
            requests.append(request)
            self.assertIs(route.request, request)
            await left.pop(0)(route)

        await page.route("**", handler)
        self.assertEqual(self.sent(), [("page.route", {"page": "p1", "pattern": "**", "callback": True, "timeoutMs": 30000})])
        await page.goto("http://x.test/")
        self.assertEqual(self.decisions(), [decision for _, decision in cases])
        own = requests[0]
        self.assertEqual((own.url, own.method, own.headers, own.post_data, own.post_data_buffer, own.resource_type), ("http://x.test/api", "POST", {"x-a": "1, 2"}, "a=1", b"a=1", "xhr"))
        await page.unroute("**")
        self.assertEqual(self.sent("page.goto", "route.decide"), [("page.unroute", {"page": "p1", "pattern": "**"})])

    async def test_shapes_of_handlers(self):
        page = await self.start(page_goto=[{"routes": [{}]}] * 5)

        class Handler:
            def one(self, route):
                return route.abort()

            def __call__(self, route, request):
                return route.fulfill(body=request.method)

        given = []

        def with_default(route, extra="kept"):
            given.append(extra)
            return route.abort()

        async def with_request(route, request=None):
            await route.fulfill(body=request.method)

        for handler in (Handler().one, Handler(), with_default, with_request, lambda *all: all[0].fulfill(body=all[1].method)):
            await page.route("**", handler)
            await page.goto("http://x.test/")
        fulfilled = {"fulfill": {"body": "GET"}}
        self.assertEqual(self.decisions(), [{"abort": "Failed"}, fulfilled, {"abort": "Failed"}, fulfilled, fulfilled])
        self.assertEqual(given, ["kept"])
        with self.assertRaisesRegex(Error, "one of several handlers"):
            await page.unroute("**", with_default)

    async def test_an_undecided_handler_cannot_use_the_browser(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        caught = []

        async def handler(route):
            for call in (page.title, page.close, self.context.cookies, self.browser.close, page.locator("a").count):
                started = time.monotonic()
                with self.assertRaisesRegex(Error, "before it has called fulfill") as error:
                    await call()
                caught.append(error.exception.kind)
                self.assertLess(time.monotonic() - started, 1)
            self.assertEqual(page.url, "about:blank")
            await route.fulfill(body="x")

        await page.route("**", handler)
        await page.goto("http://x.test/")
        self.assertEqual(caught, ["RouteUndecided"] * 5)
        self.assertEqual(self.decisions(), [{"fulfill": {"body": "x"}}])
        self.assertEqual(page.url, "http://x.test/")

    async def test_a_handler_can_use_the_browser_once_it_has_decided(self):
        page = await self.start(page_goto=[{"routes": [{}, {}]}])
        titles = []

        async def handler(route):
            await route.continue_()
            titles.append(await page.title())

        await page.route("**", handler)
        await page.goto("http://x.test/")
        for _ in range(100):
            if len(titles) == 2:
                break
            await page.evaluate("1")
        self.assertEqual(titles, ["the title"] * 2)

    async def test_a_handler_that_fails(self):
        page = await self.start(page_goto=[{"routes": [{}]}, {"routes": [{}], "error": ["PageUnreachable", "net::ERR_FAILED"]}, {}])

        async def handler(route):
            raise AssertionError("this request is wrong")

        await page.route("**", handler)
        with self.assertRaisesRegex(AssertionError, "this request is wrong"):
            await page.goto("http://x.test/")
        with self.assertRaisesRegex(AssertionError, "this request is wrong") as caught:
            await page.goto("http://x.test/")
        self.assertRegex(str(caught.exception.__cause__), "ERR_FAILED")
        self.assertEqual(self.decisions(), [{"abort": "Failed"}] * 2)
        await page.goto("http://x.test/")

    async def test_a_handler_without_a_decision(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        await page.route("**", lambda route: None)
        with self.assertRaisesRegex(Error, "returned without fulfill, continue_ or abort for http://x.test/"):
            await page.goto("http://x.test/")
        self.assertEqual(self.decisions(), [{"abort": "Failed"}])

    async def test_a_second_decision(self):
        page = await self.start(page_goto=[{"routes": [{}]}])

        async def handler(route):
            await route.continue_()
            await route.abort()

        await page.route("**", handler)
        with self.assertRaisesRegex(Error, "already handled"):
            await page.goto("http://x.test/")
            await page.title()
        self.assertEqual(self.decisions(), [{"continue": {}}])

    async def test_a_page_that_could_not_be_closed_goes_on(self):
        page = await self.start(page_close=[{"error": ["Timeout", "busy"]}], context_close=[{"error": ["Timeout", "busy"]}], page_goto=[{"routes": [{}]}] * 2)
        await page.route("**", lambda route: route.fulfill())
        for own in (page, page.context):
            with self.assertRaisesRegex(TimeoutError, "busy"):
                await own.close()
            self.assertFalse(page.is_closed())
            await page.goto("http://x.test/")
        self.assertEqual(self.decisions(), [{"fulfill": {}}] * 2)
        for own in (page, page.context):
            await own.close()
            await own.close()
        self.assertEqual((page.is_closed(), self.browser.contexts), (True, []))
        self.assertEqual([method for method, _ in self.sent() if method.endswith(".close")], ["page.close", "context.close"] * 2)

    async def test_a_decision_that_is_wrong_can_be_made_again(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        errors = []

        async def handler(route):
            for call in (lambda: route.fulfill(status=99), lambda: route.fulfill(body="a", json=1), lambda: route.abort("nonsense"), lambda: route.fulfill(response=1)):
                with self.assertRaises(Error) as caught:
                    await call()
                errors.append(caught.exception.kind)
            await route.fulfill(status=200)

        await page.route("**", handler)
        await page.goto("http://x.test/")
        self.assertEqual(errors, ["InvalidParams", "InvalidArgument", "InvalidArgument", "Unsupported"])
        self.assertEqual(self.decisions(), [{"fulfill": {"status": 99}}, {"fulfill": {"status": 200}}])

    async def test_an_answer_that_is_too_large(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        await page.route("**", lambda route: route.fulfill(body=b"x" * 4_000_000))
        with self.assertRaisesRegex(Error, "route.decide: the request is longer than 4194304 bytes"):
            await page.goto("http://x.test/")
        self.assertEqual(self.decisions(), [{"abort": "Failed"}])
        await page.title()

    async def test_a_decision_that_comes_too_late(self):
        page = await self.start(page_goto=[{"routes": [{}], "failed": "Timeout"}])
        await page.route("**", lambda route: route.continue_())
        with self.assertRaisesRegex(Error, "http://x.test/ was aborted, because its route had no decision: Timeout"):
            await page.goto("http://x.test/")
            await page.title()
        await page.title()
        await page.title()

    async def test_a_request_without_a_handler_goes_on(self):
        page = await self.start(page_goto=[{"routes": [{"pattern": "**/other"}]}])
        await page.goto("http://x.test/")
        self.assertEqual(self.decisions(), [{"continue": {}}])

    async def test_a_failure_is_not_lost_when_the_browser_is_closed(self):
        async with async_playwright() as p:
            browser = await p.chromium.launch(loupe_path=self.command(page_title=[{"routes": [{}], "failed": "Timeout"}]))
            page = await browser.new_page()
            with self.assertRaises(Error):
                await page.title()
            browser._connection.failures.append(("p1", ValueError("left over")))
            with self.assertRaisesRegex(ValueError, "left over"):
                await browser.close()
            self.assertEqual(browser._connection.process.poll(), 0)

    async def test_the_first_error_is_the_one_that_is_told(self):
        with self.assertRaisesRegex(ZeroDivisionError, "mine"):
            async with async_playwright() as p:
                browser = await p.chromium.launch(loupe_path=self.command())
                browser._connection.failures.append(("p1", ValueError("left over")))
                raise ZeroDivisionError("mine")

    async def test_addresses_are_joined_with_the_base(self):
        await self.start()
        context = await self.browser.new_context(base_url="http://x.test/app/")
        page = await context.new_page()
        self.sent()
        await page.goto("a?b")
        await page.wait_for_url("/c")
        await expect(page).to_have_url("d/*")
        await page.route("/api/**", print)
        await page.route("**/e", print)
        await expect(page).not_to_have_url("/zzz")
        self.assertEqual(
            [params.get("url") or params["pattern"] for _, params in self.sent("page.waitForFunction")],
            ["http://x.test/app/a?b", "http://x.test/c", "http://x.test/app/d/*", "http://x.test/api/**", "**/e"],
        )
