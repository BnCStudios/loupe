"""Stands in for `loupe --pipe`, and is as strict as docs/protocol.md.

    python mock_loupe.py LOG SCRIPT --pipe

Writes each request that it gets into LOG, one JSON in each line. SCRIPT is a JSON object, or the file with it, with what to do for some
methods instead of answering well. Each has a list of steps, used up one by one:

    {"result": ...}                       answers with this
    {"error": [KIND, DETAIL]}             or with this error
    {"null_id": [KIND, DETAIL]}           or with this error and no id
    {"raw": TEXT}                         or with this text
    {"exit": CODE, "stderr": TEXT}        or ends without an answer
    {"sleep": SECONDS, "stderr": TEXT}    does this first
    {"wait_for": COUNT}                   reads so many requests more first, to see that they do not wait for the answer
    {"routes": [{...}], "failed": KIND}   asks about these requests first, and with `failed` does not wait for the decision
    {"pieces": true}                      writes the answer in small pieces
"""

import json
import os
import sys
import threading
import time

REASONS = (
    "Failed Aborted TimedOut AccessDenied ConnectionClosed ConnectionReset ConnectionRefused ConnectionAborted "
    "ConnectionFailed NameNotResolved InternetDisconnected AddressUnreachable BlockedByClient BlockedByResponse"
).split()


class Invalid(Exception):
    pass


# Checks of one value. A field in brackets is optional.


def text(value):
    if not isinstance(value, str):
        raise Invalid("expected a string")


def boolean(value):
    if not isinstance(value, bool):
        raise Invalid("expected a boolean")


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise Invalid("expected a number")


def whole(least, most):
    def check(value):
        if isinstance(value, bool) or not isinstance(value, int) or not least <= value <= most:
            raise Invalid("expected a whole number that fits, not %r" % (value,))

    return check


def one_of(*names):
    def check(value):
        if value not in names or not isinstance(value, str):
            raise Invalid("expected one of %s, not %r" % (names, value))

    return check


def anything(value):
    pass


def every(check):
    def check_all(value):
        if not isinstance(value, list):
            raise Invalid("expected an array")
        for item in value:
            check(item)

    return check_all


def fields(**checks):
    optional = {name[:-1] for name in checks if name.endswith("_")}
    checks = {name.rstrip("_"): check for name, check in checks.items()}

    def check(value):
        if not isinstance(value, dict):
            raise Invalid("expected an object")
        for name in value:
            if name not in checks:
                raise Invalid("unknown field %r" % name)
        for name, own in checks.items():
            if value.get(name) is not None:
                try:
                    own(value[name])
                except Invalid as error:
                    raise Invalid("%s: %s" % (name, error))
            elif name not in optional:
                raise Invalid("%s: missing" % name)

    return check


def union(**checks):
    def check(value):
        if not isinstance(value, dict) or len(value) != 1 or next(iter(value)) not in checks:
            raise Invalid("expected an object with one of %s" % sorted(checks))
        name = next(iter(value))
        checks[name](value[name])

    return check


def locator(value):
    fields(css_=text, role_=text, name_=text, text_=text, label_=text, testId_=text, exact_=boolean, first_=boolean, last_=boolean, nth_=U32)(value)
    if sum(name in value for name in ("css", "role", "text", "label", "testId")) != 1:
        raise Invalid("needs exactly one selector")
    if sum(name in value for name in ("first", "last", "nth")) > 1:
        raise Invalid("takes only one of first, last and nth")
    if "name" in value and "role" not in value or "exact" in value and ("css" in value or "testId" in value):
        raise Invalid("this does not go together")


def script():
    def check(value):
        fields(page=text, expression_=text, function_=text, arg_=anything, timeoutMs_=MS)(value)
        if ("expression" in value) == ("function" in value) or "arg" in value and "function" not in value:
            raise Invalid("needs either expression or function")

    return check


def route(value):
    fields(page=text, pattern=text, decision_=decision, callback_=boolean, timeoutMs_=MS)(value)
    if bool(value.get("callback")) == ("decision" in value):
        raise Invalid("needs either a decision or a callback")


def body(name, **more):
    own = fields(**{name + "_": text, name + "Base64_": text}, **more)

    def check(value):
        own(value)
        if name in value and name + "Base64" in value:
            raise Invalid("a body is either text or Base64")

    return check


U32 = whole(0, 2**32 - 1)
MS = whole(1, 2**32 - 1)
STATE = one_of("attached", "detached", "visible", "hidden")
HEADERS = every(fields(name=text, value=text))
COOKIES = every(
    fields(name=text, value=text, url_=text, domain_=text, path_=text, expires_=number, httpOnly_=boolean, secure_=boolean, sameSite_=one_of("Strict", "Lax", "None"))
)
STORAGE = fields(cookies_=COOKIES, origins_=every(fields(origin=text, localStorage_=every(fields(name=text, value=text)))))
decision = union(
    fulfill=body("body", status_=whole(200, 599), headers_=HEADERS, contentType_=text),
    **{"continue": body("postData", url_=text, method_=text, headers_=HEADERS)},
    abort=one_of(*REASONS),
)
on_page = fields(page=text, timeoutMs_=MS)
on_locator = fields(page=text, locator=locator, timeoutMs_=MS)

METHODS = {
    "initialize": (fields(protocolVersion=whole(1, 2**32 - 1), client_=fields(name=text, version_=text)), {"protocolVersion": 1, "version": "0.1.0", "limits": {"lineBytes": 4194304, "depth": 128}}),
    "shutdown": (fields(), None),
    "browser.launch": (
        fields(executable_=text, args_=every(text), transport_=one_of("websocket", "pipe"), hasNoSandbox_=boolean, profileParent_=text, timeoutMs_=MS),
        {"browser": "b1"},
    ),
    "browser.connectOverCDP": (fields(endpoint=text, timeoutMs_=MS), {"browser": "b1"}),
    "browser.newContext": (fields(browser=text, storageState_=STORAGE), {"context": "c1"}),
    "browser.defaultContext": (fields(browser=text), {"context": "c0"}),
    "browser.close": (fields(browser=text), None),
    "context.newPage": (fields(context=text), {"page": "p1"}),
    "context.close": (fields(context=text), None),
    "context.cookies": (fields(context=text), {"cookies": [{"name": "a", "value": "b", "domain": "x.test", "path": "/", "url": None, "expires": -1}]}),
    "context.addCookies": (fields(context=text, cookies=COOKIES), None),
    "context.clearCookies": (fields(context=text), None),
    "context.storageState": (
        fields(context=text, origins_=every(text)),
        {"cookies": [{"name": "a", "value": "b", "url": None}], "origins": [{"origin": "http://x.test", "localStorage": []}]},
    ),
    "page.goto": (fields(page=text, url=text, waitUntil_=one_of("load", "domcontentloaded"), timeoutMs_=MS), None),
    "page.evaluate": (script(), {"value": 42}),
    "page.screenshot": (on_page, {"format": "png", "data": "iVBORw=="}),
    "page.failureScreenshot": (fields(page=text, reason=text, locator_=locator, timeoutMs_=MS), {"format": "png", "data": "iVBORw=="}),
    "page.setViewport": (fields(page=text, width=U32, height=U32, deviceScaleFactor_=number, timeoutMs_=MS), None),
    "page.url": (on_page, None),
    "page.title": (on_page, {"title": "the title"}),
    "page.content": (on_page, {"content": "<html></html>"}),
    "page.waitForSelector": (fields(page=text, selector=text, state_=STATE, timeoutMs_=MS), None),
    "page.waitForURL": (fields(page=text, url=text, timeoutMs_=MS), None),
    "page.waitForFunction": (script(), None),
    "page.close": (on_page, None),
    "locator.click": (on_locator, None),
    "locator.check": (on_locator, None),
    "locator.uncheck": (on_locator, None),
    "locator.fill": (fields(page=text, locator=locator, value=text, timeoutMs_=MS), None),
    "locator.press": (fields(page=text, locator=locator, key=text, timeoutMs_=MS), None),
    "locator.selectOption": (fields(page=text, locator=locator, values=every(text), timeoutMs_=MS), None),
    "locator.waitFor": (fields(page=text, locator=locator, state_=STATE, timeoutMs_=MS), None),
    "locator.textContent": (on_locator, {"text": "some  text"}),
    "locator.inputValue": (on_locator, {"value": "some value"}),
    "locator.isVisible": (on_locator, {"visible": True}),
    "locator.count": (on_locator, {"count": 3}),
    "expect.visible": (on_locator, None),
    "expect.hidden": (on_locator, None),
    "expect.text": (fields(page=text, locator=locator, expected=union(exact=text, contains=text), timeoutMs_=MS), None),
    "expect.value": (fields(page=text, locator=locator, expected=text, timeoutMs_=MS), None),
    "expect.url": (fields(page=text, url=text, timeoutMs_=MS), None),
    "page.route": (route, None),
    "page.unroute": (fields(page=text, pattern=text), {"removed": 1}),
    "route.decide": (fields(request=text, decision=decision), None),
}

log_path, script_text = sys.argv[1:3]
assert sys.argv[3:] == ["--pipe"], sys.argv
steps = json.loads(script_text if script_text.startswith("{") else open(script_text, encoding="utf-8").read())
log = open(log_path, "a", encoding="utf-8", newline="\n")
deferred = []
state = {"url": "about:blank", "routes": 0, "is_initialized": False}


def note(**entry):
    log.write(json.dumps(entry) + "\n")
    log.flush()


def write(data, pieces=False):
    data = data.encode("utf-8") + b"\n"
    size = max(1, len(data) // 7) if pieces else len(data)
    for at in range(0, len(data), size):
        sys.stdout.buffer.write(data[at : at + size])
        sys.stdout.buffer.flush()
        if pieces:
            time.sleep(0.01)


def send(message, pieces=False):
    write(json.dumps({"jsonrpc": "2.0", **message}), pieces)


def fail(id, code, kind, detail):
    send({"id": id, "error": {"code": code, "message": "%s: %s" % (kind, detail), "data": {"kind": kind, "detail": detail}}})


def read():
    """The next request that is right. Answers the others."""
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            note(end=True)
            sys.exit(0)
        request = json.loads(line.decode("utf-8"))
        note(**request)
        if set(request) - {"params"} != {"jsonrpc", "id", "method"} or request["jsonrpc"] != "2.0" or type(request["id"]) not in (int, str):
            fail(None, -32600, "InvalidRequest", "not a request")
        elif request["method"] not in METHODS:
            fail(request["id"], -32601, "MethodNotFound", request["method"])
        else:
            try:
                METHODS[request["method"]][0](request.get("params", {}))
                return request
            except Invalid as error:
                fail(request["id"], -32602, "InvalidParams", "params: %s" % error)


def ask(page, own, failed):
    state["routes"] += 1
    name = "r%d" % state["routes"]
    known = {"page": page, "request": name, "pattern": "**", "url": "http://x.test/", "method": "GET", "resourceType": "Fetch", "headers": [], "postData": None, "postDataBase64": None}
    send({"method": "route.request", "params": {**known, **own}})
    known.update(own)
    timer = threading.Timer(5, lambda: os._exit(99))  # A client that waits for itself should not do so forever.
    timer.daemon = True
    timer.start()
    while not failed:
        request = read()
        if request["method"] != "route.decide":
            deferred.append(request)
            if len(deferred) > 256:
                failed = "TooManyRequests"
        elif request["params"]["request"] != name:
            fail(request["id"], -32000, "UnknownRouteRequest", request["params"]["request"])
        else:
            timer.cancel()
            send({"id": request["id"], "result": None})
            return
    timer.cancel()
    send({"method": "route.failed", "params": {"page": page, "request": name, "url": known["url"], "kind": failed}})


def answer(request):
    method, params, id = request["method"], request.get("params", {}), request["id"]
    if not state["is_initialized"] and method != "initialize":
        return fail(id, -32000, "NotInitialized", "send initialize first")
    state["is_initialized"] = True
    if method == "route.decide":
        return fail(id, -32000, "UnknownRouteRequest", params["request"])
    step = steps[method].pop(0) if steps.get(method) else {}
    if step.get("stderr"):
        sys.stderr.write(step["stderr"])
        sys.stderr.flush()
    time.sleep(step.get("sleep", 0))
    for _ in range(step.get("wait_for", 0)):
        deferred.append(read())
    for own in step.get("routes", []):
        ask(params["page"], own, step.get("failed"))
    if "exit" in step:
        sys.exit(step["exit"])
    if method == "page.goto" and "error" not in step:
        state["url"] = params["url"]
    if "error" in step:
        fail(id, -32000, *step["error"])
    elif "null_id" in step:
        fail(None, -32700, *step["null_id"])
    elif "raw" in step:
        write(step["raw"])
    else:
        result = {"url": state["url"]} if method == "page.url" else METHODS[method][1]
        send({"id": id, "result": step.get("result", result)}, step.get("pieces"))
    if method == "shutdown":
        sys.exit(0)


while True:
    answer(deferred.pop(0) if deferred else read())
