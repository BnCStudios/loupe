# loupe-client for Python

Drives Chromium with [loupe](https://github.com/William-BnCRocks/loupe) through the part of the API of Playwright for
Python that most scripts use, sync and async. It is a thin client of `loupe --pipe` without any dependencies, for Python
3.9 and later.

```python
from loupe.sync_api import expect, sync_playwright

with sync_playwright() as p:
    browser = p.chromium.launch()
    page = browser.new_page()
    page.goto("https://example.com/")
    page.get_by_role("link", name="Learn more").click()
    expect(page).to_have_url("**/example-domains")
    page.screenshot(path="page.png")
```

```python
from loupe.async_api import async_playwright, expect

async with async_playwright() as p:
    browser = await p.chromium.launch()
    page = await browser.new_page()
    await page.goto("https://example.com/")
    await expect(page.locator("h1")).to_have_text("Example Domain")
```

    pip install ./clients/python

The `loupe` program is not part of it. `launch(loupe_path=...)` names it, or else the variable `LOUPE_BIN`, or else it is
looked for in `PATH`. Each browser has a daemon of its own, which ends with the browser, and also when the program ends
without closing it.

## What there is

| | |
|---|---|
| `p.chromium` | `launch(executable_path, args, headless, chromium_sandbox, timeout, loupe_path, failure_screenshots)`, `connect_over_cdp(endpoint_url, timeout, loupe_path, failure_screenshots)` |
| `Browser` | `new_context(storage_state, viewport, no_viewport, base_url)`, `new_page(...)`, `contexts`, `close` |
| `BrowserContext` | `new_page`, `pages`, `browser`, `cookies`, `add_cookies`, `clear_cookies`, `storage_state(path)`, `set_default_timeout`, `close` |
| `Page` | `goto`, `url`, `title`, `content`, `evaluate`, `wait_for_function`, `wait_for_selector`, `wait_for_url`, `screenshot(path, timeout)`, `set_viewport_size`, `route`, `unroute`, `context`, `set_default_timeout`, `is_closed`, `close` |
| `Page` and a selector | `click`, `fill`, `press`, `check`, `uncheck`, `select_option`, `text_content`, `input_value`, `is_visible` |
| Locators | `page.locator`, `get_by_role(role, name, exact)`, `get_by_text`, `get_by_label`, `get_by_test_id`, then `first`, `last`, `nth` |
| `Locator` | `click`, `fill`, `press`, `check`, `uncheck`, `select_option(value, label)`, `wait_for`, `text_content`, `input_value`, `is_visible`, `count` |
| `Route` | `request`, `fulfill(status, headers, content_type, body, json, path)`, `continue_(url, method, headers, post_data)`, `abort(error_code)` |
| `Request` | `url`, `method`, `headers`, `post_data`, `post_data_buffer`, `resource_type` |
| `expect(locator)` | `to_be_visible`, `to_be_hidden`, `to_have_text`, `to_contain_text`, `to_have_value`, and each with `not_` |
| `expect(page)` | `to_have_url`, `not_to_have_url` |

A selector is CSS, or a text as `text=Sign in` or `text="Sign in"`, or a test id as `data-testid=sign-in`. Expectations and `wait_for_url` also take a compiled
regular expression.

Any other option, selector or value raises an `Error` with "not supported by the loupe client" before anything is done.
Nothing is ignored.

## Errors

`Error` has `message`, `kind` and `detail`. The kinds are those of [`docs/protocol.md`](../../docs/protocol.md), and a few
of the client, which its docstring lists. `TimeoutError` is an `Error` for what did not happen in time. An expectation that
fails is an `ExpectationError`, which is an `AssertionError`. When several elements match, the message has "strict mode
violation" and lists them.

With `failure_screenshots=True` for `launch` or `connect_over_cdp`, an error of a locator, of its shortcuts on a page or of
`expect` has a `screenshot`: the bytes of a PNG file, with a frame around the elements that were meant and a label with the
reason. That takes up to about five seconds more. When there can be no picture, as after a crash, it is None.

```python
try:
    page.click("#save")
except Error as error:
    if error.screenshot:
        Path("failure.png").write_bytes(error.screenshot)
    raise
```

## Differences from Playwright

- The sandbox of Chromium stays on, unless `chromium_sandbox=False`. That is needed as root and in some containers.
- `goto` returns None and not a response, and `wait_for_function` and `select_option` return None as well.
  `wait_for_selector` returns a locator for the first match, or None for `hidden` and `detached`.
- `page.url` is where the page was when the last call returned. A page that moves by itself is noticed by the next call,
  so use `wait_for_url` and not a loop around `page.url`.
- `click` does not wait for a page that it opens. `wait_for_url` does, until it is loaded.
- `evaluate` gives what JSON has. `undefined`, `NaN` and the infinities become None. There are no handles.
  `arg` only goes with a function.
- Locators do not go into each other, and a locator that is one element already has no `nth`.
- The browser of `connect_over_cdp` has one context, without the pages that were open before. Its new pages keep the
  size of the window.
- `storage_state` has the `localStorage` of the origins where a call left a page of the context, and of those that the
  context was made with. An origin that a page only passed through is not in it.
- A request of `fetch` has the `resource_type` `xhr`, as Chromium says so.
- Use one `sync_playwright` from one thread. Route handlers run in it while some call waits.

### Route handlers

loupe does nothing else until a handler has decided. So a handler has to call `fulfill`, `continue_` or `abort` before it
returns, and only then can it use the browser. A call before that raises an error at once, instead of waiting for
itself. `page.url` always works. A decision is due within 30 seconds.

When a handler raises something, its request is aborted, and the call that waits meanwhile raises it. In the async
flavour that is a call for the same page, or else the next one, or `close`. After the browser is closed, asyncio logs it.

A request that still waits when its page or context is closed is aborted, and handlers are not asked about later ones.

## Work on it

`loupe/sync_api.py` is made from `loupe/async_api.py`:

    python tools/make_sync.py

The tests need nothing but Python, and the second ones a loupe and a Chromium too. They are written once, for asyncio, and
run in both flavours. In `clients/python`:

    python -m unittest discover -s tests -p "test_mock.py"
    LOUPE_BIN=../../zig-out/bin/loupe python -m unittest discover -s tests -p "test_browser.py"

On Windows the program is `loupe.exe`. `CHROME` names the Chromium. Set `LOUPE_NO_SANDBOX=1` where its sandbox cannot
work. Without `LOUPE_BIN` the second ones are skipped.
