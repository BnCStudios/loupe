"""Against the real loupe and a headless Chromium. Run by test_browser.py, see both.py."""

import asyncio  # noqa: F401
import json
import os
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from both import flags, run
from fixture_server import serve

from loupe.async_api import Error, TimeoutError, async_playwright, expect



@unittest.skipUnless(flags.loupe_bin, "--loupe-bin does not name a loupe")
class BrowserTest(unittest.TestCase):
    """All tests share a browser, and those that end one start their own."""

    @classmethod
    def setUpClass(cls):
        cls.server, cls.base = serve()
        cls.addClassCleanup(cls.server.stop)
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.folder = Path(folder.name)
        cls.profiles = cls.folder / "profiles"  # Made below, in the place for temporary files.
        cls.profiles.mkdir()
        old = {name: os.environ.get(name) for name in ("TMPDIR", "TEMP", "TMP")}
        cls.addClassCleanup(lambda: [os.environ.pop(name) if value is None else os.environ.update({name: value}) for name, value in old.items()])
        os.environ.update({name: str(cls.profiles) for name in old})
        cls.playwright = run(async_playwright().start())
        cls.addClassCleanup(lambda: run(cls.playwright.stop()))
        cls.browser = run(cls.launch(cls.playwright))

    def setUp(self):
        self.server.requests.clear()

    @staticmethod
    async def launch(p, **options):
        return await p.chromium.launch(loupe_path=flags.loupe_bin, chromium_sandbox=False if flags.no_sandbox else None, **options)

    async def start(self, path="/", **options):
        """A page at a path of the server."""
        self.context = await self.browser.new_context(base_url=self.base, **options)
        self.addCleanup(lambda: run(self.context.close()))
        self.context.set_default_timeout(10_000)
        self.page = await self.context.new_page()
        await self.page.goto(path)
        return self.page

    def running(self, marker):
        """Processes with this in their arguments."""
        if os.name == "nt":
            return []  # There, the profile could not be removed while one of them runs.
        lines = subprocess.run(["ps", "-A", "-o", "args="], stdout=subprocess.PIPE).stdout.decode("utf-8", "replace").splitlines()
        return [line for line in lines if marker in line and not line.startswith("ps ")]

    async def test_nothing_is_left_behind(self):
        before = set(self.profiles.iterdir())
        marker = f"--loupe-client-test={os.getpid()}-{time.monotonic_ns()}"
        async with async_playwright() as p:
            first = await self.launch(p, args=[marker])
            second = await self.launch(p, args=[marker])
            await first.new_page()
            await second.new_page()
            if os.name != "nt":
                self.assertGreater(len(self.running(marker)), 1)
            self.assertGreaterEqual(len(set(self.profiles.iterdir()) - before), 2)
            await first.close()
            self.assertEqual(first._connection.process.poll(), 0)
            self.assertIsNone(second._connection.process.poll())
        self.assertEqual(second._connection.process.poll(), 0)
        self.assertEqual(set(self.profiles.iterdir()) - before, set())
        self.assertEqual(self.running(marker), [])

    async def test_an_error_comes_with_a_picture(self):
        async with async_playwright() as p:
            browser = await self.launch(p, failure_screenshots=True)
            page = await browser.new_page(base_url=self.base, viewport={"width": 600, "height": 500})
            await page.goto("/")
            plain = await page.screenshot()
            with self.assertRaises(TimeoutError) as caught:
                await page.locator("#none").click(timeout=200)
            # The same size, and not the same picture.
            self.assertEqual(caught.exception.screenshot[:24], plain[:24])
            self.assertNotEqual(caught.exception.screenshot, plain)

    async def test_a_browser_that_does_not_exist(self):
        async with async_playwright() as p:
            with self.assertRaisesRegex(Error, "BrowserNotFound") as caught:
                await p.chromium.launch(loupe_path=flags.loupe_bin, executable_path=self.folder / "no-chrome", timeout=5000)
            self.assertEqual(caught.exception.kind, "BrowserNotFound")

    async def test_a_browser_that_already_runs(self):
        page = await self.start()
        ports = list(self.profiles.glob("**/DevToolsActivePort"))
        self.assertEqual(len(ports), 1, ports)
        port, path = ports[0].read_text("utf-8").split()
        other = await self.playwright.chromium.connect_over_cdp(f"ws://127.0.0.1:{port}{path}", loupe_path=flags.loupe_bin, timeout=5000)
        self.assertEqual(len(other.contexts), 1)
        its = await other.contexts[0].new_page()
        self.assertNotEqual(await its.evaluate("[innerWidth, innerHeight]"), [1280, 720])
        await its.goto(self.base)
        self.assertEqual(await its.title(), "Fixture")
        await other.close()
        self.assertEqual(await page.title(), "Fixture")

    async def test_going_places(self):
        page = await self.start()
        self.assertEqual((page.url, await page.title()), (self.base + "/", "Fixture"))
        self.assertTrue((await page.content()).startswith("<!DOCTYPE html"))
        await page.goto("/other?a=1", wait_until="domcontentloaded", timeout=0)
        self.assertEqual(page.url, self.base + "/other?a=1")
        await page.goto("/")
        await page.get_by_role("link", name="Other").click()
        await page.wait_for_url("/other")
        self.assertEqual(page.url, self.base + "/other")
        await page.wait_for_url(re.compile("/oth"))
        await page.wait_for_url(lambda url: url.endswith("other"))
        with self.assertRaises(TimeoutError):
            await page.wait_for_url("**/nowhere", timeout=100)
        with self.assertRaises(TimeoutError):
            await page.wait_for_url(re.compile("nowhere"), timeout=100)
        await expect(page).to_have_url("**/other")
        await expect(page).to_have_url(re.compile("other$"))
        await expect(page).not_to_have_url("**/nowhere")
        with self.assertRaisesRegex(AssertionError, "/other"):
            await expect(page).to_have_url("**/nowhere", timeout=100)
        with self.assertRaisesRegex(AssertionError, "not to be at"):
            await expect(page).not_to_have_url("**/other", timeout=100)
        with self.assertRaisesRegex(TimeoutError, "Timeout"):
            await page.goto("/never", timeout=300)
        with self.assertRaises(Error) as caught:
            await page.goto("http://127.0.0.1:1/")
        self.assertEqual(caught.exception.kind, "PageUnreachable")

    async def test_waiting_for_an_address_and_its_page(self):
        page = await self.start()
        for url in ("/slow", re.compile("/slow$")):
            await page.goto("/")
            await page.evaluate("() => { setTimeout(() => { location.href = '/slow' }, 50) }")
            await page.wait_for_url(url)
            self.assertEqual((page.url, await page.evaluate("document.readyState")), (self.base + "/slow", "complete"))
        await page.goto("/")
        await page.evaluate("() => { setTimeout(() => { location.href = '/endless' }, 50) }")
        await page.wait_for_url("/endless", wait_until="domcontentloaded")
        self.assertEqual(await page.evaluate("document.readyState"), "interactive")
        with self.assertRaisesRegex(TimeoutError, "/endless was not loaded in time"):
            await page.wait_for_url("/endless", timeout=300)

    async def test_scripts(self):
        page = await self.start()
        value = {"a": [1, 2.5, None, True], "b": "\u00fc\u2028'\"</script>"}
        self.assertEqual(await page.evaluate("(x) => x", value), value)
        self.assertEqual(await page.evaluate("async ({ a }) => a.length", value), 4)
        self.assertEqual(await page.evaluate("function f(x) { return x + 1 }", 1), 2)
        self.assertEqual(await page.evaluate("1 + 1"), 2)
        self.assertEqual(await page.evaluate("(() => 5)()"), 5)
        self.assertIsNone(await page.evaluate("undefined"))
        with self.assertRaisesRegex(Error, "out of cheese") as caught:
            await page.evaluate("() => { throw new Error('out of cheese') }")
        self.assertEqual(caught.exception.kind, "ScriptFailed")
        await page.evaluate("() => { setTimeout(() => { window.isLate = 7 }, 200) }")
        await page.wait_for_function("window.isLate")
        await page.wait_for_function("(x) => window.isLate === x", arg=7)
        with self.assertRaises(TimeoutError):
            await page.wait_for_function("() => false", timeout=100)
        await page.evaluate("history.pushState(null, '', '/pushed')")
        self.assertEqual(page.url, self.base + "/pushed")
        await page.goto("/csp")
        self.assertEqual(await page.evaluate("(x) => x + document.title", "a "), "a CSP")

    async def test_the_viewport_and_pictures(self):
        page = await self.start()
        size = "[innerWidth, innerHeight]"
        self.assertEqual(await page.evaluate(size), [1280, 720])
        await page.set_viewport_size({"width": 400, "height": 300})
        self.assertEqual(await page.evaluate(size), [400, 300])
        data = await page.screenshot(path=self.folder / "new" / "a.png", timeout=5000)
        self.assertEqual((data[:8], int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")), (b"\x89PNG\r\n\x1a\n", 400, 300))
        self.assertEqual((self.folder / "new" / "a.png").read_bytes(), data)
        async with await self.browser.new_page(viewport={"width": 320, "height": 200}) as other:
            self.assertEqual(await other.evaluate(size), [320, 200])
        async with await self.browser.new_page(no_viewport=True) as other:
            self.assertNotEqual(await other.evaluate(size), [1280, 720])

    async def test_locators(self):
        page = await self.start()
        items = page.locator("li")
        self.assertEqual(await items.count(), 3)
        self.assertEqual([await own.text_content() for own in (items.first, items.nth(1), items.last)], ["one", "two", "three"])
        for call in (lambda: items.click(), lambda: items.text_content(), lambda: expect(items).to_have_text("one"), lambda: page.click("li", strict=True)):
            with self.assertRaisesRegex(Error, "strict mode violation.*3 elements") as caught:
                await call()
            self.assertEqual(caught.exception.kind, "AmbiguousLocator")
        self.assertEqual(await page.text_content("li"), "one")
        self.assertEqual(await page.locator("text=tw").text_content(), "two")
        self.assertEqual(await page.locator("text='tw'").count(), 0)
        self.assertEqual(await page.get_by_text("TWO").count(), 1)
        self.assertEqual(await page.get_by_text("TWO", exact=True).count(), 0)
        self.assertEqual(await page.get_by_test_id("greeting").text_content(), "  Hello\n   there ")
        self.assertEqual(await page.get_by_role("button", name="press").count(), 1)
        self.assertEqual(await page.get_by_role("button", name="press", exact=True).count(), 0)
        with self.assertRaises(Error) as caught:
            await page.locator("li[").count()
        self.assertEqual(caught.exception.kind, "InvalidSelector")

    async def test_actions(self):
        page = await self.start()
        name = page.get_by_label("Name")
        await name.fill("Ada")
        await name.press("End")
        await name.press("!")
        self.assertEqual(await name.input_value(), "Ada!")
        await name.press("Enter")
        await expect(page.locator("#log")).to_have_text("Enter")
        agree = page.get_by_role("checkbox")
        is_checked = "document.querySelector('[type=checkbox]').checked"
        await agree.check()
        await agree.check()
        self.assertIs(await page.evaluate(is_checked), True)
        await agree.uncheck()
        self.assertIs(await page.evaluate(is_checked), False)
        await page.get_by_label("Pick").select_option("b")
        self.assertEqual(await page.get_by_label("Pick").input_value(), "b")
        await page.get_by_label("Pick").select_option(label="Third")
        self.assertEqual(await page.get_by_label("Pick").input_value(), "c")
        with self.assertRaises(Error) as caught:
            await page.get_by_label("Pick").select_option("nothing", timeout=100)
        self.assertEqual(caught.exception.kind, "OptionNotFound")
        await page.get_by_role("button", name="Press").click()
        await expect(page.locator("#log")).to_have_text("clicked")

    async def test_actions_by_selector(self):
        page = await self.start()
        await page.fill("#name", "Bob")
        await page.press("#name", "End")
        self.assertEqual(await page.input_value("#name"), "Bob")
        await page.check("[type=checkbox]")
        self.assertIs(await page.evaluate("document.querySelector('[type=checkbox]').checked"), True)
        await page.uncheck("[type=checkbox]")
        self.assertIs(await page.evaluate("document.querySelector('[type=checkbox]').checked"), False)
        await page.select_option("select", ["b"])
        self.assertEqual(await page.input_value("select"), "b")
        await page.click("button")
        self.assertEqual(await page.text_content("#log"), "clicked")
        self.assertIs(await page.is_visible("#log"), True)
        self.assertIs(await page.is_visible("#hidden"), False)
        self.assertIs(await page.is_visible("#nowhere"), False)

    async def test_actions_wait(self):
        page = await self.start()
        await page.evaluate("later(300)")
        await page.locator("#late").click()  # It is added, and enabled still later.
        self.assertEqual(await page.text_content("#log"), "late")
        with self.assertRaises(TimeoutError) as caught:
            await page.locator("#disabled").click(timeout=200)
        self.assertEqual(caught.exception.kind, "ElementNotClickable")
        with self.assertRaises(TimeoutError) as caught:
            await page.locator("#nowhere").fill("x", timeout=200)
        self.assertEqual(caught.exception.kind, "ElementNotFound")

    async def test_waiting_for_elements(self):
        page = await self.start()
        await page.evaluate("later(200)")
        late = await page.wait_for_selector("#late")
        self.assertEqual(await late.text_content(), "Late")
        self.assertIsNone(await page.wait_for_selector("#hidden", state="hidden"))
        await page.locator("#hidden").wait_for(state="attached")
        await page.evaluate("() => { setTimeout(() => document.querySelector('#late').remove(), 200) }")
        await page.locator("#late").wait_for(state="detached")
        self.assertEqual(await page.locator("#late").count(), 0)
        with self.assertRaises(TimeoutError):
            await page.wait_for_selector("#late", timeout=100)

    async def test_expectations_that_hold_later(self):
        page = await self.start()
        log, name = page.locator("#log"), page.locator("#name")

        before = """() => {
            history.replaceState(null, '', '/');
            const [log, name, hidden] = ['#log', '#name', '#hidden'].map((own) => document.querySelector(own));
            log.textContent = name.value = 'old';
            log.hidden = false;
            hidden.hidden = true;
        }"""

        async def change(script):
            await page.evaluate("(script) => { setTimeout(() => { " + script + " }, 150) }", script)

        text, value = "document.querySelector('#log').textContent = 'new  text'", "document.querySelector('#name').value = 'new'"
        for script, call in (
            (text, lambda: expect(log).to_have_text("new text")),
            (text, lambda: expect(log).to_contain_text("text")),
            (text, lambda: expect(log).to_have_text(re.compile("^new"))),
            (text, lambda: expect(log).not_to_have_text("old")),
            (text, lambda: expect(log).not_to_contain_text("ol")),
            (value, lambda: expect(name).to_have_value("new")),
            (value, lambda: expect(name).to_have_value(re.compile("ew$"))),
            (value, lambda: expect(name).not_to_have_value("old")),
            ("document.querySelector('#log').hidden = true", lambda: expect(log).to_be_hidden()),
            ("document.querySelector('#log').hidden = true", lambda: expect(log).not_to_be_visible()),
            ("document.querySelector('#hidden').hidden = false", lambda: expect(page.locator("#hidden")).to_be_visible()),
            ("document.querySelector('#hidden').hidden = false", lambda: expect(page.locator("#hidden")).not_to_be_hidden()),
            ("history.pushState(null, '', '/pushed')", lambda: expect(page).to_have_url("/pushed")),
            ("history.pushState(null, '', '/pushed')", lambda: expect(page).not_to_have_url("/")),
        ):
            with self.subTest(script=script):
                await page.evaluate(before)
                started = time.monotonic()
                await change(script)
                await call()
                self.assertGreater(time.monotonic() - started, 0.14)

    async def test_expectations_that_fail(self):
        page = await self.start()
        greeting, name = page.get_by_test_id("greeting"), page.locator("#name")
        await name.fill("Ada")
        nowhere = page.locator("#nowhere")
        for call, message in (
            (lambda: expect(greeting).to_have_text("Hello", timeout=100), "Hello there"),
            (lambda: expect(greeting).to_contain_text("hello", timeout=100), "Hello there"),
            (lambda: expect(greeting).to_have_text(re.compile("^Hello"), timeout=100), "Hello"),
            (lambda: expect(greeting).not_to_have_text("Hello there", timeout=100), "not to have text"),
            (lambda: expect(greeting).not_to_contain_text("Hello th", timeout=100), "not to contain text"),
            (lambda: expect(greeting).not_to_contain_text(re.compile("Hel+o"), timeout=100), "not to contain text"),
            (lambda: expect(name).to_have_value("Bob", timeout=100), "Ada"),
            (lambda: expect(name).not_to_have_value("Ada", timeout=100), "not to have value 'Ada'"),
            (lambda: expect(name).to_be_hidden(timeout=100), "hidden"),
            (lambda: expect(name).not_to_be_visible(timeout=100), "hidden"),
            (lambda: expect(page.locator("#hidden")).to_be_visible(timeout=100), "visible"),
            (lambda: expect(nowhere).to_be_visible(timeout=100), "nowhere"),
            (lambda: expect(nowhere).not_to_have_text("x", timeout=100), "nowhere"),
        ):
            with self.assertRaisesRegex(AssertionError, message):
                await call()

    async def test_routes(self):
        page = await self.start()
        ask = """(path) => fetch(path, { method: 'POST', body: 'a=1' })
            .then((r) => r.text().then((text) => [r.status, r.headers.get('x-own'), text]), () => 'failed')"""
        seen = []

        async def fulfill(route, request):
            seen.append((request.url, request.method, request.post_data, request.resource_type, "user-agent" in request.headers))
            await route.fulfill(status=201, headers={"X-Own": "yes"}, json={"a": "\u00fc"})

        async def change(route):
            await route.continue_(url=self.base + "/echo", method="PUT", headers={"x-new": "1"}, post_data="changed")

        await page.route("/api/**", fulfill)
        self.assertEqual(await page.evaluate(ask, "/api/a"), [201, "yes", '{"a": "\\u00fc"}'])
        self.assertEqual(seen, [(self.base + "/api/a", "POST", "a=1", "xhr", True)])
        await page.route("/api/b", lambda route: route.abort())
        self.assertEqual(await page.evaluate(ask, "/api/b"), "failed")
        self.assertEqual((await page.evaluate(ask, "/api/a"))[0], 201)
        await page.route("/api/c", change)
        status, _, text = await page.evaluate(ask, "/api/c")
        self.assertEqual((status, json.loads(text)), (200, {"method": "PUT", "path": "/echo", "body": "changed", "x-new": "1"}))
        self.assertNotIn("/api/a", self.server.requests)
        await page.unroute("/api/**")
        await page.unroute("/api/b")
        self.assertEqual((await page.evaluate(ask, "/api/b"))[0], 404)
        path = self.folder / "own.html"
        path.write_text("<title>Own</title>", "utf-8")
        await page.route("**/own", lambda route: route.fulfill(path=path))
        await page.goto("/own")
        self.assertEqual((page.url, await page.title()), (self.base + "/own", "Own"))

    async def test_a_handler_and_the_browser(self):
        page = await self.start()
        caught = []

        async def handler(route):
            started = time.monotonic()
            with self.assertRaisesRegex(Error, "before it has called") as error:
                await page.title()
            caught.append((error.exception.kind, time.monotonic() - started < 1, page.url))
            await route.fulfill(content_type="text/html", body="<title>Mine</title>")

        await page.route("**/mine", handler)
        await page.goto("/mine")
        self.assertEqual(caught, [("RouteUndecided", True, self.base + "/")])
        self.assertEqual(await page.title(), "Mine")

        asked = []

        def broken(route):
            asked.append(route)
            # Chrome loads the page of a failed navigation again by itself, after a second.
            if len(asked) > 1:
                return route.abort()
            raise KeyError("my mistake")

        await page.route("**/other", broken)
        with self.assertRaisesRegex(KeyError, "my mistake"):
            await page.goto("/other")
        await page.unroute("**/other")
        await page.goto("/other")
        self.assertEqual(await page.title(), "Other")

    async def test_cookies_and_storage(self):
        page = await self.start()
        context = self.context
        await context.add_cookies(
            [{"name": "a", "value": "1", "url": self.base + "/"}, {"name": "b", "value": "2", "domain": "127.0.0.1", "path": "/", "httpOnly": True, "sameSite": "Lax", "expires": time.time() + 1000}]
        )
        cookies = {own["name"]: own for own in await context.cookies()}
        self.assertEqual((cookies["a"]["value"], cookies["a"]["expires"], cookies["b"]["httpOnly"], cookies["b"]["sameSite"]), ("1", -1, True, "Lax"))
        await page.evaluate("localStorage.setItem('k', '\u00fc')")
        path = self.folder / "state.json"
        state = await context.storage_state(path=path)
        self.assertEqual(state["origins"], [{"origin": self.base, "localStorage": [{"name": "k", "value": "\u00fc"}]}])
        for given in (state, path):
            async with await self.browser.new_context(storage_state=given) as other:
                its = await other.new_page()
                await its.goto(self.base)
                self.assertEqual(await its.evaluate("[document.cookie, localStorage.getItem('k')]"), ["a=1", "\u00fc"])
                self.assertEqual({own["name"]: own for own in await other.cookies()}, cookies)
        # Also of origins that no page shows any more, or none has shown yet.
        await page.goto("about:blank")
        self.assertEqual((await context.storage_state())["origins"], state["origins"])
        async with await self.browser.new_context(storage_state=state) as other:
            self.assertEqual((await other.storage_state())["origins"], state["origins"])
        await context.clear_cookies()
        self.assertEqual(await context.cookies(), [])
        with self.assertRaises(Error) as caught:
            await context.add_cookies([{"name": "a", "value": "1"}])
        self.assertEqual(caught.exception.kind, "InvalidCookie")

    async def test_pages_and_contexts_end(self):
        async with async_playwright() as p:
            browser = await self.launch(p)
            context = await browser.new_context()
            page = await context.new_page()
            self.assertEqual((context.pages, browser.contexts), ([page], [context]))
            other = await browser.new_page()
            self.assertIsNot(other.context, context)
            await other.close()
            self.assertEqual(browser.contexts, [context])
            second = await context.new_page()
            await page.close()
            self.assertEqual((page.is_closed(), second.is_closed(), context.pages), (True, False, [second]))
            await context.close()
            self.assertTrue(second.is_closed())
            await browser.close()
            with self.assertRaisesRegex(Error, "closed"):
                await browser.new_page()
