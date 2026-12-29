"""One `loupe --pipe` process, and the requests that wait for it.

Threads read and write the pipes, so that neither side ever waits for the other one to read. Everything else happens in
the thread of the caller, or in its event loop: `_receive` is only called there.
"""

from __future__ import annotations

import asyncio
import inspect
import json
import queue
import subprocess
import threading
import time
from collections import deque
from concurrent.futures import Future
from contextvars import ContextVar
from typing import Any, Callable, Coroutine, Deque, Dict, List, Mapping, Optional, Set, Tuple

from . import _protocol as protocol
from ._protocol import Error

_TAIL_BYTES = 4096
#: Fewer than the daemon reads ahead or sets aside, so that the decision about a route never waits behind other requests.
_MAX_IN_FLIGHT = 64
#: On Windows, Ctrl+C in the console of this program would end the daemon at once, and leave its browser behind.
_CREATION_FLAGS = getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)

#: The route whose handler runs. It has `connection` and `is_decided`.
handled_route: "ContextVar[Any]" = ContextVar("loupe_handled_route", default=None)


class Connection:
    #: Whether a failure is told to any call, or only to those of its page.
    tells_any = False

    def __init__(self, command: List[str], on_route: Callable[[Any, Mapping[str, Any]], Any]) -> None:
        self._on_route = on_route
        self._last_id = 0
        self._waiting: Dict[int, Tuple[str, Any, Optional[Callable[[Any, Optional[Error]], None]]]] = {}
        #: Requests that have not been sent yet, because too many others wait for their answer.
        self._held: Deque[Tuple[int, bytes]] = deque()
        self._in_flight = 0
        self.routes: Dict[Tuple[str, str], List[Callable[..., Any]]] = {}
        #: By page: what went wrong outside of any request, until a call tells it.
        self.failures: List[Tuple[str, BaseException]] = []
        #: Pages that are being closed. Nobody is asked about their requests any more.
        self.closing: Set[str] = set()
        #: By page: the route whose handler ran last.
        self.asked: Dict[str, Any] = {}
        self.is_closing = False
        self.error: Optional[Error] = None
        #: Called once the process has ended.
        self.on_end: Callable[[], None] = lambda: None
        #: Those of the answer to `initialize`.
        self.limits: Mapping[str, int] = {}
        self._nonsense = ""
        self._tail = b""
        #: Has a result once the process has ended.
        self.gone = self._new_reply()
        self._outbox: "queue.SimpleQueue[Optional[bytes]]" = queue.SimpleQueue()
        try:
            self.process = subprocess.Popen(
                [*command, "--pipe"], bufsize=0, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=_CREATION_FLAGS
            )
        except OSError as error:
            raise Error(f"loupe did not start: {command[0]}: {error}", "LoupeNotFound") from error
        self._stderr_thread = self._start_thread(self._read_stderr)
        self._start_thread(self._read)
        self._start_thread(self._write)

    # Differs between the flavours.

    def _new_reply(self) -> Any:
        raise NotImplementedError

    def _deliver(self, line: Optional[bytes]) -> None:
        """Has `_receive` called for a line in the right thread."""
        raise NotImplementedError

    def _run(self, answer: Any) -> None:
        raise NotImplementedError

    # Threads.

    @staticmethod
    def _start_thread(target: Callable[[], None]) -> threading.Thread:
        thread = threading.Thread(target=target, name="loupe", daemon=True)
        thread.start()
        return thread

    def _write(self) -> None:
        pipe = self.process.stdin
        assert pipe is not None
        try:
            while True:
                data = self._outbox.get()
                if data is None:
                    break
                rest = memoryview(data)
                while rest:
                    rest = rest[pipe.write(rest) or 0 :]
        except OSError:
            pass  # The process has ended, which `_read` notices.
        finally:
            pipe.close()

    def _read(self) -> None:
        pipe = self.process.stdout
        assert pipe is not None
        parts: List[bytes] = []
        with pipe:
            while True:
                chunk = pipe.read(1 << 18)
                if not chunk:
                    break
                first, *others = chunk.split(b"\n")
                parts.append(first)
                for part in others:
                    self._deliver(b"".join(parts))
                    parts = [part]
        self.process.wait()
        self._stderr_thread.join(1)  # A child that lives on could hold it open.
        self._deliver(None)

    def _read_stderr(self) -> None:
        pipe = self.process.stderr
        assert pipe is not None
        with pipe:
            while True:
                chunk = pipe.read(1 << 16)
                if not chunk:
                    break
                self._tail = (self._tail + chunk)[-_TAIL_BYTES:]

    # The thread of the caller.

    def send(self, method: str, params: Mapping[str, Any], on_reply: Optional[Callable[[Any, Optional[Error]], None]] = None) -> Any:
        """Gives something for `wait`, whose result is `(result, error)`."""
        if method != "route.decide":
            self._check_decided()
        if self.is_closing:
            raise Error(f"{method}: the browser has been closed", "ConnectionClosed")
        if self.error is not None:
            raise Error(f"{method}: {self.error.message}", self.error.kind)
        self._last_id += 1
        data = protocol.encode(self._last_id, method, params, self.limits)
        reply = self._new_reply()
        self._waiting[self._last_id] = (method, reply, on_reply)
        if method == "route.decide":
            self._outbox.put(data)
        else:
            self._held.append((self._last_id, data))
            self._flush()
        return reply

    def post(self, method: str, params: Mapping[str, Any]) -> None:
        """Sends a request whose answer does not matter, if anything can be sent."""
        if not self.is_closing and self.error is None:
            self.send(method, params)

    def discard(self, reply: Any, method: str, name: str) -> None:
        """Nobody waits for this answer any more. What the request makes, called `name`, is closed again with `method`."""

        def close(result: Any, error: Optional[Error]) -> None:
            if error is None:
                self.post(method, {name: result[name]})

        if reply.done():
            close(*reply.result())
        for id, (own_method, own, _) in self._waiting.items():
            if own is reply:
                self._waiting[id] = (own_method, own, close)

    def let_go(self, page: str) -> None:
        """Decides about the request that a page waits for, and from now on about all others."""
        self.closing.add(page)
        if page in self.asked:
            self.asked[page].drop()

    def forget(self, page: str) -> None:
        self.closing.discard(page)
        self.asked.pop(page, None)
        for key in [key for key in self.routes if key[0] == page]:
            del self.routes[key]

    def _check_decided(self) -> None:
        route = handled_route.get()
        if route is not None and route.connection is self and not route.is_decided:
            protocol.raise_undecided()

    def _flush(self) -> None:
        while self._held and self._in_flight < _MAX_IN_FLIGHT:
            self._in_flight += 1
            self._outbox.put(self._held.popleft()[1])

    def end(self, browser: str) -> None:
        """Closes the browser and ends the daemon. What was sent before is still done, for at most ten seconds."""
        if not self.is_closing and self.error is None:
            self._check_decided()
            held, self._held = self._held, deque()
            for id, _ in held:
                method = self._waiting[id][0]
                self._answer(id, None, Error(f"{method}: the browser has been closed before this was sent", "ConnectionClosed"))
            self._in_flight = 0  # There is room for the last two.
            if browser:
                self.send("browser.close", {"browser": browser})
            self.send("shutdown", {})
        self.is_closing = True
        self._outbox.put(None)

    def _receive(self, line: Optional[bytes]) -> None:
        if line is None:
            tail = self._tail.decode("utf-8", "replace").strip()
            text = self._nonsense or f"the loupe daemon has ended, with exit code {self.process.returncode}"
            self.error = Error(text + (f". Its last words:\n{tail}" if tail else ""), "DaemonExited")
            self._held.clear()
            for id in list(self._waiting):
                self._answer(id, None, self.error)
            self._outbox.put(None)
            self.on_end()
            self.gone.set_result(True)
            return
        try:
            message = json.loads(line)
            if "method" in message:
                self._notice(message["method"], message["params"])
                return
            id, error = message["id"], message.get("error")
            # Without an id, it is about the oldest one: they are answered in order.
            if id is None:
                id = next(own for own, (method, _, _) in self._waiting.items() if method != "route.decide")
            method = self._waiting[id][0]
            if method == "initialize" and not error:
                self.limits = message["result"]["limits"]
            self._answer(id, message.get("result"), protocol.to_error(method, error) if error else None)
            if method != "route.decide":
                self._in_flight -= 1
                self._flush()
        except (ValueError, KeyError, TypeError, StopIteration):
            self._nonsense = self._nonsense or f"{self.process.args!r} does not speak the protocol of loupe: {line[:200]!r}"
            self.process.kill()

    def _answer(self, id: int, result: Any, error: Optional[Error]) -> None:
        _, reply, on_reply = self._waiting.pop(id)
        if on_reply is not None:
            on_reply(result, error)
        if not reply.done():
            reply.set_result((result, error))

    def _notice(self, method: str, params: Mapping[str, Any]) -> None:
        if self.is_closing:
            return  # The daemon goes on by itself, as its input has ended.
        if method == "route.request":
            self._run(self._on_route(self, params))
        elif method == "route.failed":
            text = f"the request for {params['url']} was aborted, because its route had no decision: {params['kind']}"
            self.failures.append((params["page"], Error(text, "RouteUndecided")))

    def check(self, page: Optional[str], error: Optional[Error] = None) -> None:
        """Raises what went wrong outside of a request, if any, or else the error of the request."""
        for index, (owner, failure) in enumerate(self.failures):
            if page is not None and owner != page and not self.tells_any:
                continue
            if error is not None and getattr(failure, "kind", "") in protocol.LOST:
                continue  # Has its turn at the next call.
            del self.failures[index]
            if failure.__cause__ is None:
                failure.__cause__ = error
            raise failure
        if error is not None:
            raise error


class SyncConnection(Connection):
    """Handles what the daemon says while the caller waits for something."""

    tells_any = True

    def __init__(self, command: List[str], on_route: Callable[[Any, Mapping[str, Any]], Any]) -> None:
        self._inbox: "queue.SimpleQueue[Optional[bytes]]" = queue.SimpleQueue()
        super().__init__(command, on_route)

    def _new_reply(self) -> "Future[Any]":
        return Future()

    def _deliver(self, line: Optional[bytes]) -> None:
        self._inbox.put(line)

    def _run(self, answer: Any) -> None:
        pass  # It has already run.

    def wait(self, reply: "Future[Any]", timeout: Optional[float] = None) -> Any:
        """The result, or None after `timeout` seconds."""
        until = None if timeout is None else time.monotonic() + timeout
        while not reply.done():
            left = 0.5 if until is None else min(0.5, until - time.monotonic())
            if left <= 0:
                return None
            try:
                line = self._inbox.get(timeout=left)  # Not longer, for Ctrl+C on Windows.
            except queue.Empty:
                continue
            self._receive(line)
        return reply.result()

    def sleep(self, seconds: float) -> None:
        self.wait(Future(), seconds)

    def see_through(self, work: Callable[[], None]) -> None:
        work()

    def settle(self, result: Any) -> None:
        if inspect.isawaitable(result):
            getattr(result, "close", lambda: None)()
            raise protocol.invalid("a route handler of loupe.sync_api cannot be async")


class AsyncConnection(Connection):
    """Handles what the daemon says in the event loop."""

    def __init__(self, command: List[str], on_route: Callable[[Any, Mapping[str, Any]], Any]) -> None:
        self._loop = asyncio.get_running_loop()
        self._tasks: Set["asyncio.Task[Any]"] = set()
        self._last_work: Optional["asyncio.Task[None]"] = None
        super().__init__(command, on_route)

    def _new_reply(self) -> "asyncio.Future[Any]":
        return self._loop.create_future()

    def _deliver(self, line: Optional[bytes]) -> None:
        try:
            self._loop.call_soon_threadsafe(self._receive, line)
        except RuntimeError:
            pass  # The loop was closed, and nobody waits.

    def _run(self, answer: Any) -> None:
        task = self._loop.create_task(answer)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    async def wait(self, reply: "asyncio.Future[Any]", timeout: Optional[float] = None) -> Any:
        """The result, or None after `timeout` seconds. Can be canceled without harm to `reply`."""
        await asyncio.wait([reply], timeout=timeout)
        return reply.result() if reply.done() else None

    async def sleep(self, seconds: float) -> None:
        await asyncio.sleep(seconds)

    async def see_through(self, work: Callable[[], Coroutine[Any, Any, None]]) -> None:
        """Does the last work, which goes on when the caller is canceled. Whoever comes meanwhile waits for the same."""
        if self._last_work is None or self._last_work.done():
            self._last_work = self._loop.create_task(work())
        await asyncio.shield(self._last_work)

    async def settle(self, result: Any) -> None:
        if inspect.isawaitable(result):
            await result
