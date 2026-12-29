"""The API of Playwright for Python over loupe, for asyncio.

    async with async_playwright() as p:
        browser = await p.chromium.launch()
"""

from __future__ import annotations

import base64
import json
import re
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Mapping, Optional, Pattern, Sequence, Type, TypeVar, Union, overload

from . import _protocol as protocol
from ._connection import AsyncConnection, handled_route
from ._protocol import Command, Error, ExpectationError, Request, StrPath, TimeoutError, UrlMatch, reject, to_ms, unsupported

__all__ = [
    "Browser", "BrowserContext", "BrowserType", "Error", "ExpectationError", "Locator", "LocatorAssertions", "Page",
    "PageAssertions", "Playwright", "PlaywrightContextManager", "Request", "Route", "TimeoutError", "async_playwright", "expect",
]  # fmt: skip

_Self = TypeVar("_Self", bound="_Closeable")
_EXPECT_MS = 5_000
#: How long a call may take longer to find out where the page is.
_URL_MS = 5_000
#: How much longer than its own time limit a launch may take. A daemon that works says before that why it failed.
_LAUNCH_GRACE_S = 5
#: How long the daemon may take to close the browser and end, before it is made to.
_CLOSE_S = 30.0
_VIEWPORT = {"width": 1280, "height": 720}


class _Closeable:
    async def close(self) -> None:
        raise NotImplementedError

    async def __aenter__(self: _Self) -> _Self:
        return self

    async def __aexit__(self, kind: Optional[Type[BaseException]], error: Optional[BaseException], trace: Any) -> None:
        try:
            await self.close()
        except Exception:
            if error is None:  # Otherwise the first error says more.
                raise


async def _close_all(items: Sequence[_Closeable]) -> None:
    """Closes every one of them, and then raises the first error."""
    first: Optional[Exception] = None
    for item in items:
        try:
            await item.close()
        except Exception as error:
            first = first or error
    if first is not None:
        raise first


async def _call(connection: AsyncConnection, method: str, params: Mapping[str, Any], page: str = "") -> Any:
    result, error = await connection.wait(connection.send(method, params))
    connection.check(page, error)
    return result


async def _make(connection: AsyncConnection, method: str, params: Mapping[str, Any], close: str, name: str) -> Any:
    """The handle of something new, called `name`. If nobody waits for it any more, it is closed again with `close`.
    What went wrong elsewhere is left to the next call, so that the handle is not lost."""
    reply = connection.send(method, params)
    try:
        result, error = await connection.wait(reply)
    except BaseException:
        connection.discard(reply, close, name)
        raise
    if error is not None:
        connection.check("", error)
    return result[name]


# Starting


class PlaywrightContextManager:
    async def start(self) -> Playwright:
        self._playwright = Playwright()
        return self._playwright

    async def __aenter__(self) -> Playwright:
        return await self.start()

    async def __aexit__(self, kind: Optional[Type[BaseException]], error: Optional[BaseException], trace: Any) -> None:
        await self._playwright.__aexit__(kind, error, trace)


def async_playwright() -> PlaywrightContextManager:
    return PlaywrightContextManager()


class Playwright(_Closeable):
    def __init__(self) -> None:
        self._browsers: List[Browser] = []
        self.chromium = BrowserType(self._browsers)

    async def stop(self) -> None:
        """Closes all browsers that are left."""
        await _close_all(list(self._browsers))

    async def close(self) -> None:
        await self.stop()


class BrowserType:
    name = "chromium"

    def __init__(self, browsers: List[Browser]) -> None:
        self._browsers = browsers

    async def launch(
        self,
        *,
        executable_path: Optional[StrPath] = None,
        args: Optional[Sequence[str]] = None,
        headless: Optional[bool] = None,
        chromium_sandbox: Optional[bool] = None,
        timeout: Optional[float] = None,
        loupe_path: Optional[Command] = None,
        failure_screenshots: bool = False,
        **unsupported_options: Any,
    ) -> Browser:
        """`loupe_path` is the program, or a sequence with its arguments. Without it, `loupe` from `PATH` is used.
        The sandbox of Chromium stays on unless `chromium_sandbox=False`. With `failure_screenshots`, errors of locators
        and expectations have a `screenshot`."""
        reject("launch", unsupported_options)
        if headless is not None and not headless:
            raise unsupported("launch: headless=False")
        params: Dict[str, Any] = {"args": list(args or []), "timeoutMs": to_ms(timeout, protocol.DEFAULT_MS)}
        if executable_path is not None:
            params["executable"] = str(executable_path)
        if chromium_sandbox is False:
            params["hasNoSandbox"] = True
        return await self._open("browser.launch", params, loupe_path, failure_screenshots)

    async def connect_over_cdp(
        self,
        endpoint_url: str,
        *,
        timeout: Optional[float] = None,
        loupe_path: Optional[Command] = None,
        failure_screenshots: bool = False,
        **unsupported_options: Any,
    ) -> Browser:
        """Uses a browser that already runs, and leaves it running. `contexts[0]` is the one of its user."""
        reject("connect_over_cdp", unsupported_options)
        params = {"endpoint": endpoint_url, "timeoutMs": to_ms(timeout, protocol.DEFAULT_MS)}
        return await self._open("browser.connectOverCDP", params, loupe_path, failure_screenshots)

    async def _open(self, method: str, params: Dict[str, Any], loupe_path: Optional[Command], takes_pictures: bool) -> Browser:
        until = time.monotonic() + params["timeoutMs"] / 1000 + _LAUNCH_GRACE_S
        connection = AsyncConnection(protocol.to_command(loupe_path), _answer_route)
        browser = Browser(connection, self._browsers)
        browser._takes_pictures = takes_pictures
        self._browsers.append(browser)
        patience = _CLOSE_S

        async def ask(method: str, params: Mapping[str, Any]) -> Any:
            nonlocal patience
            answer = await connection.wait(connection.send(method, params), max(0, until - time.monotonic()))
            if answer is None:
                patience = 2
                raise TimeoutError(f"{method}: loupe does not answer", "Timeout")
            connection.check(None, answer[1])
            return answer[0]

        try:
            client = {"name": "loupe-client-python", "version": protocol.VERSION}
            await ask("initialize", {"protocolVersion": protocol.PROTOCOL_VERSION, "client": client})
            browser._handle = (await ask(method, params))["browser"]
            if method == "browser.connectOverCDP":
                context = (await ask("browser.defaultContext", {"browser": browser._handle}))["context"]
                browser._contexts.append(BrowserContext(browser, context, None, None))
        except BaseException:
            await browser._end(patience)
            raise
        return browser


class Browser(_Closeable):
    def __init__(self, connection: AsyncConnection, browsers: List[Browser]) -> None:
        self._connection = connection
        self._browsers = browsers
        self._handle = ""
        self._takes_pictures = False
        self._contexts: List[BrowserContext] = []
        connection.on_end = self._on_end

    def _forget_all(self) -> None:
        for context in self.contexts:
            context._forget()

    def _on_end(self) -> None:
        """Also when nobody waits for `close` any more."""
        self._forget_all()
        # One with something left to tell stays for `stop`.
        if self._connection.is_closing and not self._connection.failures and self in self._browsers:
            self._browsers.remove(self)

    @property
    def contexts(self) -> List[BrowserContext]:
        return list(self._contexts)

    async def new_context(
        self,
        *,
        storage_state: Union[Mapping[str, Any], StrPath, None] = None,
        viewport: Optional[Mapping[str, int]] = None,
        no_viewport: Optional[bool] = None,
        base_url: Optional[str] = None,
        **unsupported_options: Any,
    ) -> BrowserContext:
        reject("new_context", unsupported_options)
        if viewport is not None and no_viewport:
            raise protocol.invalid("new_context: takes only one of viewport and no_viewport")
        params: Dict[str, Any] = {"browser": self._handle}
        origins: List[str] = []
        if storage_state is not None:
            params["storageState"] = protocol.to_storage_state(storage_state)
            origins = [own["origin"] for own in params["storageState"]["origins"]]
        handle = await _make(self._connection, "browser.newContext", params, "context.close", "context")
        context = BrowserContext(self, handle, None if no_viewport else viewport or _VIEWPORT, base_url, origins)
        self._contexts.append(context)
        return context

    async def new_page(
        self,
        *,
        storage_state: Union[Mapping[str, Any], StrPath, None] = None,
        viewport: Optional[Mapping[str, int]] = None,
        no_viewport: Optional[bool] = None,
        base_url: Optional[str] = None,
        **unsupported_options: Any,
    ) -> Page:
        """A page in a context of its own, which is closed with it."""
        context = await self.new_context(
            storage_state=storage_state, viewport=viewport, no_viewport=no_viewport, base_url=base_url, **unsupported_options
        )
        try:
            page = await context.new_page()
        except BaseException:
            context._forget()
            self._connection.post("context.close", {"context": context._handle})
            raise
        page._owns_context = True
        return page

    async def close(self) -> None:
        """Closes the browser, or lets go of one that already ran, and waits until its daemon has ended."""
        await self._end(_CLOSE_S)

    async def _end(self, patience: float) -> None:
        """`patience` is how many seconds the daemon has before it is told to end by force."""
        connection = self._connection
        connection.end(self._handle)
        await connection.see_through(lambda: self._see_off(patience))
        if self in self._browsers:
            self._browsers.remove(self)
        connection.check(None)

    async def _see_off(self, patience: float) -> None:
        """Also when nobody waits for `close` any more."""
        connection = self._connection
        if not await connection.wait(connection.gone, timeout=patience):
            connection.process.terminate()
            if not await connection.wait(connection.gone, timeout=5):
                connection.process.kill()
                await connection.wait(connection.gone, timeout=5)
        self._on_end()


class BrowserContext(_Closeable):
    def __init__(
        self, browser: Browser, handle: str, viewport: Optional[Mapping[str, int]], base_url: Optional[str], origins: Sequence[str] = ()
    ) -> None:
        self._browser = browser
        self._connection = browser._connection
        self._handle = handle
        self._viewport = viewport
        self._base_url = base_url
        #: Where its pages were seen, and those of its storage state, in the order of a dict.
        self._origins = dict.fromkeys(origins)
        self._timeout: float = protocol.DEFAULT_MS
        self._pages: List[Page] = []
        self._closed = False
        #: The answer to `close`, once it was asked for.
        self._closing: Any = None

    @property
    def browser(self) -> Browser:
        return self._browser

    @property
    def pages(self) -> List[Page]:
        return list(self._pages)

    def set_default_timeout(self, timeout: float) -> None:
        self._timeout = to_ms(timeout, 0)

    async def new_page(self) -> Page:
        handle = await _make(self._connection, "context.newPage", {"context": self._handle}, "page.close", "page")
        if self._closed or self._closing is not None:  # The page goes with it.
            raise Error("context.newPage: the context has been closed", "PageClosed")
        page = Page(self, handle)
        self._pages.append(page)
        if self._viewport is not None:
            try:
                await page.set_viewport_size(self._viewport)
            except BaseException:
                page._forget()
                self._connection.post("page.close", {"page": handle})
                raise
        return page

    async def cookies(self, **unsupported_options: Any) -> List[Dict[str, Any]]:
        reject("cookies", unsupported_options)
        return protocol.to_cookies((await self._call("context.cookies"))["cookies"])

    async def add_cookies(self, cookies: Sequence[Mapping[str, Any]]) -> None:
        await self._call("context.addCookies", cookies=protocol.to_cookies(cookies))

    async def clear_cookies(self, **unsupported_options: Any) -> None:
        reject("clear_cookies", unsupported_options)
        await self._call("context.clearCookies")

    async def storage_state(self, *, path: Optional[StrPath] = None, **unsupported_options: Any) -> Dict[str, Any]:
        """Cookies, and the `localStorage` of the origins that pages were seen at, or that the context was made with."""
        reject("storage_state", unsupported_options)
        state = await self._call("context.storageState", origins=list(self._origins))
        state["cookies"] = protocol.to_cookies(state["cookies"])
        if path is not None:
            _write(path, json.dumps(state, indent=2).encode("utf-8"))
        return state

    async def close(self) -> None:
        if self._closed or self._connection.is_closing:
            return
        connection = self._connection
        pages = [page._handle for page in self._pages]
        if self._closing is None:
            self._closing = connection.send("context.close", {"context": self._handle}, self._on_closed)
            for page in pages:
                connection.let_go(page)
        _, error = await connection.wait(self._closing)
        connection.check("", error)
        for page in pages:
            connection.check(page)

    def _on_closed(self, _: Any, error: Optional[Error]) -> None:
        """Also when nobody waits for `close` any more."""
        self._closing = None
        if error is None:
            self._forget()
        else:
            for page in self._pages:
                page._stay()

    def _forget(self) -> None:
        self._closed = True
        if self in self._browser._contexts:
            self._browser._contexts.remove(self)
        for page in self.pages:
            page._forget()

    async def _call(self, method: str, **params: Any) -> Any:
        return await _call(self._connection, method, {"context": self._handle, **params})


def _write(path: StrPath, data: bytes) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_bytes(data)


# Routes


class Route:
    """A request that waits. A handler has to call one of `fulfill`, `continue_` and `abort` before it returns."""

    def __init__(self, connection: AsyncConnection, params: Mapping[str, Any]) -> None:
        self.connection = connection
        self.is_decided = False
        self._is_lost = False
        self._is_dropped = False
        self.request = Request(params)
        self._handle = params["request"]
        #: The answer to the last decision.
        self._reply: Any = None

    async def fulfill(
        self,
        *,
        status: Optional[int] = None,
        headers: Optional[Mapping[str, str]] = None,
        content_type: Optional[str] = None,
        body: Union[str, bytes, None] = None,
        json: Any = None,
        path: Optional[StrPath] = None,
        **unsupported_options: Any,
    ) -> None:
        reject("route.fulfill", unsupported_options)
        await self._decide(protocol.to_fulfill(status, headers, content_type, body, json, path))

    async def continue_(
        self,
        *,
        url: Optional[str] = None,
        method: Optional[str] = None,
        headers: Optional[Mapping[str, str]] = None,
        post_data: Any = None,
        **unsupported_options: Any,
    ) -> None:
        reject("route.continue_", unsupported_options)
        await self._decide(protocol.to_continue(url, method, headers, post_data))

    async def abort(self, error_code: Optional[str] = None) -> None:
        await self._decide(protocol.to_abort(error_code))

    def drop(self) -> None:
        """No decision is waited for any more, also not after one that is refused later."""
        self._is_dropped = True
        if not self.is_decided:
            self.connection.post("route.decide", {"request": self._handle, "decision": protocol.to_abort("aborted")})
            self.is_decided = self._is_lost = True

    async def _decide(self, decision: Dict[str, Any]) -> None:
        if self._is_lost:
            raise Error("the page of the route has been closed", "UnknownRouteRequest")
        if self.is_decided:
            raise Error("Route is already handled!", "RouteHandled")
        reply = self.connection.send("route.decide", {"request": self._handle, "decision": decision}, self._on_decided)
        self.is_decided, self._reply = True, reply
        _, error = await self.connection.wait(reply)
        if error is not None:
            raise error

    def _on_decided(self, _: Any, error: Optional[Error]) -> None:
        """Also when the handler does not wait for it."""
        if error is not None and error.kind == "InvalidParams":
            self.is_decided = False  # The request still waits.
            if self._is_dropped:
                self.drop()

    async def settle(self) -> Optional[Error]:
        """Waits for a decision that the handler did not wait for, and gives the error of it."""
        error = None
        while self._reply is not None and not self._reply.done():
            _, error = await self.connection.wait(self._reply)
        return error


async def _answer_route(connection: AsyncConnection, params: Mapping[str, Any]) -> None:
    """Runs the latest handler of a route."""
    route = Route(connection, params)
    connection.asked[params["page"]] = route
    handlers = connection.routes.get((params["page"], params["pattern"]))
    token = handled_route.set(route)
    failure: Optional[Exception] = None
    try:
        if params["page"] in connection.closing:
            await route.abort("aborted")
            return
        if not handlers:
            await route.continue_()  # It was removed a moment ago.
            return
        handler = handlers[-1]
        try:
            await connection.settle(handler(route, route.request) if protocol.wants_request(handler) else handler(route))
        except Exception as error:
            failure = error
        refusal = await route.settle()
        if failure is not None and failure.__cause__ is None and getattr(failure, "kind", "") == "RouteHandled":
            failure.__cause__ = refusal  # Explains more than that there was a second decision.
        failure = failure or refusal
        if not route.is_decided and not connection.is_closing:
            text = f"the route handler returned without fulfill, continue_ or abort for {route.request.url}"
            failure = failure or Error(text, "RouteUndecided")
            try:
                await route.abort()
            except Error:
                pass
    except Error as error:
        failure = error
    finally:
        route.drop()  # Whatever ended this, nobody decides any more.
        handled_route.reset(token)
    # The daemon has already told when it did not wait any longer.
    if failure is None or getattr(failure, "kind", "") in protocol.GONE:
        return
    if connection.gone.done() and not connection.tells_any:
        raise failure  # No call is left to tell it, but asyncio logs it.
    connection.failures.append((params["page"], failure))


# Pages


class Page(_Closeable):
    def __init__(self, context: BrowserContext, handle: str) -> None:
        self._context = context
        self._connection = context._connection
        self._handle = handle
        self._url = "about:blank"
        self._timeout: Optional[float] = None
        self._owns_context = False
        self._closed = False
        #: The answer to `close`, once it was asked for.
        self._closing: Any = None

    @property
    def context(self) -> BrowserContext:
        return self._context

    @property
    def url(self) -> str:
        """Where the page was at the end of the last call. `wait_for_url` waits for another one."""
        return self._url

    def is_closed(self) -> bool:
        return self._closed or self._connection.is_closing

    def set_default_timeout(self, timeout: float) -> None:
        self._timeout = to_ms(timeout, 0)

    async def _request(self, method: str, params: Mapping[str, Any], timeout: Optional[float] = None) -> Any:
        """One request, and one for the address right behind it."""
        connection = self._connection
        self._check_open(method)
        limit = to_ms(timeout, self._context._timeout if self._timeout is None else self._timeout)
        where = {"page": self._handle, "timeoutMs": min(limit, _URL_MS)}
        reply = connection.send(method, {"page": self._handle, **params, "timeoutMs": limit})
        address = connection.send("page.url", where, self._on_url)
        result, error = await connection.wait(reply)
        for _ in range(10):
            _, problem = await connection.wait(address)
            if problem is None or problem.kind != "BrowserRefused" or connection.is_closing:
                break
            await connection.sleep(0.05)  # The page was just replaced by another one.
            address = connection.send("page.url", where, self._on_url)
        connection.check(self._handle, error)
        return result

    async def _add_picture(self, error: Union[Error, ExpectationError], locator: Optional[Mapping[str, Any]]) -> None:
        """If the launch asked for it. The error is what counts, so nobody hears of a picture that cannot be had."""
        if not self._context._browser._takes_pictures:
            return
        reason = error.detail if isinstance(error, Error) else str(error)
        params = {"page": self._handle, "reason": reason, **({} if locator is None else {"locator": locator})}
        try:
            result, problem = await self._connection.wait(self._connection.send("page.failureScreenshot", params))
        except Error:
            return
        if problem is None:
            error.screenshot = base64.b64decode(result["data"])

    def _check_open(self, method: str) -> None:
        lost = self._connection.error
        if lost is not None and not self._connection.is_closing:
            raise Error(f"{method}: {lost.message}", lost.kind)
        if self.is_closed():
            raise Error(f"{method}: the page, context or browser has been closed", "PageClosed")
        self._connection.check(self._handle)

    def _on_url(self, result: Any, error: Optional[Error]) -> None:
        if error is None:
            self._url = result["url"]
            origin = re.match(r"https?://[^/?#]+", self._url)
            if origin:
                self._context._origins[origin[0]] = None
        elif error.kind in protocol.LOST:
            self._connection.failures.append((self._handle, error))

    async def goto(
        self, url: str, *, timeout: Optional[float] = None, wait_until: Optional[str] = None, **unsupported_options: Any
    ) -> None:
        """`wait_until` is `load` or `domcontentloaded`. There is no response to return."""
        reject("goto", unsupported_options)
        if wait_until not in (None, "load", "domcontentloaded"):
            raise unsupported(f"goto: wait_until={wait_until!r}")
        params = {"url": protocol.resolve(self._context._base_url, url), "waitUntil": wait_until or "load"}
        await self._request("page.goto", params, timeout)

    async def title(self) -> str:
        return (await self._request("page.title", {}))["title"]

    async def content(self) -> str:
        return (await self._request("page.content", {}))["content"]

    async def evaluate(self, expression: str, arg: Any = None) -> Any:
        """Calls a function with `arg`, or evaluates an expression. What JSON does not have becomes None."""
        return (await self._request("page.evaluate", protocol.to_script(expression, arg)))["value"]

    async def wait_for_function(
        self, expression: str, *, arg: Any = None, timeout: Optional[float] = None, **unsupported_options: Any
    ) -> None:
        reject("wait_for_function", unsupported_options)
        await self._request("page.waitForFunction", protocol.to_script(expression, arg), timeout)

    async def screenshot(
        self,
        *,
        path: Optional[StrPath] = None,
        timeout: Optional[float] = None,
        full_page: Optional[bool] = None,
        **unsupported_options: Any,
    ) -> bytes:
        """The viewport, as PNG."""
        reject("screenshot", unsupported_options)
        if full_page:
            raise unsupported("screenshot: full_page=True")
        data = base64.b64decode((await self._request("page.screenshot", {}, timeout))["data"])
        if path is not None:
            _write(path, data)
        return data

    async def set_viewport_size(self, viewport_size: Mapping[str, int]) -> None:
        await self._request("page.setViewport", {"width": viewport_size["width"], "height": viewport_size["height"]})

    async def wait_for_selector(
        self,
        selector: str,
        *,
        state: Optional[str] = None,
        timeout: Optional[float] = None,
        strict: Optional[bool] = None,
        **unsupported_options: Any,
    ) -> Optional[Locator]:
        """A locator for the first match, or None after waiting for `hidden` or `detached`."""
        locator = self._find(selector, strict)
        await locator.wait_for(state=state, timeout=timeout, **unsupported_options)
        return None if state in ("hidden", "detached") else locator

    async def wait_for_url(
        self, url: UrlMatch, *, timeout: Optional[float] = None, wait_until: Optional[str] = None, **unsupported_options: Any
    ) -> None:
        """`url` is an address or a glob, a pattern or a function. Then waits for `load`, or for `domcontentloaded`."""
        reject("wait_for_url", unsupported_options)
        if wait_until not in (None, "load", "domcontentloaded"):
            raise unsupported(f"wait_for_url: wait_until={wait_until!r}")
        limit = to_ms(timeout, self._context._timeout if self._timeout is None else self._timeout)
        until = time.monotonic() + limit / 1000
        if isinstance(url, str):
            await self._request("page.waitForURL", {"url": protocol.resolve(self._context._base_url, url)}, limit)
        else:
            problem = await _poll(self, self._read_url, lambda own: protocol.url_matches(url, own), limit)
            if problem is not None:
                raise TimeoutError(f"page.wait_for_url: expected the page to be at {_show(url)}, but {problem}", "Timeout")
        ready = "document.readyState !== 'loading'" if wait_until == "domcontentloaded" else "document.readyState === 'complete'"
        try:
            await self._request("page.waitForFunction", {"expression": ready}, max(1, (until - time.monotonic()) * 1000))
        except TimeoutError as error:
            raise TimeoutError(f"page.wait_for_url: {self._url} was not loaded in time", "Timeout") from error

    async def _read_url(self, timeout: float) -> str:
        return (await self._request("page.url", {}, timeout))["url"]

    # Locators.

    def locator(self, selector: str, **unsupported_options: Any) -> Locator:
        reject("locator", unsupported_options)
        return Locator(self, protocol.to_locator(selector), f"locator({selector!r})")

    def get_by_role(
        self, role: str, *, name: Optional[str] = None, exact: Optional[bool] = None, **unsupported_options: Any
    ) -> Locator:
        reject("get_by_role", unsupported_options)
        given = {} if name is None else {"name": protocol.to_text("name", name)}
        return Locator(self, {**protocol.named("role", role, exact), **given}, f"get_by_role({role!r}{_shown(name=name, exact=exact)})")

    def get_by_text(self, text: str, *, exact: Optional[bool] = None) -> Locator:
        return Locator(self, protocol.named("text", text, exact), f"get_by_text({text!r}{_shown(exact=exact)})")

    def get_by_label(self, text: str, *, exact: Optional[bool] = None) -> Locator:
        return Locator(self, protocol.named("label", text, exact), f"get_by_label({text!r}{_shown(exact=exact)})")

    def get_by_test_id(self, test_id: str) -> Locator:
        return Locator(self, protocol.named("testId", test_id, None), f"get_by_test_id({test_id!r})")

    def _find(self, selector: str, strict: Optional[bool]) -> Locator:
        locator = self.locator(selector)
        return locator if strict else locator.first

    # As those of a locator, for the first match unless `strict`. Other options are refused there.

    async def click(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None, **options: Any) -> None:
        await self._find(selector, strict).click(timeout=timeout, **options)

    async def fill(
        self, selector: str, value: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None, **options: Any
    ) -> None:
        await self._find(selector, strict).fill(value, timeout=timeout, **options)

    async def press(
        self, selector: str, key: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None, **options: Any
    ) -> None:
        await self._find(selector, strict).press(key, timeout=timeout, **options)

    async def check(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None, **options: Any) -> None:
        await self._find(selector, strict).check(timeout=timeout, **options)

    async def uncheck(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None, **options: Any) -> None:
        await self._find(selector, strict).uncheck(timeout=timeout, **options)

    async def select_option(
        self,
        selector: str,
        value: Union[str, Sequence[str], None] = None,
        *,
        label: Union[str, Sequence[str], None] = None,
        timeout: Optional[float] = None,
        strict: Optional[bool] = None,
        **options: Any,
    ) -> None:
        await self._find(selector, strict).select_option(value, label=label, timeout=timeout, **options)

    async def text_content(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None) -> Optional[str]:
        return await self._find(selector, strict).text_content(timeout=timeout)

    async def input_value(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None) -> str:
        return await self._find(selector, strict).input_value(timeout=timeout)

    async def is_visible(self, selector: str, *, timeout: Optional[float] = None, strict: Optional[bool] = None) -> bool:
        return await self._find(selector, strict).is_visible(timeout=timeout)

    # Routes.

    async def route(self, url: str, handler: Callable[..., Any], **unsupported_options: Any) -> None:
        """Asks `handler(route)` or `handler(route, request)` about each request whose address matches the glob."""
        reject("route", unsupported_options)
        pattern = self._to_pattern(url)
        self._check_open("page.route")
        handlers = self._connection.routes.setdefault((self._handle, pattern), [])
        handlers.append(handler)  # Before the answer, as requests may come right after it.
        params = {"page": self._handle, "pattern": pattern, "callback": True, "timeoutMs": protocol.DEFAULT_MS}
        try:
            _, error = await self._connection.wait(self._connection.send("page.route", params))
        except BaseException:
            handlers.remove(handler)
            raise
        if error is not None:
            handlers.remove(handler)
        self._connection.check(self._handle, error)

    async def unroute(self, url: str, handler: Optional[Callable[..., Any]] = None) -> None:
        pattern = self._to_pattern(url)
        self._check_open("page.unroute")
        handlers = self._connection.routes.get((self._handle, pattern), [])
        if handler is not None and handler not in handlers:
            return
        if handler is not None and len(handlers) > 1:
            raise unsupported("unroute: one of several handlers for the same address")
        _, error = await self._connection.wait(self._connection.send("page.unroute", {"page": self._handle, "pattern": pattern}))
        if error is None:
            self._connection.routes.pop((self._handle, pattern), None)
        self._connection.check(self._handle, error)

    def _to_pattern(self, url: str) -> str:
        if callable(url):
            raise unsupported("route: a function for the address")
        return protocol.resolve(self._context._base_url, protocol.to_text("route", url))

    async def close(self, **unsupported_options: Any) -> None:
        reject("page.close", unsupported_options)
        if self.is_closed():
            return
        if self._owns_context:
            await self._context.close()
            return
        connection = self._connection
        if self._closing is None:
            limit = to_ms(self._timeout, self._context._timeout)
            self._closing = connection.send("page.close", {"page": self._handle, "timeoutMs": limit}, self._on_closed)
            connection.let_go(self._handle)
        _, error = await connection.wait(self._closing)
        connection.check(self._handle, error)

    def _on_closed(self, _: Any, error: Optional[Error]) -> None:
        """Also when nobody waits for `close` any more."""
        self._closing = None
        if error is None:
            self._forget()
        else:
            self._stay()

    def _stay(self) -> None:
        """It could not be closed. Its handlers are asked again, unless another `close` is still on its way."""
        if self._closing is None and self._context._closing is None:
            self._connection.closing.discard(self._handle)

    def _forget(self) -> None:
        self._closed = True
        if self in self._context._pages:
            self._context._pages.remove(self)
        self._connection.forget(self._handle)


def _shown(**options: Any) -> str:
    return "".join(f", {name}={value!r}" for name, value in options.items() if value is not None)


class Locator:
    """Names elements, which are looked up again by each call. All but `count` need exactly one."""

    def __init__(self, page: Page, params: Dict[str, Any], source: str) -> None:
        self._page = page
        self._params = params
        self._source = source

    def __repr__(self) -> str:
        return f"<Locator {self._source}>"

    @property
    def page(self) -> Page:
        return self._page

    @property
    def first(self) -> Locator:
        return self._pick({"first": True}, ".first")

    @property
    def last(self) -> Locator:
        return self._pick({"last": True}, ".last")

    def nth(self, index: int) -> Locator:
        if index < -1:
            raise unsupported(f"nth({index})")
        return self._pick({"last": True} if index == -1 else {"nth": index}, f".nth({index})")

    def _pick(self, pick: Dict[str, Any], source: str) -> Locator:
        if any(name in self._params for name in ("first", "last", "nth")):
            if pick.get("nth"):
                raise unsupported(f"{source} of {self!r}, which is already one element,")
            return self
        return Locator(self._page, {**self._params, **pick}, self._source + source)

    async def _request(self, method: str, timeout: Optional[float], options: Mapping[str, Any] = {}, **params: Any) -> Any:
        reject(method, options)
        try:
            return await self._page._request(method, {"locator": self._params, **params}, timeout)
        except Error as error:
            await self._page._add_picture(error, self._params)
            raise

    async def click(self, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        await self._request("locator.click", timeout, unsupported_options)

    async def fill(self, value: str, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        await self._request("locator.fill", timeout, unsupported_options, value=value)

    async def press(self, key: str, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        await self._request("locator.press", timeout, unsupported_options, key=key)

    async def check(self, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        await self._request("locator.check", timeout, unsupported_options)

    async def uncheck(self, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        await self._request("locator.uncheck", timeout, unsupported_options)

    async def select_option(
        self,
        value: Union[str, Sequence[str], None] = None,
        *,
        label: Union[str, Sequence[str], None] = None,
        timeout: Optional[float] = None,
        **unsupported_options: Any,
    ) -> None:
        if value is None and label is None:
            raise protocol.invalid("select_option: needs a value or a label")
        values = [own for given in (value, label) if given is not None for own in ([given] if isinstance(given, str) else given)]
        await self._request("locator.selectOption", timeout, unsupported_options, values=values)

    async def wait_for(self, *, state: Optional[str] = None, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        """`state` is `visible`, `hidden`, `attached` or `detached`."""
        await self._request("locator.waitFor", timeout, unsupported_options, state=state or "visible")

    async def text_content(self, *, timeout: Optional[float] = None) -> Optional[str]:
        return (await self._request("locator.textContent", timeout))["text"]

    async def input_value(self, *, timeout: Optional[float] = None) -> str:
        return (await self._request("locator.inputValue", timeout))["value"]

    async def is_visible(self, *, timeout: Optional[float] = None) -> bool:
        """Does not wait."""
        return (await self._request("locator.isVisible", timeout))["visible"]

    async def count(self) -> int:
        return (await self._request("locator.count", None))["count"]


# Expectations


async def _poll(page: Page, read: Callable[[float], Any], holds: Callable[[Any], bool], limit_ms: int) -> Optional[str]:
    """Reads again until `holds`, for what the daemon cannot wait for. Returns what was there instead."""
    until = time.monotonic() + limit_ms / 1000
    while True:
        try:
            seen = await read(max(1, (until - time.monotonic()) * 1000))
            if holds(seen):
                return None
            problem = f"it was {seen!r}"
        except Error as error:
            if error.kind not in ("ElementNotFound", "Timeout", "BrowserRefused"):
                raise
            problem = error.detail
        left = until - time.monotonic()
        if left <= 0:
            return problem
        await page._connection.sleep(min(left, 0.1))


async def _expect(page: Page, method: str, params: Mapping[str, Any], timeout: Optional[float]) -> None:
    try:
        await page._request(method, params, to_ms(timeout, _EXPECT_MS))
        return
    except Error as error:
        if error.kind != "ExpectationFailed":
            await page._add_picture(error, params.get("locator"))
            raise
        failure = ExpectationError(error.detail)
    await page._add_picture(failure, params.get("locator"))
    raise failure


async def _expect_poll(
    page: Page,
    locator: Optional[Mapping[str, Any]],
    what: str,
    read: Callable[[float], Any],
    holds: Callable[[Any], bool],
    timeout: Optional[float],
) -> None:
    try:
        problem = await _poll(page, read, holds, to_ms(timeout, _EXPECT_MS))
    except Error as error:
        await page._add_picture(error, locator)
        raise
    if problem is not None:
        failure = ExpectationError(f"expected {what}, but {problem}")
        await page._add_picture(failure, locator)
        raise failure


def _show(expected: Any) -> str:
    return f"/{expected.pattern}/" if isinstance(expected, re.Pattern) else repr(expected)


class PageAssertions:
    def __init__(self, page: Page) -> None:
        self._page = page

    async def to_have_url(self, url_or_reg_exp: UrlMatch, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        reject("to_have_url", unsupported_options)
        if isinstance(url_or_reg_exp, str):
            url = protocol.resolve(self._page._context._base_url, url_or_reg_exp)
            await _expect(self._page, "expect.url", {"url": url}, timeout)
        else:
            await self._poll(url_or_reg_exp, True, timeout)

    async def not_to_have_url(self, url_or_reg_exp: UrlMatch, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        reject("not_to_have_url", unsupported_options)
        await self._poll(url_or_reg_exp, False, timeout)

    async def _poll(self, expected: UrlMatch, wanted: bool, timeout: Optional[float]) -> None:
        if isinstance(expected, str):
            expected = protocol.resolve(self._page._context._base_url, expected)
        what = f"the page {'' if wanted else 'not '}to be at {_show(expected)}"
        await _expect_poll(self._page, None, what, self._page._read_url, lambda url: protocol.url_matches(expected, url) is wanted, timeout)


class LocatorAssertions:
    def __init__(self, locator: Locator) -> None:
        self._locator = locator

    async def to_be_visible(self, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        reject("to_be_visible", unsupported_options)
        await self._native("expect.visible", timeout)

    async def to_be_hidden(self, *, timeout: Optional[float] = None) -> None:
        await self._native("expect.hidden", timeout)

    async def not_to_be_visible(self, *, timeout: Optional[float] = None, **unsupported_options: Any) -> None:
        reject("not_to_be_visible", unsupported_options)
        await self._native("expect.hidden", timeout)

    async def not_to_be_hidden(self, *, timeout: Optional[float] = None) -> None:
        await self._native("expect.visible", timeout)

    async def to_have_text(
        self, expected: Union[str, Pattern[str]], *, timeout: Optional[float] = None, **unsupported_options: Any
    ) -> None:
        """The whole text, with runs of white space as one space. A pattern may match any part of it, as it is."""
        await self._text("to_have_text", expected, timeout, unsupported_options)

    async def not_to_have_text(
        self, expected: Union[str, Pattern[str]], *, timeout: Optional[float] = None, **unsupported_options: Any
    ) -> None:
        await self._text("not_to_have_text", expected, timeout, unsupported_options)

    async def to_contain_text(
        self, expected: Union[str, Pattern[str]], *, timeout: Optional[float] = None, **unsupported_options: Any
    ) -> None:
        await self._text("to_contain_text", expected, timeout, unsupported_options)

    async def not_to_contain_text(
        self, expected: Union[str, Pattern[str]], *, timeout: Optional[float] = None, **unsupported_options: Any
    ) -> None:
        await self._text("not_to_contain_text", expected, timeout, unsupported_options)

    async def to_have_value(self, value: Union[str, Pattern[str]], *, timeout: Optional[float] = None) -> None:
        if isinstance(value, str):
            await self._native("expect.value", timeout, expected=value)
        else:
            await self._value("to_have_value", value, timeout)

    async def not_to_have_value(self, value: Union[str, Pattern[str]], *, timeout: Optional[float] = None) -> None:
        await self._value("not_to_have_value", value, timeout)

    async def _native(self, method: str, timeout: Optional[float], **params: Any) -> None:
        await _expect(self._locator._page, method, {"locator": self._locator._params, **params}, timeout)

    async def _text(self, name: str, expected: Any, timeout: Optional[float], options: Mapping[str, Any]) -> None:
        reject(name, options)
        is_part, wanted = "contain" in name, not name.startswith("not_")
        if isinstance(expected, str) and wanted:
            await self._native("expect.text", timeout, expected={"contains" if is_part else "exact": expected})
            return
        self._check_expected(name, expected)
        await self._poll(name, expected, "text", lambda text: protocol.text_matches(expected, text, is_part) is wanted, timeout)

    async def _value(self, name: str, expected: Any, timeout: Optional[float]) -> None:
        self._check_expected(name, expected)
        wanted = not name.startswith("not_")
        holds = lambda value: bool(value == expected if isinstance(expected, str) else expected.search(value)) is wanted  # noqa: E731
        await self._poll(name, expected, "value", holds, timeout)

    @staticmethod
    def _check_expected(name: str, expected: Any) -> None:
        if not isinstance(expected, (str, re.Pattern)):
            raise unsupported(f"{name}: a {type(expected).__name__} as the expected value")

    async def _poll(self, name: str, expected: Any, field: str, holds: Callable[[Any], bool], timeout: Optional[float]) -> None:
        what = f"{self._locator!r} {name.replace('_', ' ')} {_show(expected)}"
        page, params = self._locator._page, self._locator._params

        async def read(left: float) -> Any:
            return (await page._request("locator.textContent" if field == "text" else "locator.inputValue", {"locator": params}, left))[field]

        await _expect_poll(page, params, what, read, holds, timeout)


@overload
def expect(actual: Page) -> PageAssertions: ...
@overload
def expect(actual: Locator) -> LocatorAssertions: ...
def expect(actual: Union[Page, Locator]) -> Union[PageAssertions, LocatorAssertions]:
    """Assertions that try again until they hold, for 5 seconds unless told otherwise."""
    if isinstance(actual, Page):
        return PageAssertions(actual)
    if isinstance(actual, Locator):
        return LocatorAssertions(actual)
    raise unsupported(f"expect: a {type(actual).__name__}")
