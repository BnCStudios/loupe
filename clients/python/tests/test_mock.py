"""The client without a browser. Runs anywhere: python -m unittest discover -s tests -p "test_mock.py"."""

import asyncio
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import both

both.load("mock_suite.py", globals())

from loupe import _protocol as protocol  # noqa: E402
from loupe import sync_api  # noqa: E402

MOCK = str(both.HERE / "mock_loupe.py")


class OnlyAsyncTest(unittest.IsolatedAsyncioTestCase):
    async def start(self, **steps):
        from loupe.async_api import async_playwright

        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.log = os.path.join(folder.name, "log")
        playwright = await async_playwright().start()
        self.addAsyncCleanup(playwright.stop)
        script = json.dumps({name.replace("_", ".", 1): own for name, own in steps.items()})
        self.browser = await playwright.chromium.launch(loupe_path=[sys.executable, MOCK, self.log, script])
        return await self.browser.new_page()

    async def test_many_calls_at_once(self):
        page = await self.start(page_title=[{"result": {"title": str(n)}} for n in range(300)])
        titles = await asyncio.gather(*(page.title() for _ in range(300)))
        self.assertEqual(titles, [str(n) for n in range(300)])

    async def test_a_decision_does_not_wait_behind_many_requests(self):
        page = await self.start(page_goto=[{"routes": [{}]}])

        async def handler(route):
            await asyncio.sleep(0.5)  # Until all the others have been asked for.
            await route.fulfill(body="x")

        await page.route("**", handler)
        results = await asyncio.gather(page.goto("http://x.test/"), *(page.title() for _ in range(150)))
        self.assertEqual(results, [None] + ["the title"] * 150)
        with open(self.log, encoding="utf-8") as file:
            methods = [json.loads(line)["method"] for line in file]
        before = methods[methods.index("page.goto") : methods.index("route.decide")]
        self.assertEqual(len(before), 64)
        self.assertEqual(methods.count("page.title"), 150)

    async def test_what_is_held_back_fails_when_the_browser_is_closed(self):
        page = await self.start(page_title=[{"sleep": 2}])
        calls = asyncio.gather(*(page.title() for _ in range(150)), return_exceptions=True)
        await asyncio.sleep(0.1)
        await asyncio.wait_for(self.browser.close(), 10)
        results = await asyncio.wait_for(calls, 1)
        self.assertEqual(results[:32], ["the title"] * 32)
        self.assertEqual([getattr(own, "kind", own) for own in results[32:]], ["ConnectionClosed"] * 118)
        self.assertRegex(str(results[-1]), "page.title: the browser has been closed")
        self.assertEqual(self.browser._connection.process.poll(), 0)

    async def test_a_call_that_is_canceled_harms_no_other(self):
        page = await self.start(page_title=[{"sleep": 0.5, "result": {"title": "late"}}, {}])
        with self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(page.title(), 0.1)
        self.assertEqual(await page.title(), "the title")

    async def until(self, holds):
        end = time.monotonic() + 10
        while not holds():
            self.assertLess(time.monotonic(), end)
            await asyncio.sleep(0.02)

    def methods(self):
        with open(self.log, encoding="utf-8") as file:
            return [json.loads(line).get("method") for line in file]

    async def test_what_is_made_too_late_is_closed_again(self):
        page = await self.start(browser_newContext=[{}, {"sleep": 0.5}], context_newPage=[{}, {"sleep": 0.5}])
        for make, close in ((self.browser.new_context, "context.close"), (page.context.new_page, "page.close")):
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(make(), 0.1)
            await self.until(lambda: close in self.methods())  # Nobody else asks for anything meanwhile.
        self.assertEqual((self.browser.contexts, page.context.pages), ([page.context], [page]))

    async def test_a_page_that_comes_while_its_context_is_closed(self):
        page = await self.start(context_newPage=[{}, {"sleep": 0.2}])
        context = page.context
        late, closed, again = await asyncio.gather(context.new_page(), context.close(), context.close(), return_exceptions=True)
        self.assertEqual((getattr(late, "kind", late), closed, again), ("PageClosed", None, None))
        self.assertEqual((context.pages, self.browser.contexts), ([], []))

    async def test_closing_a_page_decides_for_its_routes(self):
        for close in ("page", "context"):
            page = await self.start(page_goto=[{"routes": [{}, {}]}])
            page = await page.context.new_page()  # One that does not take its context with it.
            asked, forever = asyncio.Event(), asyncio.Event()
            errors = []

            async def handler(route):
                asked.set()
                try:
                    await forever.wait()
                    await route.fulfill()
                except protocol.Error as error:
                    errors.append(error.kind)
                    raise

            await page.route("**", handler)
            loaded = asyncio.ensure_future(page.goto("http://x.test/"))
            await asked.wait()
            asked.clear()
            await asyncio.wait_for((page if close == "page" else page.context).close(), 4)
            await asyncio.wait([loaded])
            self.assertFalse(asked.is_set())
            with open(self.log, encoding="utf-8") as file:
                decisions = [own["params"]["decision"] for own in map(json.loads, file) if own.get("method") == "route.decide"]
            self.assertEqual(decisions, [{"abort": "Aborted"}] * 2)
            forever.set()
            await self.until(lambda: errors)
            self.assertEqual(errors, ["UnknownRouteRequest"])
            await self.browser.close()  # Nothing is left to tell.

    def decisions(self):
        with open(self.log, encoding="utf-8") as file:
            return [own["params"]["decision"] for own in map(json.loads, file) if own.get("method") == "route.decide"]

    async def test_a_refused_decision_that_the_handler_does_not_wait_for(self):
        refused, late = {"fulfill": {"status": 9999}}, []

        async def nothing(route):
            pass

        async def throws(route):
            raise RangeError("oops")

        async def cancels(route):
            late[-1].cancel()

        async def second(route):
            await route.continue_()

        class RangeError(Exception):
            pass

        for then, expected in ((nothing, "InvalidParams"), (throws, "oops"), (cancels, "InvalidParams"), (second, "already handled")):
            page = await self.start(page_goto=[{"routes": [{}]}])

            async def handler(route):
                late.append(asyncio.ensure_future(route.fulfill(status=9999)))
                await asyncio.sleep(0)
                await then(route)

            await page.route("**", handler)
            with self.assertRaisesRegex(Exception, expected) as caught:
                await asyncio.wait_for(page.goto("http://x.test/"), 4)
            if then is second:
                self.assertEqual(caught.exception.__cause__.kind, "InvalidParams")
            self.assertEqual(self.decisions(), [refused, {"abort": "Failed"}])
            await page.title()  # It is told once.
        await asyncio.gather(*late, return_exceptions=True)

    async def test_another_decision_after_a_refused_one_that_the_handler_does_not_wait_for(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        late = []

        async def decide(route):
            try:
                await route.fulfill(status=9999)
            except protocol.Error:
                await route.continue_()

        async def handler(route):
            late.append(asyncio.ensure_future(decide(route)))
            await asyncio.sleep(0)

        await page.route("**", handler)
        await asyncio.wait_for(page.goto("http://x.test/"), 4)
        await asyncio.gather(*late)
        await page.title()
        self.assertEqual(self.decisions(), [{"fulfill": {"status": 9999}}, {"continue": {}}])

    async def test_a_decision_that_is_refused_while_the_page_is_closed(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        page = await page.context.new_page()
        closing = []

        async def handler(route):
            decision = asyncio.ensure_future(route.fulfill(status=9999))
            closing.append(asyncio.ensure_future(page.close()))  # Before the refusal can come.
            await asyncio.gather(decision, return_exceptions=True)
            await asyncio.Event().wait()

        await page.route("**", handler)
        await asyncio.wait_for(page.goto("http://x.test/"), 4)
        await asyncio.wait_for(closing[0], 4)
        self.assertEqual(self.decisions(), [{"fulfill": {"status": 9999}}, {"abort": "Aborted"}])

    async def test_a_refusal_is_told_although_the_page_is_closed_meanwhile(self):
        page = await self.start(page_goto=[{"routes": [{}]}])
        late = []

        async def handler(route):
            late.extend(map(asyncio.ensure_future, (route.fulfill(status=9999), page.close())))
            await asyncio.sleep(0)

        await page.route("**", handler)
        loaded = await asyncio.gather(page.goto("http://x.test/"), return_exceptions=True)
        refusal, closed = await asyncio.gather(*late, return_exceptions=True)
        self.assertEqual({*loaded, closed}, {refusal, None})  # Whichever comes first tells it.
        self.assertEqual(self.decisions(), [{"fulfill": {"status": 9999}}, {"abort": "Aborted"}])

    async def test_a_close_that_is_canceled_still_closes(self):
        page = await self.start(page_close=[{"sleep": 0.3}], context_close=[{"sleep": 0.3}], shutdown=[{"sleep": 0.3}])
        browser, context, connection = self.browser, page.context, self.browser._connection
        page = await context.new_page()  # One that does not take its context with it.
        await page.route("**", print)
        for own, is_gone in (
            (page, lambda: page not in context.pages),
            (context, lambda: not browser.contexts),
            (browser, lambda: not browser._browsers),
        ):
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(own.close(), 0.1)
            self.assertFalse(is_gone())
            await self.until(is_gone)  # Nobody else asks for anything meanwhile.
            self.assertEqual((connection.routes, connection.closing, connection.asked), ({}, set(), {}))
            self.assertTrue(page.is_closed())
            await own.close()
        self.assertEqual([own for own in self.methods() if own and own.endswith(".close")], ["page.close", "context.close", "browser.close"])

    async def test_a_daemon_that_hangs_is_ended_although_the_close_is_canceled(self):
        page = await self.start(shutdown=[{"sleep": 60}])
        connection = self.browser._connection
        with mock.patch("loupe.async_api._CLOSE_S", 0.5):
            closing = asyncio.ensure_future(self.browser.close())
            other = asyncio.ensure_future(self.browser.close())
            await asyncio.sleep(0.1)
            closing.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await closing
        self.assertIsNone(connection.process.poll())
        await asyncio.wait_for(other, 10)  # One who still waits is not canceled with it.
        self.assertIsNotNone(connection.process.poll())

        page = await self.start(shutdown=[{"sleep": 60}])
        browser, connection = self.browser, self.browser._connection
        with mock.patch("loupe.async_api._CLOSE_S", 0.5), self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(browser.close(), 0.1)
        await self.until(connection.gone.done)  # Nobody else asks for anything meanwhile.
        self.assertIsNotNone(connection.process.poll())
        self.assertEqual((browser._browsers, browser.contexts, page.is_closed()), ([], [], True))

    async def test_a_close_that_fails_leaves_the_page_open(self):
        failure = {"sleep": 0.3, "error": ["Timeout", "busy"]}
        page = await self.start(page_close=[failure] * 2, context_close=[failure] * 2)
        context, closing = page.context, self.browser._connection.closing
        page = await context.new_page()
        for own in (page, context):
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(own.close(), 0.1)
            self.assertEqual(closing, {"p1"})
            await self.until(lambda: not closing)
            self.assertIsNone(own._closing)
            both_of = await asyncio.gather(own.close(), own.close(), return_exceptions=True)
            self.assertEqual([error.detail for error in both_of], ["busy"] * 2)
            self.assertEqual((page.is_closed(), closing), (False, set()))
        self.assertEqual(await page.title(), "the title")
        await asyncio.gather(page.close(), page.close())
        await asyncio.gather(context.close(), context.close())
        self.assertEqual((page.is_closed(), self.browser.contexts), (True, []))

    async def test_a_context_that_stays_open_while_its_page_is_closed(self):
        page = await self.start(context_close=[{"error": ["Timeout", "busy"]}], page_close=[{"sleep": 0.3}])
        context, closing = await self.browser.new_context(), self.browser._connection.closing
        page = await context.new_page()
        failing, closed = asyncio.ensure_future(context.close()), asyncio.ensure_future(page.close())
        with self.assertRaisesRegex(protocol.TimeoutError, "busy"):
            await failing
        self.assertEqual(closing, {"p1"})
        await closed
        self.assertEqual((page.is_closed(), closing), (True, set()))

    async def test_the_loop_goes_on_while_a_call_waits(self):
        page = await self.start(page_title=[{"sleep": 0.5}])
        task = asyncio.ensure_future(page.title())
        ticks = 0
        while not task.done():
            await asyncio.sleep(0.01)
            ticks += 1
        self.assertGreater(ticks, 10)

    async def test_the_death_of_the_daemon_ends_all_calls(self):
        page = await self.start(page_title=[{"sleep": 0.3, "exit": 4}])
        results = await asyncio.gather(*(page.title() for _ in range(5)), return_exceptions=True)
        self.assertEqual([getattr(own, "kind", own) for own in results], ["DaemonExited"] * 5)

    async def test_a_failure_waits_for_its_page(self):
        page = await self.start()
        other = await self.browser.new_page()
        other._handle = "p2"
        page._connection.failures.append(("p2", ValueError("of the other one")))
        await page.title()
        with self.assertRaisesRegex(ValueError, "of the other one"):
            await other.title()


class OnlySyncTest(unittest.TestCase):
    def test_an_async_handler_is_refused(self):
        script = json.dumps({"page.goto": [{"routes": [{}]}]})
        with sync_api.sync_playwright() as p:
            page = p.chromium.launch(loupe_path=[sys.executable, MOCK, os.devnull, script]).new_page()

            async def handler(route):
                pass

            page.route("**", handler)
            with self.assertRaisesRegex(sync_api.Error, "cannot be async"):
                page.goto("http://x.test/")

    def test_a_handler_that_fails_after_the_daemon_has_died(self):
        script = json.dumps({"page.goto": [{"routes": [{}]}]})
        with sync_api.sync_playwright() as p:
            page = p.chromium.launch(loupe_path=[sys.executable, MOCK, os.devnull, script]).new_page()

            def handler(route):
                page._connection.process.kill()
                with self.assertRaises(sync_api.Error):
                    while True:
                        route.fulfill(status=99)
                raise ValueError("mine")

            page.route("**", handler)
            with self.assertRaisesRegex(ValueError, "mine"):
                page.goto("http://x.test/")

    def test_an_error_from_elsewhere_loses_nothing(self):
        with sync_api.sync_playwright() as p:
            browser = p.chromium.launch(loupe_path=[sys.executable, MOCK, os.devnull, "{}"])
            failures = browser._connection.failures
            failures.append(("p9", ValueError("elsewhere")))
            context = browser.new_context(no_viewport=True)
            page = context.new_page()
            self.assertEqual((browser.contexts, context.pages), ([context], [page]))
            with self.assertRaisesRegex(ValueError, "elsewhere"):
                page.route("**", print)
            failures.append(("p9", ValueError("elsewhere")))
            with self.assertRaisesRegex(ValueError, "elsewhere"):
                context.close()
            self.assertEqual((browser.contexts, page.is_closed()), ([], True))

    def test_a_program_that_forgets_to_stop_ends_and_its_daemon_too(self):
        program = """if True:
            import sys
            from loupe.sync_api import sync_playwright
            page = sync_playwright().start().chromium.launch(loupe_path=[sys.executable, sys.argv[1], sys.argv[2], '{}']).new_page()
            print(page.title())
        """
        log = both.HERE / f"forgotten-{os.getpid()}.log"
        self.addCleanup(lambda: log.exists() and log.unlink())
        done = subprocess.run([sys.executable, "-c", program, MOCK, str(log)], cwd=str(both.HERE.parent), capture_output=True, text=True, timeout=30)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "the title\n", ""))
        until = time.monotonic() + 10
        while time.monotonic() < until and '"end": true' not in log.read_text("utf-8"):
            time.sleep(0.05)
        self.assertIn('"end": true', log.read_text("utf-8"))


class PureTest(unittest.TestCase):
    def test_the_sync_flavour_is_up_to_date(self):
        package = both.HERE.parent / "loupe"
        made = __import__("make_sync").make_sync((package / "async_api.py").read_text("utf-8"))
        self.assertEqual((package / "sync_api.py").read_text("utf-8"), made)

    def test_how_deep_a_value_is(self):
        for value, depth in (
            (1, 0), ([], 1), ([[], {"a": [1]}, []], 3), ("[[", 0), (['"[['], 1), (["\\", [], '\\"[', "\n\\"], 2), (["\\\\\"[", {"\\": "]\\"}], 2),
        ):  # fmt: skip
            self.assertEqual(protocol._depth(json.dumps(value)), depth, value)

    def test_the_memory_for_large_texts(self):
        program = """if True:
            import json
            import sys
            from loupe import _protocol as protocol

            def peak():
                if sys.platform == "win32":
                    import ctypes
                    from ctypes import wintypes
                    sizes = (ctypes.c_size_t * 10)()  # PROCESS_MEMORY_COUNTERS, whose first two fields share one of these.
                    kernel = ctypes.WinDLL("kernel32")
                    kernel.GetCurrentProcess.restype = wintypes.HANDLE
                    kernel.K32GetProcessMemoryInfo.argtypes = (wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD)
                    assert kernel.K32GetProcessMemoryInfo(kernel.GetCurrentProcess(), sizes, 72)
                    return sizes[1]
                import resource
                return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * (1 if sys.platform == "darwin" else 1024)

            before = peak()
            for char in ("x", "\\n", '"', "\\\\"):
                protocol.encode(1, "route.decide", {"body": char * 1_000_000}, {"depth": 128})
                text = json.dumps(char * 1_000_000)
                assert protocol.is_function("(a = " + text + ") => a")
            for char in ("x", "\\n"):
                assert len(protocol.to_locator(json.dumps(char * 1_000_000))["text"]) == 1_000_000
            print((peak() - before) >> 20)
        """
        done = subprocess.run([sys.executable, "-c", program], cwd=str(both.HERE.parent), capture_output=True, text=True, timeout=60)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertLess(int(done.stdout), 80)  # Megabytes. A hundred bytes for each character would be more.

    def test_functions(self):
        for source in (
            "() => 5", "x => x", "async x => x", "async () => 1", "(a, b) => a", "function () {}", "async function f() {}", "({ a, b }) => a", "(a = ')') => a",
            "(a = (1)) => a", "  // why\n /* and ( how */ () => 1", "(() => 5)", "(function () { return 1 })", "$x=>1", "(\n) => 1;", "(a /* ) */) => a", "((a) => a);",
        ):  # fmt: skip
            self.assertTrue(protocol.is_function(source), source)
        for source in ("1 + 1", "(1 + 1)", "(() => 5)()", "(function () {})()", "document.title", "functional", "asyncThing", "(a) + ((b) => b)", "'() => 1'", "", "[() => 1]", "async", "(a", "f(() => 1)"):
            self.assertFalse(protocol.is_function(source), source)

    def test_globs(self):
        """The cases of src/network.zig."""
        url = "https://a.test/api/v1/users?page=2"
        for pattern in (
            url, "**", "**/api/**", "https://a.test/api/*/users?page=2", "**/users?page=*", "https://*.test/**", "**/{users,posts}?page=2", "{http,https}://**",
            "**/v1/{posts,use{r,x}s}*", "**/api/v1/users{,?page=2}", "https://a.test/{api/**,other}", "**{**}**", "https:**2", "***", "{**/none,**/users*}",
        ):  # fmt: skip
            self.assertTrue(protocol.glob_matches(pattern, url), pattern)
        for pattern in (
            "", "*", "https://a.test/*", "**/api", "**/users", "**/users?page=?", "https://a.test/api/*?page=2", "**/{posts}*", "**/users{?page=3,}",
            "HTTPS://**", "{https}", "https://a.test/api/v1/users.page=2",
        ):  # fmt: skip
            self.assertFalse(protocol.glob_matches(pattern, url), pattern)
        for pattern, own in (("a{b", "a{b"), ("a}b,c", "a}b,c"), ("{a,{b}", "{a,b"), ("", ""), ("{}", ""), ("a*", "a"), ("{a,b}{c,d}", "bc")):
            self.assertTrue(protocol.glob_matches(pattern, own), pattern)
        self.assertFalse(protocol.glob_matches("{a,b}", "a,b"))

    def test_texts(self):
        self.assertTrue(protocol.text_matches(" a  b", "a\n\u00a0b ", False))
        self.assertFalse(protocol.text_matches("a", "a b", False))
        self.assertTrue(protocol.text_matches("a", "a b", True))

    def test_addresses(self):
        for base, url, whole in (
            (None, "http://x.test", "http://x.test/"), (None, "http://x.test/a", "http://x.test/a"), ("http://x.test/a/b", "c", "http://x.test/a/c"),
            ("http://x.test", "/", "http://x.test/"), ("http://x.test", "**/a", "**/a"), ("http://x.test", "http://y.test/", "http://y.test/"), (None, "about:blank", "about:blank"),
        ):  # fmt: skip
            self.assertEqual(protocol.resolve(base, url), whole)


if __name__ == "__main__":
    unittest.main()
