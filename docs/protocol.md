# The protocol of `loupe --pipe`

`loupe --pipe` lets programs in other languages use loupe. It speaks [JSON-RPC 2.0](https://www.jsonrpc.org/specification)
on stdin and stdout. This page is the whole contract, for version 1 of the protocol.

    > {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}
    < {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"version":"0.1.0","methods":[...],...}}
    > {"jsonrpc":"2.0","id":2,"method":"browser.launch","params":{}}
    < {"jsonrpc":"2.0","id":2,"result":{"browser":"b1"}}
    > {"jsonrpc":"2.0","id":3,"method":"browser.newContext","params":{"browser":"b1"}}
    < {"jsonrpc":"2.0","id":3,"result":{"context":"c1"}}
    > {"jsonrpc":"2.0","id":4,"method":"context.newPage","params":{"context":"c1"}}
    < {"jsonrpc":"2.0","id":4,"result":{"page":"p1"}}
    > {"jsonrpc":"2.0","id":5,"method":"page.goto","params":{"page":"p1","url":"https://example.com/"}}
    < {"jsonrpc":"2.0","id":5,"result":null}
    > {"jsonrpc":"2.0","id":6,"method":"shutdown"}
    < {"jsonrpc":"2.0","id":6,"result":null}

## Messages

- One line is one message, in UTF-8, and ends in `\n`. A `\r` before it and blank lines are ignored. Stdout has nothing
  but messages. Stderr is for people.
- A request has `jsonrpc`, `id`, `method` and, if the method takes any, `params` as an object. Nothing else is allowed.
- The `id` is a string or a whole number, and is needed. Requests without one are refused with the id `null`, although
  JSON-RPC would have them ignored.
- Batches are refused as one message.
- Parameters are strict: a field that is unknown, missing or of the wrong type is an error, and nothing is done.
  `null` stands for an optional field that is left out.
- Numbers keep their digits on the way through `arg` and `cdp.send`.
- A line has at most `limits.lineBytes` bytes. A longer one is skipped up to its newline and answered with one error.
  Objects and arrays are nested at most `limits.depth` deep.

## Order

Requests are answered one after the other, in the order they came. A client may send several without waiting. The
daemon reads up to `limits.queuedRequests` ahead, and after that the client waits in its write. There are two exceptions:

- `route.decide` is answered at once while a route waits for it, see [Routing](#routing).
- Notifications come at any time, also between a request and its answer.

A request cannot be cancelled. Give it a `timeoutMs`.

Between requests the daemon looks after all pages, so that timers, routes and dialogs go on. While one request
is worked on, only its page is looked after:

- A `page.goto` on one page does not wait for the routed requests of another one. These wait instead, and are answered
  when the `page.goto` is done, whether their route has a decision or asks the client.
- So a request on one page must not need something from another page that is routed or shows a dialog. It would wait
  until its own time is up.
- When the client has been asked about a request before the `page.goto` was read, its decision comes first. That is the one case
  in which one page holds up another, and `timeoutMs` of the route limits it.
- What the other pages have to say is kept meanwhile, but not without limit, see `EventsLost`.

## Start and end

The first request is `initialize`. Anything else before it fails with `NotInitialized`.

| Parameter | |
|---|---|
| `protocolVersion` | the newest version that the client knows, at least 1 |
| `client` | optional, `{"name", "version"}` |

The result has the `protocolVersion` to use, which is not newer than the one of the client, the `version` of loupe, all
`methods` and `notifications`, and the `limits`: `lineBytes`, `queuedRequests`, `deferredRequests`, `handles` and `depth`.

`shutdown` closes all browsers, answers, and ends the program. Requests after it are not answered.

The end of stdin does the same without an answer. Requests that came before it are still done, for at most ten seconds.
Then the one that is worked on fails with `Canceled`, and the others are dropped. A line that stdin ends in the middle
of is not acted upon. `SIGTERM`, `SIGINT` and `SIGHUP` end the daemon at once, and close the browsers too. Only when the
daemon is killed with `SIGKILL` may a browser stay behind.

## Handles

`b1`, `c1` and `p1` name a browser, a context and a page. Treat them as opaque. They are not used again after they were
closed, and then fail with `UnknownHandle`. Closing a browser closes its contexts, and closing a context closes its pages.

## Time limits

All times are in milliseconds, in fields that end in `Ms`, and have to be more than 0. Every request ends. `timeoutMs`
of `browser.launch` or `browser.connectOverCDP` is the limit for that and the default for all requests to its pages, 30000
unless given. Methods of a page or locator take a `timeoutMs` for this one request. A locator, an expectation or a wait for an address or an element
may take about ten seconds longer in all when the page is busy and does not answer, so that the error has the reason.

The limit is also there when the page has something to say all the time, and when the browser does not read what it is sent.
The request then fails with `Timeout`. If only a part of a command was sent by then, nothing can follow it, and later
requests for this browser fail with `ConnectionClosed`. Close it then, and start another one.

## Errors

    < {"jsonrpc":"2.0","id":7,"error":{"code":-32000,"message":"PageUnreachable: net::ERR_CONNECTION_REFUSED",
       "data":{"kind":"PageUnreachable","detail":"net::ERR_CONNECTION_REFUSED"}}}

`code` and `kind` are for programs. `detail` and `message` are for people and may change. `detail` may be empty.

| `code` | `kind` | |
|---|---|---|
| -32700 | `ParseError` | not JSON, not UTF-8, nested too deep, or cut off by the end of stdin |
| -32600 | `InvalidRequest`, `LineTooLong` | JSON, but not a request |
| -32601 | `MethodNotFound` | |
| -32602 | `InvalidParams` | `detail` says which one, such as `params.locator.nth: -1 does not fit` |
| -32000 | all below | the request was understood, and failed |

| `kind` with -32000 | |
|---|---|
| `Timeout` | took longer than `timeoutMs` |
| `AmbiguousLocator` | more than one element matches, and the locator does not pick one |
| `ElementNotFound` | nothing matched until the time was up |
| `ElementNotClickable` | it was there, but was hidden, disabled, covered or moving until the time was up |
| `ElementNotReady` | the same for `locator.fill`, `locator.press` and `locator.selectOption` |
| `PressInterrupted` | the press had begun, and then the element was replaced or changed, so that the rest of it was stopped. At once. Look at the page before trying again. |
| `OptionNotFound` | the `<select>` has no such option |
| `StateNotReached` | `locator.check` or `locator.uncheck` clicked, and it did not help |
| `WrongElement` | the element cannot do this, such as text into a button. At once. |
| `InvalidSelector`, `InvalidKey`, `InvalidValue` | a selector or role, a key, or a value for this element that cannot be. At once. |
| `ExpectationFailed` | from `expect.*`, with what was expected and what was there last |
| `ScriptFailed` | the script threw, `detail` has the exception |
| `PageUnreachable` | the address could not be loaded |
| `PageCrashed`, `PageClosed` | close the page and open another one |
| `EventsLost` | see below |
| `RouteFailed` | see below |
| `InvalidCookie`, `InvalidOrigin` | a cookie needs a `url`, or a `domain` and a `path`, and an origin is like `https://example.com` |
| `PatternTooLong` | a pattern of `page.route` has more than 4096 bytes |
| `BrowserRefused` | `detail` has the words of the browser |
| `BrowserNotFound` | from `browser.launch`: there is no such program, or none was found |
| `BrowserExited` | from `browser.launch`, with the last words of the browser |
| `PipeUnsupported` | the system has no pipes for `"transport": "pipe"` |
| `InvalidEndpoint`, `TlsUnsupported`, `EndpointRefused` | from `browser.connectOverCDP` |
| `ConnectionClosed` | the browser has gone |
| `UnexpectedReply` | the browser sent something that makes no sense |
| `ValueTooDeep` | the value from the browser is nested deeper than 256, or than `limits.depth` for `cdp.send` |
| `UnknownHandle`, `TooManyHandles` | |
| `UnknownRouteRequest` | `route.decide` for something that does not wait, or no longer |
| `NotInitialized`, `AlreadyInitialized`, `UnsupportedProtocol` | |
| `Canceled` | stdin has ended |
| `OutOfMemory` | |
| `Other` | `detail` starts with the name of the error in Zig |

Clients should expect kinds that are not in this list.

`EventsLost` and `RouteFailed` are about the page and not about the request that gets them:

- **`EventsLost`**: while other pages were used, this one had more to say than is kept (4096 events or 16 MiB), and something
  was dropped that it cannot do without: a routed request, a dialog, or that it has loaded. The same goes for something
  that there was no memory for, or that made no sense. A routed request that was
  dropped is never answered. So load the page again, and trust nothing that waits in it.
- **`RouteFailed`**: a route could not give an answer, for example because there was no memory left. Its request was aborted, and
  `detail` has the address and the reason. Other routes go on. A client that does not decide in time does not
  cause this error, but `route.failed`.

Each is told once, to the next request for the page or to the one that is worked on. The next one finds the page
as it is. In the first case nothing was done for the request, in the second it may have been done or not. So look at the
page before trying again something that must not happen twice. `page.close` never fails with them.

## Browsers

    > {"jsonrpc":"2.0","id":2,"method":"browser.launch","params":{"args":["--lang=de"],"timeoutMs":10000}}
    < {"jsonrpc":"2.0","id":2,"result":{"browser":"b1"}}

| Method | Parameters | Result |
|---|---|---|
| `browser.launch` | `executable?`, `args?`, `transport?`: `websocket` or `pipe`, `hasNoSandbox?`, `profileParent?`, `timeoutMs?` | `{browser}` |
| `browser.connectOverCDP` | `endpoint`, `timeoutMs?` | `{browser}` |
| `browser.newContext` | `browser`, `storageState?` | `{context}` |
| `browser.defaultContext` | `browser` | `{context}` |
| `browser.close` | `browser` | `null` |
| `probe.run` | `browser`, `timeoutMs?` for each call | the report of `loupe probe --json` |

Without `executable`, `CHROME`, `PATH` and the usual places are searched. `hasNoSandbox` is needed as root and in some
containers, and only right for pages that you trust. The profile is made in `profileParent`, by default the directory for
temporary files, and is removed when the browser is closed. `endpoint` is `http://127.0.0.1:9222` or the `ws://` address of
a browser, and `browser.close` leaves such a browser running, without the contexts that were made here.

With the `websocket` transport the browser listens on a port that every program of this machine can connect to. With `pipe`
nobody else can, but not every system has it (`PipeUnsupported`).

`browser.defaultContext` gives the context that the browser started with. For a browser that already runs it has the cookies
of its user, who sees what happens there. The same handle comes back until it is closed. Closing it closes the pages that
were opened through it, and keeps the cookies.

## Contexts

Pages of one context share cookies and storage.

    > {"jsonrpc":"2.0","id":8,"method":"context.addCookies","params":{"context":"c1","cookies":[
       {"name":"session","value":"abc","url":"http://127.0.0.1:8080/"}]}}
    < {"jsonrpc":"2.0","id":8,"result":null}

(Shown on two lines. In reality each message is one.)

| Method | Parameters | Result |
|---|---|---|
| `context.newPage` | `context` | `{page}` |
| `context.close` | `context` | `null` |
| `context.cookies` | `context` | `{cookies}` |
| `context.addCookies` | `context`, `cookies` | `null` |
| `context.clearCookies` | `context` | `null` |
| `context.storageState` | `context`, `origins?` | `{cookies, origins}` |

A cookie has `name`, `value`, either `url` or both `domain` and `path`, and optionally `expires` in seconds since 1970 or
-1, `httpOnly`, `secure` and `sameSite` as `Strict`, `Lax` or `None`. A storage state is `{"cookies": [...], "origins":
[{"origin", "localStorage": [{"name", "value"}]}]}`, and is what `browser.newContext` takes. `context.storageState` reads
the storage of the origins that open pages show, and of those in `origins`. These methods use a page of the context, or open
one for a moment if it has none. Pages that crashed or were closed are passed over. When another page cannot
say where it is, `context.storageState` fails with the reason, such as `Timeout`, and does not leave its origin out.

## Pages

    > {"jsonrpc":"2.0","id":9,"method":"page.evaluate","params":{"page":"p1",
       "function":"(user) => fetch('/users/' + user.id).then((r) => r.json())","arg":{"id":7}}}
    < {"jsonrpc":"2.0","id":9,"result":{"value":{"id":7,"name":"Ada"}}}

All of these take `page`, and `timeoutMs?` if not said otherwise.

| Method | More parameters | Result |
|---|---|---|
| `page.goto` | `url`, `waitUntil?`: `load` or `domcontentloaded` | `null` |
| `page.evaluate` | `expression`, or `function` and `arg?` | `{value}` |
| `page.screenshot` | | `{format: "png", data}` in Base64 |
| `page.failureScreenshot` | `reason`, `locator?` | the same, see [below](#pictures-of-failures) |
| `page.setViewport` | `width`, `height`, `deviceScaleFactor?` | `null` |
| `page.url`, `page.title`, `page.content` | | `{url}`, `{title}`, `{content}` |
| `page.waitForSelector` | `selector`, `state?`: `attached`, `detached`, `visible` or `hidden` | `null` |
| `page.waitForURL` | `url`: whole or a [glob](#routing) | `null` |
| `page.waitForFunction` | as `page.evaluate` | `null` |
| `page.errors` | `clear?` | `{errors: [{kind, text, url}], dropped}` |
| `page.close` | | `null` |

- `expression` is evaluated as it is. `function` is the text of a function, which is called with `arg`, any JSON. Both wait
  for promises. What JSON does not have, such as `undefined` or `NaN`, becomes `null`.
- Half of a surrogate pair, which a string can have in JavaScript but not in UTF-8, becomes U+FFFD in all that a page says.
- `page.waitForFunction` waits until the value is true, and fails at once if it throws.
- `page.waitForSelector` takes the first element that matches, and waits for `visible` unless told otherwise.
- `kind` in `page.errors` is `console`, `page_error` for what nothing caught, or `browser` for messages of the browser,
  such as a file that failed to load. `dropped` counts errors after the first 256.
- Dialogs are accepted at once.

## Locators

A locator is a JSON object, and is looked up again by every request.

    > {"jsonrpc":"2.0","id":10,"method":"locator.click","params":{"page":"p1",
       "locator":{"role":"button","name":"Save","exact":true}}}
    < {"jsonrpc":"2.0","id":10,"result":null}

It has exactly one of these:

| | Finds |
|---|---|
| `css` | elements that match a CSS selector |
| `role`, with `name?` and `exact?` | elements with an ARIA role, given or implied, and an accessible name |
| `text`, with `exact?` | the innermost elements that show a text |
| `label`, with `exact?` | form controls by the text of their label |
| `testId` | elements by their `data-testid` |

`exact` compares the whole text with its case, instead of a part of it without. At most one of `"first": true`,
`"last": true` and `"nth": 0` picks one of several matches. Without it, several matches are `AmbiguousLocator`.

All of these take `page`, `locator` and `timeoutMs?`. The actions wait until the element is there, visible, enabled, at rest
and not covered. `detail` of an error starts with the locator and has the last reason, and for `AmbiguousLocator` the elements:

    > {"jsonrpc":"2.0","id":10,"method":"locator.click","params":{"page":"p1","locator":{"css":"li"}}}
    < {"jsonrpc":"2.0","id":10,"error":{"code":-32000,"message":"AmbiguousLocator: ...","data":{"kind":"AmbiguousLocator",
       "detail":"locator(\"li\") matches 2 elements: <li> \"one\", <li> \"two\""}}}

| Method | More parameters | Result |
|---|---|---|
| `locator.click`, `locator.check`, `locator.uncheck` | | `null` |
| `locator.fill` | `value` | `null` |
| `locator.press` | `key`, such as `a`, `Enter` or `Control+A` | `null` |
| `locator.selectOption` | `values`: values or labels | `null` |
| `locator.waitFor` | `state?` as for `page.waitForSelector` | `null` |
| `locator.textContent` | | `{text}` |
| `locator.inputValue` | | `{value}` |
| `locator.isVisible` | | `{visible}`, without waiting |
| `locator.count` | | `{count}`, without waiting |

## Expectations

They try again until they hold, or fail with `ExpectationFailed`. What waiting cannot help, such as `AmbiguousLocator`, fails at once.

    > {"jsonrpc":"2.0","id":11,"method":"expect.text","params":{"page":"p1","locator":{"css":"#total"},
       "expected":{"contains":"42"},"timeoutMs":2000}}
    < {"jsonrpc":"2.0","id":11,"result":null}

| Method | Parameters besides `page` and `timeoutMs?` |
|---|---|
| `expect.visible`, `expect.hidden` | `locator` |
| `expect.text` | `locator`, `expected`: `{"exact": ...}` or `{"contains": ...}` |
| `expect.value` | `locator`, `expected`: a string |
| `expect.url` | `url`: whole or a glob |

## Pictures of failures

After an action or an expectation has failed, a client may ask for a picture that shows it. loupe never takes one by itself.

    > {"jsonrpc":"2.0","id":12,"method":"page.failureScreenshot","params":{"page":"p1","locator":{"css":"#save"},
       "reason":"click locator(\"#save\"): it is disabled"}}
    < {"jsonrpc":"2.0","id":12,"result":{"format":"png","data":"iVBORw0..."}}

It shows what the page shows now, with a red frame around each element that matches the `locator`, or around the one that it
picks, and a label with the `reason` at the first of them. At most 20 get a frame, and only the part of an element that is in the
view. Without `locator`, or when there is nothing to frame, the label is in the top left corner. It has at most three
lines, ends in `...` when the reason is longer, and has `?` for letters other than those of ASCII. Nothing is put into the page
for that. A picture of more than 40 million pixels comes without frames and label.

It waits for no element. `timeoutMs` is 5000 unless given, and is for all that the browser is asked. The drawing comes after
that, and takes a part of a second for a picture of usual size. When it fails, such as with `PageCrashed` or `Timeout`, this says nothing about the
failure before, which is the one to report. `EventsLost` and `RouteFailed` are told by the next request as well.

## Routing

A route answers, changes or stops requests of a page whose address matches a glob: `*` is anything but `/`, `**` is
anything, and `{a,b}` is one of these. The latest route that matches wins.

| Method | Parameters | Result |
|---|---|---|
| `page.route` | `page`, `pattern`, and either `decision` or `"callback": true` with `timeoutMs?` | `null` |
| `page.unroute` | `page`, `pattern` as it was given | `{removed}` |
| `page.requests` | `page` | `{requests: [{url, method, resourceType, outcome}], dropped}` |
| `route.decide` | `request`, `decision` | `null` |

A decision is one of these. All fields are optional.

    {"fulfill": {"status": 200, "headers": [{"name": "X", "value": "y"}], "contentType": "text/plain", "body": "hi"}}
    {"continue": {"url": "http://...", "method": "POST", "headers": [...], "postData": "a=1"}}
    {"abort": "BlockedByClient"}

`bodyBase64` and `postDataBase64` stand in for bodies that are not text. The reasons to abort are those of
`Network.ErrorReason` in the DevTools protocol. `outcome` is `continued`, `fulfilled` or `aborted`. Requests are recorded from
the first `page.route` or `page.requests` of the page, so call one of them before the page is loaded. `dropped` counts
requests after the first 16384. Requests of workers, WebSockets and frames that the browser keeps in another process are not seen.

`status` is from 200 to 599. `url` in `continue` is a whole address, and `headers` there replaces all headers. When it has one that only the
browser may set, such as `Host` or `Content-Length`, the browser refuses, and the request fails.

With `"callback": true` the client is asked for each request:

    > {"jsonrpc":"2.0","id":12,"method":"page.route","params":{"page":"p1","pattern":"**/api/*","callback":true}}
    < {"jsonrpc":"2.0","id":12,"result":null}
    > {"jsonrpc":"2.0","id":13,"method":"page.goto","params":{"page":"p1","url":"http://127.0.0.1:8080/"}}
    < {"jsonrpc":"2.0","method":"route.request","params":{"page":"p1","request":"r1","pattern":"**/api/*",
       "url":"http://127.0.0.1:8080/api/user","method":"GET","resourceType":"XHR","headers":[...],
       "postData":null,"postDataBase64":null}}
    > {"jsonrpc":"2.0","id":14,"method":"route.decide","params":{"request":"r1","decision":{"fulfill":{"body":"{}"}}}}
    < {"jsonrpc":"2.0","id":14,"result":null}
    < {"jsonrpc":"2.0","id":13,"result":null}

Chromium says `XHR` as the `resourceType` of a request that `fetch()` makes, as here, and also of one by `XMLHttpRequest`.

**A callback must not call the daemon and wait for the answer before it has decided.** The daemon does nothing else until
the decision is there. It sets other requests aside and answers them later in their order, so a callback that waits for one
waits until its own time is up. A client should run `route.decide` apart from its other calls.

A `route.decide` that is wrong is answered with an error, and the request goes on waiting for a right one. When there is none
within the `timeoutMs` of the route, 30000 unless given, or before the time of the request that is worked on is up, such
as `page.goto`, it is aborted, and the client is told:

    < {"jsonrpc":"2.0","method":"route.failed","params":{"page":"p1","request":"r1",
       "url":"http://127.0.0.1:8080/api/user","kind":"Timeout"}}

`kind` is `Timeout`, `InputEnded` when stdin has ended, or `TooManyRequests` when more than `limits.deferredRequests` other
requests came first. Nobody is asked about requests of a page that is being closed. They are aborted. The time that a decision takes counts for the request that is worked on. What the page asked for but
the client was not told of by the end of that time waits for its turn.

## Anything else

`cdp.send` sends a command of the DevTools protocol to a page or to a browser, and gives its result as it is.

    > {"jsonrpc":"2.0","id":15,"method":"cdp.send","params":{"page":"p1","method":"Emulation.setEmulatedMedia",
       "params":{"media":"print"}}}
    < {"jsonrpc":"2.0","id":15,"result":{"result":{}}}

It takes either `page` or `browser`, `method`, `params?` and `timeoutMs?`. Events of the protocol are not passed on.
