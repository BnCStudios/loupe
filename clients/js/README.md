# loupe-client

Drives Chromium from JavaScript through [`loupe --pipe`](../../docs/protocol.md), with the names and signatures of Playwright
for the part of it that most scripts use. It has no dependencies, needs Node 20 or later, and comes with types.

```js
import { chromium, expect } from "loupe-client";

const browser = await chromium.launch();
const page = await browser.newPage();
await page.route("**/api/user", (route) => route.fulfill({ json: { name: "Ada" } }));
await page.goto("http://127.0.0.1:8080/");
await page.getByLabel("Email").fill("ada@example.com");
await page.getByRole("button", { name: "Sign in" }).click();
await expect(page).toHaveURL("**/home");
await expect(page.getByTestId("greeting")).toContainText(/ada/i);
await browser.close();
```

Each `launch()` starts a loupe of its own, and `browser.close()` ends it. It takes `loupePath` from the options, or else `LOUPE_BIN`, or
else `loupe` from `PATH`. A loupe that does not answer is ended five seconds after the `timeout` of the launch. When your program ends without `close()`, loupe and the browser end as well.

## What there is

| | |
|---|---|
| `chromium` | `launch`, `connectOverCDP` |
| `launch` options | `executablePath`, `args`, `timeout`, `chromiumSandbox`, `transport` (`websocket` or `pipe`), `loupePath` |
| browser | `newContext`, `newPage`, `contexts`, `isConnected`, `close` |
| context | `newPage`, `pages`, `browser`, `cookies`, `addCookies`, `clearCookies`, `storageState`, `setDefaultTimeout`, `close` |
| context options | `storageState` (an object or a file), `viewport`, `baseURL` |
| page | `goto`, `url`, `title`, `content`, `evaluate`, `waitForFunction`, `waitForSelector`, `waitForURL`, `screenshot`, `setViewportSize`, `viewportSize`, `route`, `unroute`, `context`, `setDefaultTimeout`, `close`, `isClosed` |
| locators | `locator`, `getByRole`, `getByText`, `getByLabel`, `getByTestId`, then `first`, `last`, `nth` |
| on a locator, or on a page with a selector | `click`, `fill`, `press`, `check`, `uncheck`, `selectOption`, `textContent`, `inputValue`, `isVisible` |
| only on a locator | `waitFor`, `count` |
| route | `request`, `fulfill`, `continue`, `abort` |
| `expect(locator)` | `toBeVisible`, `toBeHidden`, `toHaveText`, `toContainText`, `toHaveValue`, and `not` |
| `expect(page)` | `toHaveURL`, and `not` |

Everything else throws an error that says "not supported by the loupe client", and so do options and values that are not
supported, such as `headless: false`, `waitUntil: "networkidle"`, `fullPage: true`, XPath, `>>` and `:has-text()` in selectors, and a RegExp as a
name or for a route. Nothing is ignored.

Errors are a `LoupeError` with the `kind` and the `detail` of the [protocol](../../docs/protocol.md#errors). `TimeoutError` is for everything
that waited in vain, and `ExpectationError` for `expect`.

With `failureScreenshots: true` for `launch` or `connectOverCDP`, an error of a locator, of its shortcuts on a page or of
`expect` has a `screenshot`: a PNG file as a `Buffer`, with a frame around the elements that were meant and a label with
the reason. That takes up to about five seconds more. When there can be no picture, as after a crash, the error is just without it.

```js
const browser = await chromium.launch({ failureScreenshots: true });
// ...
await page.click("#save").catch((error) => {
  if (error.screenshot) writeFileSync("failure.png", error.screenshot);
  throw error;
});
```

## What is different from Playwright

- The sandbox of Chromium stays on. `chromiumSandbox: false` turns it off, which is needed as root and in some containers.
- `goto` resolves to `null` and not to a response, `waitForSelector` to a locator of the first match, and `waitForFunction` and `selectOption` to nothing.
- `url()` is where the page was when the last call was answered. After a click that leads to another page, use `waitForURL` or `expect(page).toHaveURL`.
- `evaluate` takes and gives JSON. `undefined` comes back as `null`, and an argument that JSON would change is an error.
- `evaluate` has the default time limit too, and `timeout: 0` is about 50 days. Requests to one browser are answered one after the other, so one that waits holds up the others.
- **A route handler has to decide before it calls the browser.** loupe does nothing else until then, so such a call fails at once. `page.url()` works.
  A handler has 30 seconds, and may also keep the route and decide later. An error of a handler aborts the request, and is thrown by the call on the page that is waiting or comes next, or by `close()`.
  That is so for a decision that is refused too, such as `route.fulfill({ path })` without that file, even if the handler does not wait for it.
  Once the page is closed, `context.close()` or `browser.close()` throws it, and after that it is a warning of the process.
- `route.fulfill` adds no CORS headers. An answer for another origin needs its own.
- `request.resourceType()` can be `xhr` for `fetch()`, because Chromium does not tell them apart there.
- `selectOption({ label })` and `selectOption({ value })` both find an option by either.
- Strings for `toHaveURL` are globs as well.
- `connectOverCDP` gives the context that the browser started with in `contexts()`, but not the pages that were open.
- `storageState` reads the origins that pages of the context were seen at, and those that it was made with.

## Tests

    npm test                  # against a made-up daemon, runs anywhere
    npm run test:types        # fetches TypeScript with npx
    LOUPE_BIN=../../zig-out/bin/loupe npm run test:parity

The last one needs loupe and a Chromium or Chrome, which `CHROME` can name, and is skipped without `LOUPE_BIN`. With `LOUPE_NO_SANDBOX=1` it turns the sandbox
off, for systems that do not let Chromium have one.
