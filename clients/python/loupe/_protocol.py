"""What both flavours share and what needs no I/O: errors, options, and the way things look on the wire."""

from __future__ import annotations

import base64
import inspect
import json
import math
import mimetypes
import os
import re
import shutil
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, Mapping, NoReturn, Optional, Pattern, Sequence, Tuple, Union
from urllib.parse import urljoin

VERSION = "0.1.0"
PROTOCOL_VERSION = 1
#: Largest `timeoutMs` of the protocol, about 49 days. Stands for no limit.
MAX_MS = 2**32 - 1
DEFAULT_MS = 30_000
#: What the daemon tells once, to whichever request comes next.
LOST = ("EventsLost", "RouteFailed")
#: Errors in a route handler that only say that somebody has closed everything.
GONE = ("UnknownRouteRequest", "UnknownHandle", "PageClosed", "ConnectionClosed", "DaemonExited")

StrPath = Union[str, "os.PathLike[str]"]
Command = Union[StrPath, Sequence[StrPath]]
UrlMatch = Union[str, Pattern[str], Callable[[str], bool]]


class Error(Exception):
    """`kind` is for programs: one of `docs/protocol.md`, or `Unsupported`, `InvalidArgument`, `LoupeNotFound`,
    `DaemonExited`, `RouteUndecided` or `RouteHandled` from this client. `detail` and `message` are for people."""

    def __init__(self, message: str, kind: str = "", detail: str = "") -> None:
        super().__init__(message)
        self.message = message
        self.kind = kind
        self.detail = detail or message
        #: A PNG file, if the launch asked for `failure_screenshots` and one could be taken.
        self.screenshot: Optional[bytes] = None


class TimeoutError(Error):
    """Something did not happen in time."""


class ExpectationError(AssertionError):
    """An expectation that fails, with a `screenshot` as an `Error` has it."""

    screenshot: Optional[bytes] = None


_TIMEOUTS = ("Timeout", "ElementNotFound", "ElementNotClickable", "ElementNotReady")


def to_error(method: str, wire: Mapping[str, Any]) -> Error:
    data = wire.get("data") or {}
    kind, detail = data.get("kind", ""), data.get("detail", "")
    text = wire.get("message") or kind
    if kind == "AmbiguousLocator":
        text = "strict mode violation: " + detail
    return (TimeoutError if kind in _TIMEOUTS else Error)(f"{method}: {text}", kind, detail)


def unsupported(what: str) -> Error:
    return Error(f"{what} is not supported by the loupe client", "Unsupported")


def invalid(what: str) -> Error:
    return Error(what, "InvalidArgument")


def reject(method: str, options: Mapping[str, Any]) -> None:
    for name in options:
        raise unsupported(f"{method}: the option {name!r}")


def to_text(what: str, value: Any) -> str:
    if isinstance(value, str):
        return value
    if isinstance(value, re.Pattern):
        raise unsupported(f"{what}: a regular expression")
    raise invalid(f"{what}: expected a string, not {value!r}")


def to_ms(timeout: Optional[float], default: float) -> int:
    value = default if timeout is None else timeout
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not value >= 0:
        raise invalid(f"timeout: expected milliseconds, not {value!r}")
    return math.ceil(value) if 0 < value < MAX_MS else MAX_MS


def encode(id: int, method: str, params: Mapping[str, Any], limits: Mapping[str, int] = {}) -> bytes:
    """The daemon cannot say which request had a line that is over its limits, so it must not get one."""
    try:
        text = json.dumps({"jsonrpc": "2.0", "id": id, "method": method, "params": params}, ensure_ascii=False, allow_nan=False)
        data = text.encode("utf-8")
    except (TypeError, ValueError, RecursionError) as error:
        raise invalid(f"{method}: this cannot be sent as JSON: {error}") from error
    if len(data) > limits.get("lineBytes", math.inf):
        raise invalid(f"{method}: the request is longer than {limits['lineBytes']} bytes")
    if _depth(text) > limits.get("depth", math.inf):
        raise invalid(f"{method}: the value is nested deeper than {limits['depth']}")
    return data + b"\n"


def _depth(text: str) -> int:
    """How deep a JSON text is nested."""
    # Without its escapes, a string needs no group that repeats, for which `re` would keep a hundred bytes each time.
    text = text.replace("\\\\", "").replace('\\"', "")
    depth = deepest = 0
    for part in re.finditer(r'"[^"]*"|[\[{]|[\]}]', text):
        char = text[part.start()]
        if char in "[{":
            depth += 1
            deepest = max(deepest, depth)
        elif char in "]}":
            depth -= 1
    return deepest


def to_command(loupe_path: Optional[Command]) -> List[str]:
    if loupe_path is not None and not isinstance(loupe_path, (str, os.PathLike)):
        return [os.fspath(part) for part in loupe_path]
    path = loupe_path or os.environ.get("LOUPE_BIN") or shutil.which("loupe")
    if not path:
        raise Error("there is no loupe: pass loupe_path to launch(), set LOUPE_BIN, or put loupe into PATH", "LoupeNotFound")
    return [os.fspath(path)]


# Strings in selectors and scripts


def _string_end(text: str, start: int) -> int:
    """Where the string ends whose quote is at `start`, or -1. For a group that repeats, `re` would keep a hundred bytes each time."""
    end = start
    while True:
        end = text.find(text[start], end + 1)
        if end == -1:
            return -1
        escapes = end
        while text[escapes - 1] == "\\":
            escapes -= 1
        if (end - escapes) % 2 == 0:
            return end + 1


def _find(pattern: Pattern[str], text: str) -> Iterator[Tuple[int, int]]:
    """Where the matches start and end. A quote stands for its whole string, and for nothing without an end."""
    at = 0
    while True:
        part = pattern.search(text, at)
        if part is None:
            return
        start, at = part.span()
        if text[start] in "\"'`":
            end = _string_end(text, start)
            if end == -1:
                continue
            at = end
        yield start, at


# Locators

_QUOTE = re.compile("[\"']")
_ENGINE = re.compile(r"([\w:-]+)\s*=")
_NOT_CSS = re.compile(r":(?:has-text|text|text-is|text-matches|visible|nth-match|light|near|above|below|left-of|right-of)(?![\w-])")


def to_locator(selector: str) -> Dict[str, Any]:
    """A selector is CSS, unless it starts with `text=`, `data-testid=` or a quote."""
    text = to_text("selector", selector).strip()
    strings = list(_find(_QUOTE, text))
    ends = [0, *(end for _, end in strings)]
    bare = "''".join(text[end:start] for end, (start, _) in zip(ends, [*strings, (len(text), 0)]))
    if ">>" in bare:
        raise unsupported(f"the chain of selectors {selector!r}")
    engine = _ENGINE.match(text)
    if engine and engine[1] not in ("css", "text", "data-testid"):
        raise unsupported(f"the selector engine {engine[1]!r} in {selector!r}")
    if text.lstrip("(").startswith(("//", "..")):
        raise unsupported(f"the XPath selector {selector!r}")
    body = text[engine.end() :].strip() if engine else text
    if engine and engine[1] == "data-testid":
        return {"testId": body}
    if (engine and engine[1] == "text") or (strings and strings[0][0] == 0):
        if re.fullmatch(r"/.*/[a-z]*", body, re.S):
            raise unsupported(f"the regular expression in {selector!r}")
        if body[:1] in ("'", '"') and _string_end(body, 0) == len(body):
            return {"text": re.sub(r"\\(.)", r"\1", body[1:-1], flags=re.S), "exact": True}
        return {"text": body}
    pseudo = _NOT_CSS.search(bare)
    if pseudo:
        raise unsupported(f"{pseudo[0]!r} in the selector {selector!r}")
    return {"css": body}


def named(kind: str, text: Any, exact: Optional[bool]) -> Dict[str, Any]:
    return {kind: to_text(kind, text), **({"exact": True} if exact else {})}


# Scripts


def to_script(source: str, arg: Any) -> Dict[str, Any]:
    """Text of a function is called with `arg`, and anything else is an expression."""
    text = to_text("expression", source)
    if is_function(text):
        return {"function": text.rstrip("; \t\r\n"), **({} if arg is None else {"arg": arg})}
    if arg is not None:
        raise invalid("arg: only goes with a function, such as '(arg) => ...'")
    return {"expression": text}


def is_function(source: str) -> bool:
    text = re.sub(r"\A(?:\s+|//[^\n]*(?:\n|\Z)|/\*.*?\*/)+", "", source, flags=re.S)
    if re.match(r"(?:async\s+)?function\b|(?:async\s+)?[\w$]+\s*=>", text):
        return True
    text = re.sub(r"\Aasync\s*(?=\()", "", text)
    if not text.startswith("("):
        return False
    end = _closing(text)
    rest = text[end:].strip("; \t\r\n")
    return rest.startswith("=>") or (rest == "" and is_function(text[1 : end - 1]))


_MARK = re.compile(r"[\"'`()]|/\*.*?\*/|//[^\n]*", re.S)


def _closing(text: str) -> int:
    """Where the bracket that `text` starts with is closed again."""
    depth = 0
    for start, end in _find(_MARK, text):
        depth += {"(": 1, ")": -1}.get(text[start], 0)
        if depth == 0:
            return end
    return len(text)


# Addresses and texts


def resolve(base_url: Optional[str], url: str) -> str:
    """An address or a glob, made whole. As in a browser, a bare host gets its slash."""
    if base_url and not url.startswith(("*", "{")):
        url = urljoin(base_url, url)
    return url + "/" if re.fullmatch(r"https?://[^/?#*{}]+", url) else url


def glob_matches(pattern: str, url: str) -> bool:
    """As the daemon does: `*` is anything but `/`, `**` is anything, and `{a,b}` is one of these."""
    groups, opened = [], []
    for at, char in enumerate(pattern):
        if char == "{":
            opened.append(at)
        elif char == "}" and opened:
            groups.append((opened.pop(), at))
    marks = {at: mark for start, end in groups for at, mark in ((start, "(?:"), (end, ")"))}
    out, at = "", 0
    while at < len(pattern):
        size = 1
        if pattern.startswith("**", at):
            out, size = out + ".*", 2
        elif pattern[at] == "*":
            out += "[^/]*"
        elif pattern[at] == "," and any(start < at < end for start, end in groups):
            out += "|"
        else:
            out += marks.get(at) or re.escape(pattern[at])
        at += size
    return re.fullmatch(out, url, re.S) is not None


def url_matches(expected: UrlMatch, url: str) -> bool:
    if isinstance(expected, str):
        return glob_matches(expected, url)
    return bool(expected.search(url) if isinstance(expected, re.Pattern) else expected(url))


_SPACE = "\t-\r \xa0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"  # That of JavaScript.


def text_matches(expected: Union[str, Pattern[str]], text: str, is_part: bool) -> bool:
    if isinstance(expected, re.Pattern):
        return expected.search(text) is not None
    own, wanted = (re.sub(f"[{_SPACE}]+", " ", part).strip(" ") for part in (text, expected))
    return wanted in own if is_part else wanted == own


# Cookies and storage

_COOKIE = ("name", "value", "url", "domain", "path", "expires", "httpOnly", "secure", "sameSite")


def to_cookies(cookies: Sequence[Mapping[str, Any]]) -> List[Dict[str, Any]]:
    """Without fields that are None, on the way to the daemon and back."""
    out = [{name: value for name, value in cookie.items() if value is not None} for cookie in cookies]
    for name in (name for cookie in out for name in cookie if name not in _COOKIE):
        raise unsupported(f"the field {name!r} of a cookie")
    return out


def to_storage_state(state: Union[Mapping[str, Any], StrPath]) -> Dict[str, Any]:
    own: Mapping[str, Any] = state if isinstance(state, Mapping) else json.loads(Path(state).read_text("utf-8"))
    origins = []
    for origin in own.get("origins", []):
        for name in (name for name in origin if name not in ("origin", "localStorage") and origin[name]):
            raise unsupported(f"{name!r} in a storage state")
        origins.append({"origin": origin["origin"], "localStorage": origin.get("localStorage", [])})
    return {"cookies": to_cookies(own.get("cookies", [])), "origins": origins}


# Routes

_REASONS = (
    "Failed Aborted TimedOut AccessDenied ConnectionClosed ConnectionReset ConnectionRefused ConnectionAborted "
    "ConnectionFailed NameNotResolved InternetDisconnected AddressUnreachable BlockedByClient BlockedByResponse"
).split()
ABORT_REASONS = {reason.lower(): reason for reason in _REASONS}


def to_abort(error_code: Optional[str]) -> Dict[str, Any]:
    reason = ABORT_REASONS.get(error_code or "failed")
    if reason is None:
        raise invalid(f"route.abort: there is no error code {error_code!r}, only {', '.join(ABORT_REASONS)}")
    return {"abort": reason}


def to_fulfill(
    status: Optional[int],
    headers: Optional[Mapping[str, str]],
    content_type: Optional[str],
    body: Union[str, bytes, None],
    json_value: Any,
    path: Optional[StrPath],
) -> Dict[str, Any]:
    if sum(own is not None for own in (body, json_value, path)) > 1:
        raise invalid("route.fulfill: takes only one of body, json and path")
    has_type = content_type is not None or any(name.lower() == "content-type" for name in headers or {})
    if json_value is not None:
        body = json.dumps(json_value)
        content_type = content_type if has_type else "application/json"
    elif path is not None:
        body = Path(path).read_bytes()
        content_type = content_type if has_type else mimetypes.guess_type(str(path))[0] or "application/octet-stream"
    return {"fulfill": _given(status=status, headers=_to_headers(headers), contentType=content_type, **_to_body("body", body))}


def to_continue(url: Optional[str], method: Optional[str], headers: Optional[Mapping[str, str]], post_data: Any) -> Dict[str, Any]:
    if post_data is not None and not isinstance(post_data, (str, bytes)):
        post_data = json.dumps(post_data)
    return {"continue": _given(url=url, method=method, headers=_to_headers(headers), **_to_body("postData", post_data))}


def _given(**fields: Any) -> Dict[str, Any]:
    return {name: value for name, value in fields.items() if value is not None}


def _to_headers(headers: Optional[Mapping[str, str]]) -> Optional[List[Dict[str, str]]]:
    return None if headers is None else [{"name": name, "value": value} for name, value in headers.items()]


def _to_body(name: str, body: Union[str, bytes, None]) -> Dict[str, Any]:
    return {name + "Base64": base64.b64encode(body).decode("ascii")} if isinstance(body, bytes) else {name: body}


def wants_request(handler: Callable[..., Any]) -> bool:
    """Whether a route handler is `handler(route, request)` rather than `handler(route)`."""
    try:
        parameters = list(inspect.signature(handler).parameters.values())
    except (TypeError, ValueError):
        return False
    if any(own.kind == own.VAR_POSITIONAL for own in parameters):
        return True
    places = [own for own in parameters if own.kind in (own.POSITIONAL_ONLY, own.POSITIONAL_OR_KEYWORD)]
    return len(places) > 1 and (places[1].default is places[1].empty or places[1].name == "request")


class Request:
    """A request that waits for the decision of a route."""

    def __init__(self, params: Mapping[str, Any]) -> None:
        self.url: str = params["url"]
        self.method: str = params["method"]
        #: In lower case, such as `document`, `script`, `xhr` or `fetch`.
        self.resource_type: str = params["resourceType"].lower()
        #: By their names in lower case.
        self.headers: Dict[str, str] = {}
        for header in params["headers"]:
            name = header["name"].lower()
            self.headers[name] = ", ".join([self.headers[name], header["value"]] if name in self.headers else [header["value"]])
        self._body: Tuple[Optional[str], Optional[str]] = (params["postData"], params["postDataBase64"])

    @property
    def post_data_buffer(self) -> Optional[bytes]:
        text, encoded = self._body
        return base64.b64decode(encoded) if encoded is not None else None if text is None else text.encode("utf-8")

    @property
    def post_data(self) -> Optional[str]:
        body = self.post_data_buffer
        return None if body is None else body.decode("utf-8")

    def __repr__(self) -> str:
        return f"<Request url={self.url!r} method={self.method!r}>"


def raise_undecided() -> NoReturn:
    raise Error(
        "a route handler cannot use the browser before it has called fulfill, continue_ or abort: "
        "loupe does nothing else until then (page.url works)",
        "RouteUndecided",
    )
