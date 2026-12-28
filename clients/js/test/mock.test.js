// The client against a daemon that is only made up, see mock-loupe.js. Needs neither loupe nor a browser.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { chromium, expect, ExpectationError, LoupeError, TimeoutError } from "loupe-client";

const MOCK = fileURLToPath(new URL("mock-loupe.js", import.meta.url));
const dir = mkdtempSync(join(tmpdir(), "loupe-client-"));
after(() => rmSync(dir, { recursive: true, force: true }));
let logs = 0;

/** Launches a mock with these steps. `sent()` gives the requests since the last time, without the questions where the page is. */
async function mock(t, steps = {}, { options = {}, ...scenario } = {}) {
  const log = join(dir, `${++logs}.log`);
  const program = [process.execPath, MOCK, JSON.stringify({ log, steps, ...scenario })];
  const browser = await chromium.launch({ loupePath: program, ...options });
  t.after(() => browser.close());
  let seen = 0;
  const all = () => (existsSync(log) ? readFileSync(log, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : []);
  const sent = ({ withUrls = false } = {}) => {
    const lines = all();
    const fresh = lines.slice(seen);
    seen = lines.length;
    return fresh.filter(({ method }) => withUrls || method !== "page.url").map(({ method, params }) => (params === undefined ? [method] : [method, params]));
  };
  return { browser, sent, all };
}

async function mockPage(t, steps, scenario) {
  const { browser, sent, all } = await mock(t, steps, scenario);
  const page = await browser.newPage({ viewport: null, ...scenario?.context });
  sent();
  return { browser, page, sent, all };
}

const isAlive = (pid) => {
  try {
    return process.kill(pid, 0);
  } catch {
    return false;
  }
};
const failure = (kind, detail = "") => ({ error: { kind, detail } });
const isUnsupported = (error) => error instanceof LoupeError && error.kind === "Unsupported" && /not supported by the loupe client/.test(error.message);

describe("pictures of failures", { concurrency: true, timeout: 60_000 }, () => {
  const fails = failure("ElementNotFound", "nothing matches");
  const PNG = Buffer.from("89504e47", "hex");

  for (const isOn of [true, false]) {
    test(isOn ? "an error of a locator or an expectation gets one" : "there are none unless they are asked for", async (t) => {
      const steps = {
        "locator.click": [fails, fails], "locator.waitFor": [fails], "locator.textContent": Array(50).fill(fails), "page.evaluate": [fails],
        "expect.visible": [failure("ExpectationFailed", "it is not visible"), failure("AmbiguousLocator", "two")], "expect.url": [failure("ExpectationFailed", "it is at b")],
      };
      const { page, sent } = await mockPage(t, steps, { options: isOn ? { failureScreenshots: true } : {} });
      const locator = page.locator("a");
      const css = { css: "a" };
      for (const [call, type, reason, target] of [
        [() => locator.click(), TimeoutError, "nothing matches", css],
        [() => page.click("a"), TimeoutError, "nothing matches", { ...css, first: true }],
        [() => page.waitForSelector("a"), TimeoutError, "nothing matches", { ...css, first: true }],
        [() => expect(locator).toBeVisible(), ExpectationError, "it is not visible", css],
        [() => expect(locator).toBeVisible(), LoupeError, "two", css],
        [() => expect(locator).not.toHaveText("x", { timeout: 150 }), ExpectationError, "nothing matches", css],
        [() => expect(page).toHaveURL("a"), ExpectationError, "it is at b", undefined],
      ]) {
        sent();
        const error = await call().then(() => assert.fail("nothing was thrown"), (own) => own);
        assert.ok(error instanceof type, String(error));
        assert.deepEqual(error.screenshot, isOn ? PNG : undefined);
        // Not one for each time that it was tried.
        const asked = sent().filter(([method]) => method === "page.failureScreenshot");
        assert.equal(asked.length, isOn ? 1 : 0);
        for (const [, params] of asked) {
          assert.deepEqual([params.page, params.locator], ["p1", target]);
          assert.ok(params.reason.includes(reason), params.reason);
        }
      }
      await assert.rejects(page.evaluate("1"), (error) => error.screenshot === undefined);
    });
  }

  test("one that cannot be had hides no error", async (t) => {
    const why = failure("WrongElement", "why");
    const steps = { "locator.click": [why, why], "page.failureScreenshot": [failure("PageCrashed"), { exit: 3 }] };
    const { page } = await mockPage(t, steps, { options: { failureScreenshots: true } });
    for (let index = 0; index < 2; index++) {
      await assert.rejects(page.locator("a").click(), (error) => error.kind === "WrongElement" && /why/.test(error.message) && error.screenshot === undefined);
    }
  });
});

describe("starting and ending", { concurrency: true, timeout: 60_000 }, () => {
  test("a launch says hello, starts a browser, and ends both", async (t) => {
    const { browser, sent, all } = await mock(t);
    const { version } = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8"));
    assert.deepEqual(sent(), [
      ["initialize", { protocolVersion: 1, client: { name: "loupe-client", version } }],
      ["browser.launch", { timeoutMs: 30000 }],
    ]);
    assert.equal(browser.isConnected(), true);
    await Promise.all([browser.close(), browser.close()]);
    assert.equal(browser.isConnected(), false);
    assert.deepEqual(sent(), [["browser.close", { browser: "b1" }], ["shutdown"], ["(end)"]]);
    assert.deepEqual(all().slice(0, 4).map(({ id }) => id), [1, 2, 3, 4]);
    await assert.rejects(browser.newPage(), { name: "LoupeError", kind: "Closed" });
  });

  test("all launch options have their place", async (t) => {
    const options = { executablePath: "/chrome", args: ["--lang=de"], timeout: 1234.2, chromiumSandbox: false, transport: "pipe", headless: true };
    const { sent } = await mock(t, {}, { options });
    assert.deepEqual(sent()[1], ["browser.launch", { executable: "/chrome", args: ["--lang=de"], transport: "pipe", hasNoSandbox: true, timeoutMs: 1235 }]);
  });

  test("the sandbox stays on unless it is turned off", async (t) => {
    const { sent } = await mock(t, {}, { options: { chromiumSandbox: true } });
    assert.deepEqual(sent()[1], ["browser.launch", { timeoutMs: 30000 }]);
  });

  test("a browser that runs already comes with its context", async (t) => {
    const log = join(dir, "cdp.log");
    const browser = await chromium.connectOverCDP("http://127.0.0.1:9222", { timeout: 7, loupePath: [process.execPath, MOCK, JSON.stringify({ log })] });
    t.after(() => browser.close());
    const [context] = browser.contexts();
    await context.newPage();
    const lines = readFileSync(log, "utf8").trim().split("\n").map((line) => JSON.parse(line)).slice(1);
    assert.deepEqual(lines.map(({ method, params }) => [method, params]), [
      ["browser.connectOverCDP", { endpoint: "http://127.0.0.1:9222", timeoutMs: 7 }],
      ["browser.defaultContext", { browser: "b1" }],
      ["context.newPage", { context: "c1" }],
    ]);
  });

  test("a program that is not there is named", async () => {
    await assert.rejects(chromium.launch({ loupePath: join(dir, "nothing") }), (error) => {
      assert.equal(error.kind, "DaemonNotFound");
      assert.match(error.message, /nothing".*ENOENT.*LOUPE_BIN.*PATH/);
      return true;
    });
  });

  test("LOUPE_BIN comes before PATH, and loupePath before both", async () => {
    const launch = (env, options) => {
      const source = `import { chromium } from "loupe-client"; await chromium.launch(${JSON.stringify(options)}).catch((error) => console.log(error.message))`;
      const child = spawn(process.execPath, ["--input-type=module", "-e", source], { cwd: fileURLToPath(new URL("..", import.meta.url)), env: { ...process.env, ...env } });
      return new Promise((resolve) => {
        let out = "";
        child.stdout.on("data", (chunk) => (out += chunk));
        child.on("close", () => resolve(out));
      });
    };
    const [fromEnv, fromPath, given] = await Promise.all([
      launch({ LOUPE_BIN: join(dir, "from-env") }, {}),
      launch({ LOUPE_BIN: "", PATH: [dir, dir].join(delimiter) }, {}),
      launch({ LOUPE_BIN: join(dir, "from-env") }, { loupePath: join(dir, "given") }),
    ]);
    assert.match(fromEnv, /from-env"/);
    assert.match(fromPath, /could not start loupe as "loupe"/);
    assert.match(given, /given"/);
  });

  test("something else than loupe is found out", async () => {
    await assert.rejects(chromium.launch({ loupePath: [process.execPath, "-e", "console.log('Hello!'); setInterval(() => {}, 1000)", "--"] }), { kind: "UnexpectedReply", message: /does not speak the protocol.*Hello!/ });
    await assert.rejects(chromium.launch({ loupePath: [process.execPath, "-e", "console.error('usage: x'); process.exit(3)", "--"] }), { kind: "DaemonExited", message: /code 3, and said:\nusage: x/ });
    const old = { initialize: [{ result: { protocolVersion: 2, version: "9" } }] };
    await assert.rejects(chromium.launch({ loupePath: [process.execPath, MOCK, JSON.stringify({ steps: old })] }), { kind: "UnsupportedProtocol" });
  });

  test("a launch that fails says why, and leaves no daemon", async (t) => {
    const log = join(dir, "failed.log");
    const steps = { "browser.launch": [failure("BrowserNotFound", "/chrome")] };
    await assert.rejects(chromium.launch({ loupePath: [process.execPath, MOCK, JSON.stringify({ log, steps })] }), { name: "LoupeError", kind: "BrowserNotFound", detail: "/chrome", message: "browser.launch: BrowserNotFound: /chrome" });
    assert.match(readFileSync(log, "utf8"), /"\(end\)"/);
  });

  for (const [name, isLoupe] of [["never says anything", false], ["stops after its hello", true]]) {
    test(`a program that ${name} is ended after the time limit`, async () => {
      const log = join(dir, `silent-${isLoupe}.log`);
      const stubborn = `import { writeFileSync } from "node:fs"; writeFileSync(${JSON.stringify(log)}, JSON.stringify({ pid: process.pid }) + "\\n"); process.on("SIGTERM", () => {}); setInterval(() => {}, 1000)`;
      const program = isLoupe ? [process.execPath, MOCK, JSON.stringify({ log, steps: { "browser.launch": [{ delayMs: 60_000 }] } })] : [process.execPath, "--input-type=module", "-e", stubborn, "--"];
      const start = performance.now();
      await assert.rejects(chromium.launch({ loupePath: program, timeout: 100 }), { name: "TimeoutError", kind: "Timeout", message: /browser\.launch: Timeout 100ms exceeded: loupe does not answer/ });
      assert.ok(performance.now() - start < 20_000);
      assert.equal(isAlive(JSON.parse(readFileSync(log, "utf8").split("\n")[0]).pid), false);
    });
  }

  test("the program ends by itself after close(), and the daemon with a program that does not close", async () => {
    const run = async (name, source) => {
      const log = join(dir, `${name}.log`);
      const program = JSON.stringify([process.execPath, MOCK, JSON.stringify({ log })]);
      const child = spawn(process.execPath, ["--input-type=module", "-e", `import { chromium } from "loupe-client"; const browser = await chromium.launch({ loupePath: ${program} }); ${source}`], {
        cwd: fileURLToPath(new URL("..", import.meta.url)),
        stdio: "inherit",
      });
      const [code] = await once(child, "exit");
      return { log, code };
    };
    const [closed, left] = await Promise.all([run("closed", "await browser.newPage(); await browser.close();"), run("left", "process.kill(process.pid, 'SIGKILL');")]);
    assert.equal(closed.code, 0);
    assert.notEqual(left.code, 0);
    const { pid } = JSON.parse(readFileSync(left.log, "utf8").split("\n")[0]);
    for (let tries = 0; isAlive(pid); tries++) {
      assert.ok(tries < 100, "the daemon lives on");
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    // Nobody told it to go, but it had the time to end well.
    const text = readFileSync(left.log, "utf8");
    assert.doesNotMatch(text, /shutdown/);
    assert.match(text, /"\(end\)"/);
  });
});

describe("messages", { concurrency: true, timeout: 60_000 }, () => {
  test("lines arrive in pieces that cut characters", async (t) => {
    const { page } = await mockPage(t, { "page.title": [{ result: { title: "Zażółć 🎭 \u2028" } }] }, { chunkBytes: 7 });
    assert.equal(await page.title(), "Zażółć 🎭 \u2028");
  });

  test("many requests at once are all answered, each with its own result", async (t) => {
    const steps = { "page.evaluate": Array.from({ length: 300 }, (_, index) => ({ result: { value: index } })) };
    const { page } = await mockPage(t, steps);
    assert.deepEqual(await Promise.all(steps["page.evaluate"].map((_, index) => page.evaluate(`${index}`))), steps["page.evaluate"].map((_, index) => index));
  });

  test("a decision does not wait behind many requests", async (t) => {
    const { page, all } = await mockPage(t, { "page.goto": [{ routes: [{ pattern: "**", url: "http://a/" }] }] });
    let decide;
    await page.route("**", (route) => new Promise((resolve) => (decide = () => resolve(route.abort()))));
    const loaded = page.goto("http://a/");
    const others = Array.from({ length: 300 }, () => page.evaluate("1"));
    while (!decide) await new Promise((resolve) => setImmediate(resolve));
    decide();
    await Promise.all([loaded, ...others]);
    const methods = all().map(({ method }) => method);
    assert.ok(methods.indexOf("route.decide") < methods.indexOf("page.evaluate"));
    assert.equal(methods.filter((method) => method === "page.evaluate").length, 300);
  });

  test("large requests wait for room in the pipe", async (t) => {
    const { page, all } = await mockPage(t);
    const value = "é".repeat(30_000);
    await Promise.all(Array.from({ length: 40 }, () => page.fill("a", value)));
    const values = all().filter(({ method }) => method === "locator.fill").map(({ params }) => params.value);
    assert.equal(values.length, 40);
    assert.ok(values.every((own) => own === value));
  });

  test("what the daemon could not read is not sent", async (t) => {
    const { page, sent } = await mockPage(t);
    await assert.rejects(page.fill("a", "x".repeat(70_000)), { kind: "InvalidParams", message: /longer than 65536 bytes/ });
    await assert.rejects(page.fill("a", "\ud83c"), { kind: "InvalidParams", message: /surrogate/ });
    let deep = [];
    for (let depth = 0; depth < 130; depth++) deep = [deep];
    await assert.rejects(page.evaluate("(x) => x", deep), { kind: "InvalidParams", message: /nested deeper than 128/ });
    assert.deepEqual(sent(), []);
    await page.fill("a", "\\ud83c [[[ \" 🎭");
    assert.equal(sent()[0][1].value, "\\ud83c [[[ \" 🎭");
  });

  test("a daemon that dies fails all calls, with its last words", async (t) => {
    const { browser, page } = await mockPage(t, { "page.evaluate": [{ stderr: "thread 1 panic: oh no\n", exit: 134 }] });
    const results = await Promise.allSettled([page.evaluate("1"), page.title(), page.click("a")]);
    for (const { reason } of results) {
      assert.equal(reason.kind, "DaemonExited");
      assert.match(reason.message, /loupe exited with code 134, and said:\nthread 1 panic: oh no/);
      assert.match(reason.stack, /mock\.test\.js/);
    }
    await assert.rejects(page.title(), { kind: "DaemonExited" });
    assert.equal(browser.isConnected(), false);
    assert.deepEqual([page.isClosed(), page.context().pages(), browser.contexts()], [true, [], []]);
    await assert.rejects(page.context().newPage(), { kind: "DaemonExited" });
    await page.close();
    await browser.close();
  });

  test("a page that comes while its context is closed is no open page", async (t) => {
    const { browser } = await mock(t, { "context.newPage": [{ delayMs: 50 }] });
    const context = await browser.newContext();
    const [page, closed] = await Promise.allSettled([context.newPage(), context.close()]);
    assert.deepEqual([page.reason?.kind, closed.status], ["Closed", "fulfilled"]);
    assert.deepEqual([context.pages(), browser.contexts(), browser._pages.size], [[], [], 0]);
  });

  test("a daemon that is killed is noticed as well", { skip: process.platform === "win32" && "there are no signals" }, async (t) => {
    const { page } = await mockPage(t, { "page.evaluate": [{ kill: true }] });
    await assert.rejects(page.evaluate("1"), { kind: "DaemonExited", message: /was ended by SIGKILL/ });
  });

  test("an answer that nobody asked for ends it", async (t) => {
    const raw = JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "ParseError: x", data: { kind: "ParseError", detail: "x" } } });
    const { page } = await mockPage(t, { "page.evaluate": [{ raw }] });
    await assert.rejects(page.evaluate("1"), { kind: "UnexpectedReply", message: /ParseError/ });
  });

  test("close() gives up what still waits here", async (t) => {
    const { browser, page } = await mockPage(t, { "page.evaluate": [{ delayMs: 200, result: { value: "done" } }] });
    const first = page.evaluate("1");
    const others = Array.from({ length: 200 }, () => page.title());
    const settled = Promise.allSettled(others);
    await browser.close();
    assert.equal(await first, "done");
    assert.equal((await settled).at(-1).reason.kind, "Closed");
  });
});

describe("the messages for each method", { concurrency: true, timeout: 60_000 }, () => {
  const L = { css: "#a" };
  const first = { css: "#a", first: true };
  const cases = [
    ["goto", (page) => page.goto("http://a/"), null, ["page.goto", { url: "http://a/", timeoutMs: 30000 }]],
    ["goto with options", (page) => page.goto("http://a/", { waitUntil: "domcontentloaded", timeout: 5 }), null, ["page.goto", { url: "http://a/", waitUntil: "domcontentloaded", timeoutMs: 5 }]],
    ["title", (page) => page.title(), "title", ["page.title", { timeoutMs: 30000 }]],
    ["content", (page) => page.content(), "<html></html>", ["page.content", { timeoutMs: 30000 }]],
    ["evaluate a string", (page) => page.evaluate("1 + 1"), null, ["page.evaluate", { expression: "1 + 1", timeoutMs: 30000 }]],
    ["evaluate a function", (page) => page.evaluate((x) => x, { a: [1, null] }), null, ["page.evaluate", { function: "(x) => x", arg: { a: [1, null] }, timeoutMs: 30000 }]],
    ["evaluate with null", (page) => page.evaluate("async (x) => x", null), null, ["page.evaluate", { function: "async (x) => x", arg: null, timeoutMs: 30000 }]],
    ["waitForFunction", (page) => page.waitForFunction("window.a", undefined, { timeout: 3 }), undefined, ["page.waitForFunction", { expression: "window.a", timeoutMs: 3 }]],
    ["waitForFunction with an argument", (page) => page.waitForFunction("x => x", 1), undefined, ["page.waitForFunction", { function: "x => x", arg: 1, timeoutMs: 30000 }]],
    ["screenshot", (page) => page.screenshot({ timeout: 9, type: "png", fullPage: false }), Buffer.from("89504e47", "hex"), ["page.screenshot", { timeoutMs: 9 }]],
    ["setViewportSize", (page) => page.setViewportSize({ width: 10, height: 20 }), undefined, ["page.setViewport", { width: 10, height: 20, timeoutMs: 30000 }]],
    ["waitForSelector for hidden", (page) => page.waitForSelector("#a", { state: "hidden", timeout: 0 }), null, ["locator.waitFor", { locator: first, state: "hidden", timeoutMs: 4294967295 }]],
    ["click", (page) => page.locator("#a").click(), undefined, ["locator.click", { locator: L, timeoutMs: 30000 }]],
    ["check", (page) => page.locator("#a").check({ timeout: 0.1 }), undefined, ["locator.check", { locator: L, timeoutMs: 1 }]],
    ["uncheck", (page) => page.locator("#a").uncheck({ timeout: 1e12 }), undefined, ["locator.uncheck", { locator: L, timeoutMs: 4294967295 }]],
    ["fill", (page) => page.locator("#a").fill("b"), undefined, ["locator.fill", { locator: L, value: "b", timeoutMs: 30000 }]],
    ["press", (page) => page.locator("#a").press("Control+A"), undefined, ["locator.press", { locator: L, key: "Control+A", timeoutMs: 30000 }]],
    ["selectOption", (page) => page.locator("#a").selectOption(["b", { label: "c" }, { value: "d" }]), undefined, ["locator.selectOption", { locator: L, values: ["b", "c", "d"], timeoutMs: 30000 }]],
    ["selectOption of one", (page) => page.locator("#a").selectOption("b"), undefined, ["locator.selectOption", { locator: L, values: ["b"], timeoutMs: 30000 }]],
    ["selectOption of none", (page) => page.locator("#a").selectOption(null), undefined, ["locator.selectOption", { locator: L, values: [], timeoutMs: 30000 }]],
    ["waitFor", (page) => page.locator("#a").waitFor(), undefined, ["locator.waitFor", { locator: L, timeoutMs: 30000 }]],
    ["waitFor a state", (page) => page.locator("#a").waitFor({ state: "attached", timeout: 2 }), undefined, ["locator.waitFor", { locator: L, state: "attached", timeoutMs: 2 }]],
    ["textContent", (page) => page.locator("#a").textContent(), "text", ["locator.textContent", { locator: L, timeoutMs: 30000 }]],
    ["inputValue", (page) => page.locator("#a").inputValue(), "value", ["locator.inputValue", { locator: L, timeoutMs: 30000 }]],
    ["isVisible", (page) => page.locator("#a").isVisible(), true, ["locator.isVisible", { locator: L, timeoutMs: 30000 }]],
    ["count", (page) => page.locator("#a").count(), 2, ["locator.count", { locator: L, timeoutMs: 30000 }]],
    ["page.click", (page) => page.click("#a", { timeout: 4 }), undefined, ["locator.click", { locator: first, timeoutMs: 4 }]],
    ["page.fill", (page) => page.fill("#a", "b", { timeout: 4 }), undefined, ["locator.fill", { locator: first, value: "b", timeoutMs: 4 }]],
    ["page.press", (page) => page.press("#a", "Enter"), undefined, ["locator.press", { locator: first, key: "Enter", timeoutMs: 30000 }]],
    ["page.check", (page) => page.check("#a"), undefined, ["locator.check", { locator: first, timeoutMs: 30000 }]],
    ["page.uncheck", (page) => page.uncheck("#a"), undefined, ["locator.uncheck", { locator: first, timeoutMs: 30000 }]],
    ["page.selectOption", (page) => page.selectOption("#a", "b"), undefined, ["locator.selectOption", { locator: first, values: ["b"], timeoutMs: 30000 }]],
    ["page.textContent", (page) => page.textContent("#a"), "text", ["locator.textContent", { locator: first, timeoutMs: 30000 }]],
    ["page.inputValue", (page) => page.inputValue("#a"), "value", ["locator.inputValue", { locator: first, timeoutMs: 30000 }]],
    ["page.isVisible", (page) => page.isVisible("#a"), true, ["locator.isVisible", { locator: first, timeoutMs: 30000 }]],
    ["getByRole", (page) => page.getByRole("button", { name: "Save", exact: true }).last().click(), undefined, ["locator.click", { locator: { role: "button", name: "Save", exact: true, last: true }, timeoutMs: 30000 }]],
    ["getByText", (page) => page.getByText("a").nth(2).click(), undefined, ["locator.click", { locator: { text: "a", nth: 2 }, timeoutMs: 30000 }]],
    ["getByLabel", (page) => page.getByLabel("a", { exact: false }).nth(-1).click(), undefined, ["locator.click", { locator: { label: "a", exact: false, last: true }, timeoutMs: 30000 }]],
    ["getByTestId", (page) => page.getByTestId("a").first().first().click(), undefined, ["locator.click", { locator: { testId: "a", first: true }, timeoutMs: 30000 }]],
    ["unroute", (page) => page.unroute("**/a"), undefined, ["page.unroute", { pattern: "**/a" }]],
    ["toBeVisible", (page) => expect(page.locator("#a")).toBeVisible(), undefined, ["expect.visible", { locator: L, timeoutMs: 5000 }]],
    ["not.toBeVisible", (page) => expect(page.locator("#a")).not.toBeVisible({ timeout: 1 }), undefined, ["expect.hidden", { locator: L, timeoutMs: 1 }]],
    ["toBeHidden", (page) => expect(page.locator("#a")).toBeHidden({ timeout: 0 }), undefined, ["expect.hidden", { locator: L, timeoutMs: 4294967295 }]],
    ["not.toBeHidden", (page) => expect(page.locator("#a")).not.toBeHidden(), undefined, ["expect.visible", { locator: L, timeoutMs: 5000 }]],
    ["not.not.toBeHidden", (page) => expect(page.locator("#a")).not.not.toBeHidden(), undefined, ["expect.hidden", { locator: L, timeoutMs: 5000 }]],
    ["toHaveText", (page) => expect(page.locator("#a")).toHaveText("b"), undefined, ["expect.text", { locator: L, expected: { exact: "b" }, timeoutMs: 5000 }]],
    ["toContainText", (page) => expect(page.locator("#a")).toContainText("b"), undefined, ["expect.text", { locator: L, expected: { contains: "b" }, timeoutMs: 5000 }]],
    ["toHaveValue", (page) => expect(page.locator("#a")).toHaveValue("b"), undefined, ["expect.value", { locator: L, expected: "b", timeoutMs: 5000 }]],
    ["toHaveURL", (page) => expect(page).toHaveURL("**/b"), undefined, ["expect.url", { url: "**/b", timeoutMs: 5000 }]],
  ];
  for (const [name, act, result, [method, params]] of cases) {
    test(name, async (t) => {
      const { page, sent } = await mockPage(t);
      assert.deepEqual(await act(page), result);
      assert.deepEqual(sent(), [[method, { page: "p1", ...params }]]);
    });
  }

  test("contexts, cookies and storage", async (t) => {
    const cookies = [{ name: "a", value: "b", domain: "x", path: "/", expires: -1, httpOnly: false, secure: false, sameSite: null }];
    const state = { cookies, origins: [{ origin: "http://old", localStorage: [{ name: "k", value: "v" }] }] };
    const { browser, sent } = await mock(t, { "context.storageState": [{ result: state }, { result: state }], "context.cookies": [{ result: { cookies } }] });
    sent();
    const file = join(dir, "deep", "state.json");
    const context = await browser.newContext({ storageState: state, baseURL: "http://base/x/" });
    assert.deepEqual(browser.contexts(), [context]);
    const page = await context.newPage();
    assert.deepEqual(context.pages(), [page]);
    assert.equal(page.url(), "about:blank");
    assert.deepEqual(page.viewportSize(), { width: 1280, height: 720 });
    assert.deepEqual(await context.cookies(), cookies);
    await context.addCookies([{ name: "a", value: "b", url: "http://x/" }]);
    await context.clearCookies();
    await page.goto("y?z");
    assert.deepEqual(await context.storageState({ path: file }), state);
    assert.deepEqual(JSON.parse(readFileSync(file, "utf8")), state);
    await page.close();
    assert.equal(page.isClosed(), true);
    assert.deepEqual(context.pages(), []);
    await page.close();
    await browser.newContext({ storageState: file });
    await context.close();
    await context.close();
    assert.deepEqual(sent(), [
      ["browser.newContext", { browser: "b1", storageState: state }],
      ["context.newPage", { context: "c1" }],
      ["page.setViewport", { page: "p1", width: 1280, height: 720, timeoutMs: 30000 }],
      ["context.cookies", { context: "c1" }],
      ["context.addCookies", { context: "c1", cookies: [{ name: "a", value: "b", url: "http://x/" }] }],
      ["context.clearCookies", { context: "c1" }],
      ["page.goto", { page: "p1", url: "http://base/x/y?z", timeoutMs: 30000 }],
      ["context.storageState", { context: "c1", origins: ["http://old", "http://mock"] }],
      ["page.close", { page: "p1", timeoutMs: 30000 }],
      ["browser.newContext", { browser: "b1", storageState: state }],
      ["context.close", { context: "c1" }],
    ]);
    await assert.rejects(context.newPage(), { kind: "Closed" });
    await assert.rejects(page.title(), { kind: "Closed" });
  });

  test("a page of browser.newPage() takes its context with it", async (t) => {
    const { browser, sent } = await mock(t);
    const page = await browser.newPage({ viewport: { width: 5, height: 6 } });
    await page.close();
    assert.equal(page.isClosed(), true);
    assert.deepEqual(browser.contexts(), []);
    assert.deepEqual(sent().slice(2), [["browser.newContext", { browser: "b1" }], ["context.newPage", { context: "c1" }], ["page.setViewport", { page: "p1", width: 5, height: 6, timeoutMs: 30000 }], ["context.close", { context: "c1" }]]);
  });

  test("the default time limit of a page comes before that of its context", async (t) => {
    const { page, sent } = await mockPage(t);
    page.context().setDefaultTimeout(100);
    await page.title();
    page.setDefaultTimeout(0);
    await page.title();
    await expect(page).toHaveURL("**");
    assert.deepEqual(sent().map(([, { timeoutMs }]) => timeoutMs), [100, 4294967295, 5000]);
    for (const wrong of [-1, NaN, "5"]) {
      assert.throws(() => page.setDefaultTimeout(wrong), TypeError);
      await assert.rejects(page.locator("a").click({ timeout: wrong }), TypeError);
    }
  });

  test("waitForURL waits for the page as well", async (t) => {
    const { page, sent } = await mockPage(t, {}, { context: { baseURL: "http://base" } });
    await page.waitForURL("/a/{b,c}/*", { timeout: 60_000 });
    await page.waitForURL("**/a", { waitUntil: "domcontentloaded" });
    const [[first, { timeoutMs, ...params }], [second, { timeoutMs: left, ...ready }], [, { url }], [, { expression }]] = sent();
    assert.deepEqual([first, timeoutMs, params], ["page.waitForURL", 60_000, { page: "p1", url: "http://base/a/{b,c}/*" }]);
    assert.deepEqual([second, ready], ["page.waitForFunction", { page: "p1", expression: "document.readyState === 'complete'" }]);
    assert.ok(left > 50_000 && left <= 60_000);
    assert.deepEqual([url, expression], ["**/a", "document.readyState !== 'loading'"]);
  });

  test("addresses are whole, relative or globs", async (t) => {
    const { page, sent } = await mockPage(t, {}, { context: { baseURL: "http://base/x/y" } });
    for (const url of ["HTTP://Example.com", "http://*.com/**", "**/a", "z", "/{a,b}?q=1", "{http,https}://a/"]) await expect(page).toHaveURL(url);
    assert.deepEqual(sent().map(([, { url }]) => url), ["http://example.com/", "http://*.com/**", "**/a", "http://base/x/z", "http://base/{a,b}?q=1", "{http,https}://a/"]);
  });

  test("a string is a function only if it is one", async (t) => {
    const { page, sent } = await mockPage(t);
    const functions = ["() => 1", "x => x", " async (x) => x", "function () { return 1; }", "async function f(x) {}", "({ a }, [b] = [(() => 1)()]) => a", "/* a */ // b\n (x) =>\n x", "async => 1", "async x => 1"];
    const expressions = ["(() => 1)()", "(x)", "[1].map((x) => x)", "functions", "async(1)", "(a)(b).then((x) => x)", "'() => 1'", "((x) => x)(1)", "document.title"];
    for (const text of [...functions, ...expressions]) await page.evaluate(text);
    const all = sent().map(([, params]) => params);
    assert.deepEqual(all.flatMap((params) => params.function ?? []), functions);
    assert.deepEqual(all.flatMap((params) => params.expression ?? []), expressions);
  });

  test("a method of an object is sent as a function", async (t) => {
    const { page, sent } = await mockPage(t);
    const own = { plain(x) { return x; }, async late() {}, function() {} };
    for (const method of Object.values(own)) await page.evaluate(method);
    assert.deepEqual(sent().map(([, params]) => params.function), ["function plain(x) { return x; }", "async function late() {}", "function function() {}"].slice(0, 2).concat("function() {}"));
    await assert.rejects(page.evaluate(Math.max), TypeError);
  });

  test("selectors of Playwright that have an equal", async (t) => {
    const { page, sent } = await mockPage(t);
    for (const selector of ["css=li > a", "text=Sign in", "text='Sign in'", '"Sign \\"in\\""', "data-testid=a", " [title='a >> b:visible'] "]) await page.locator(selector).count();
    assert.deepEqual(sent().map(([, { locator }]) => locator), [{ css: "li > a" }, { text: "Sign in" }, { text: "Sign in", exact: true }, { text: 'Sign "in"', exact: true }, { testId: "a" }, { css: "[title='a >> b:visible']" }]);
  });

  test("a locator says how it was made", async (t) => {
    const { page } = await mockPage(t);
    assert.equal(String(page.locator("a[title='b']").first()), "locator('a[title=\\'b\\']').first()");
    assert.equal(`${page.getByRole("button", { name: "Save", exact: true }).nth(3)}`, "getByRole('button', { name: 'Save', exact: true }).nth(3)");
    assert.deepEqual([page.getByText("a").last(), page.getByLabel("a"), page.getByTestId("a")].map(String), ["getByText('a').last()", "getByLabel('a')", "getByTestId('a')"]);
  });

  test("a screenshot is saved", async (t) => {
    const { page } = await mockPage(t);
    const path = join(dir, "shots", "a.png");
    const image = await page.screenshot({ path });
    assert.ok(Buffer.isBuffer(image));
    assert.deepEqual(readFileSync(path), image);
  });
});

describe("where the page is", { concurrency: true, timeout: 60_000 }, () => {
  test("the question goes right behind the call, and is answered with it", async (t) => {
    const { page, sent, all } = await mockPage(t, { "page.url": [{ result: { url: "http://a/1" } }, { result: { url: "http://a/2" } }], "locator.click": [{ delayMs: 50 }] });
    await Promise.all([page.goto("http://a/"), page.click("a", { timeout: 9000 })]);
    assert.equal(page.url(), "http://a/2");
    assert.deepEqual(sent({ withUrls: true }).map(([method, { timeoutMs }]) => [method, timeoutMs]), [["page.goto", 30000], ["page.url", 5000], ["locator.click", 9000], ["page.url", 5000]]);
    const ids = all().map(({ id }) => id);
    assert.deepEqual(ids, ids.toSorted((a, b) => a - b));
  });

  test("a failure of the question alone does not matter", async (t) => {
    const { page } = await mockPage(t, { "page.url": [{ result: { url: "http://a/1" } }, failure("BrowserRefused", "Execution context was destroyed."), failure("Timeout")] });
    await page.goto("http://a/");
    await page.click("a");
    await page.click("a");
    assert.equal(page.url(), "http://a/1");
  });

  for (const kind of ["EventsLost", "RouteFailed"]) {
    test(`${kind} is told, whoever gets it`, async (t) => {
      const { page } = await mockPage(t, { "page.url": [failure(kind, "one"), failure(kind, "two")], "locator.click": [{}, failure("AmbiguousLocator", "x")], "page.title": [failure(kind, "three")] });
      await assert.rejects(page.click("a"), { kind, detail: "one" });
      await assert.rejects(page.click("a"), { kind: "AmbiguousLocator" });
      await assert.rejects(page.title(), { kind, detail: "two" });
      await assert.rejects(page.title(), { kind, detail: "three" });
      await page.title();
    });
  }
});

describe("errors", { concurrency: true, timeout: 60_000 }, () => {
  for (const kind of ["Timeout", "ElementNotFound", "ElementNotClickable", "ElementNotReady"]) {
    test(`${kind} is a TimeoutError`, async (t) => {
      const { page } = await mockPage(t, { "locator.click": [failure(kind, "the reason")] });
      await assert.rejects(page.click("#a", { timeout: 77 }), (error) => {
        assert.ok(error instanceof TimeoutError && error instanceof LoupeError);
        assert.deepEqual([error.name, error.kind, error.detail, error.message], ["TimeoutError", kind, "the reason", "locator.click: Timeout 77ms exceeded: the reason"]);
        assert.match(error.stack, /^TimeoutError: locator\.click.*\n[^]*mock\.test\.js/);
        return true;
      });
    });
  }

  test("other kinds keep their names, also new ones", async (t) => {
    const { page } = await mockPage(t, { "locator.click": [failure("AmbiguousLocator", 'locator("li") matches 2 elements'), failure("WrongElement", "x"), failure("PressInterrupted", "y"), failure("BrandNew"), { error: { code: -32602, kind: "InvalidParams", detail: "params.x" } }] });
    const click = () => page.locator("li").click();
    await assert.rejects(click(), { name: "LoupeError", kind: "AmbiguousLocator", message: 'locator.click: strict mode violation: locator("li") matches 2 elements' });
    await assert.rejects(click(), { name: "LoupeError", kind: "WrongElement", message: "locator.click: WrongElement: x" });
    await assert.rejects(click(), { name: "LoupeError", kind: "PressInterrupted", message: "locator.click: PressInterrupted: y" });
    await assert.rejects(click(), { name: "LoupeError", kind: "BrandNew", message: "locator.click: BrandNew" });
    await assert.rejects(click(), { name: "LoupeError", kind: "InvalidParams" });
  });

  test("an expectation that fails has an error of its own", async (t) => {
    const { page } = await mockPage(t, { "expect.visible": [failure("ExpectationFailed", "expected x, but y"), failure("AmbiguousLocator", "z")] });
    await assert.rejects(expect(page.locator("a")).toBeVisible(), (error) => error instanceof ExpectationError && error.name === "ExpectationError" && /expected x, but y/.test(error.message));
    await assert.rejects(expect(page.locator("a")).toBeVisible(), /strict mode violation: z/);
  });
});

describe("expectations that are tried again here", { concurrency: true, timeout: 60_000 }, () => {
  const texts = (...list) => ({ "locator.textContent": list.map((text) => (typeof text === "string" ? { result: { text } } : text)) });
  const locate = async (t, steps) => {
    const { page, sent } = await mockPage(t, steps);
    return { locator: page.locator("#a"), page, sent };
  };

  test("a RegExp waits until it matches, with the time that is left", async (t) => {
    const { locator, sent } = await locate(t, texts("0", failure("ElementNotFound"), "x 42"));
    await expect(locator).toHaveText(/\d{2}$/g, { timeout: 10_000 });
    const limits = sent().map(([method, { timeoutMs }]) => (assert.equal(method, "locator.textContent"), timeoutMs));
    assert.equal(limits.length, 3);
    assert.ok(limits[0] === 10_000 && limits[2] < limits[1] && limits[1] < limits[0] && limits[2] > 5_000);
  });

  test("it fails with what was there last", async (t) => {
    const { locator } = await locate(t);
    await assert.rejects(expect(locator).toContainText(/b/, { timeout: 150 }), { name: "ExpectationError", kind: "ExpectationFailed", message: "expect(locator('#a')).toContainText(/b/): Timeout 150ms exceeded: it is 'text'" });
    await assert.rejects(expect(locator).not.toContainText("te", { timeout: 50 }), { message: "expect(locator('#a')).not.toContainText('te'): Timeout 50ms exceeded: it is 'text'" });
  });

  test("not() needs an element, and compares white space as the others do", async (t) => {
    const missing = failure("ElementNotFound", "nothing matches");
    const { locator } = await locate(t, texts(" a \n b ", "a b c", missing, missing, missing));
    await expect(locator).not.toHaveText("a b");
    await assert.rejects(expect(locator).not.toHaveText("a b", { timeout: 1 }), { name: "ExpectationError", message: /nothing matches/ });
  });

  test("what waiting does not help fails at once", async (t) => {
    const { locator, sent } = await locate(t, texts(failure("AmbiguousLocator", "x")));
    await assert.rejects(expect(locator).not.toHaveText("a"), { kind: "AmbiguousLocator", message: /strict mode violation/ });
    assert.equal(sent().length, 1);
  });

  test("values", async (t) => {
    const { locator } = await locate(t, { "locator.inputValue": ["a", " b", "b"].map((value) => ({ result: { value } })) });
    await expect(locator).toHaveValue(/^b$/);
    await expect(locator).not.toHaveValue("a");
  });

  test("addresses", async (t) => {
    const urls = ["http://a/1", "http://a/2", "http://a/3", "http://a/x/y", "http://a/z"];
    const { page } = await locate(t, { "page.url": [...urls.slice(0, 2).map((url) => ({ result: { url } })), failure("BrowserRefused"), ...urls.slice(2).map((url) => ({ result: { url } }))] });
    await page.waitForURL(/2$/);
    assert.equal(page.url(), "http://a/2");
    await expect(page).toHaveURL(/3$/);
    await expect(page).not.toHaveURL("http://a/{x,q}/*");
    assert.equal(page.url(), "http://a/z");
    await assert.rejects(page.waitForURL(/nowhere/, { timeout: 5 }), { name: "TimeoutError", message: /page\.waitForURL: Timeout 5ms exceeded.*nowhere.*http:\/\/mock\// });
  });

  test("globs mean here what they mean in the daemon", async (t) => {
    const { page } = await locate(t);
    const holds = async (glob) => {
      const own = expect(page).not.toHaveURL(glob, { timeout: 1 });
      return own.then(() => false, (error) => error.name === "ExpectationError");
    };
    for (const glob of ["**", "http://mock/", "http://*/", "http://{x,mo{b,ck}}/", "**mock**"]) assert.equal(await holds(glob), true, glob);
    for (const glob of ["*", "http://moc", "http://m.ck/", "http://{x,y}/", "http://mock/?", "http://mock/{", "http://mock/,"]) assert.equal(await holds(glob), false, glob);
  });
});

describe("routes", { concurrency: true, timeout: 60_000 }, () => {
  const asks = (...routes) => ({ "page.goto": [{ routes: routes.map((route) => ({ pattern: "**/api", url: "http://a/api", ...route })) }] });
  const decisions = (sent) => sent().filter(([method]) => method === "route.decide").map(([, params]) => params);

  test("a handler sees the request, and each decision has its form", async (t) => {
    const file = join(dir, "data.svg");
    writeFileSync(file, "<svg/>");
    const acts = [
      [(route) => route.fulfill(), { fulfill: {} }],
      [(route) => route.fulfill({ status: 404, headers: { "X-A": 1, "content-type": "a/b" }, body: "b" }), { fulfill: { status: 404, headers: [{ name: "X-A", value: "1" }, { name: "content-type", value: "a/b" }], body: "b" } }],
      [(route) => route.fulfill({ contentType: "c/d", headers: { "Content-Type": "a/b" }, body: Buffer.from([255]) }), { fulfill: { headers: [], contentType: "c/d", bodyBase64: "/w==" } }],
      [(route) => route.fulfill({ json: { a: 1 } }), { fulfill: { contentType: "application/json", body: '{"a":1}' } }],
      [(route) => route.fulfill({ path: file }), { fulfill: { contentType: "image/svg+xml", bodyBase64: "PHN2Zy8+" } }],
      [(route) => route.continue(), { continue: {} }],
      [(route) => route.continue({ url: "http://b/", method: "POST", headers: { a: "b" }, postData: "x" }), { continue: { url: "http://b/", method: "POST", headers: [{ name: "a", value: "b" }], postData: "x" } }],
      [(route) => route.continue({ postData: { a: 1 } }), { continue: { postData: '{"a":1}' } }],
      [(route) => route.continue({ postData: new Uint8Array([255]) }), { continue: { postDataBase64: "/w==" } }],
      [(route) => route.abort(), { abort: "Failed" }],
      [(route) => route.abort("blockedbyclient"), { abort: "BlockedByClient" }],
    ];
    const first = { method: "POST", resourceType: "XHR", headers: [{ name: "Accept", value: "a" }, { name: "accept", value: "b" }], postData: "é" };
    const { page, sent } = await mockPage(t, asks(first, { postDataBase64: "aGk=" }, ...acts.slice(2).map(() => ({}))));
    const seen = [];
    await page.route("**/api", (route, request) => {
      assert.equal(route.request(), request);
      seen.push([request.url(), request.method(), request.resourceType(), request.headers(), request.postData()]);
      return acts[seen.length - 1][0](route);
    });
    assert.deepEqual(sent(), [["page.route", { page: "p1", pattern: "**/api", callback: true, timeoutMs: 30000 }]]);
    await page.goto("http://a/");
    assert.deepEqual(seen[0], ["http://a/api", "POST", "xhr", { accept: "a, b" }, "é"]);
    assert.deepEqual([seen[1][4], seen[2][4]], ["hi", null]);
    assert.deepEqual(decisions(sent), acts.map(([, decision], index) => ({ request: `r${index + 1}`, decision })));
  });

  test("a call from a handler that has not decided fails at once", async (t) => {
    const { browser, page, sent } = await mockPage(t, asks({}));
    const errors = [];
    await page.route("**/api", async (route) => {
      const calls = [() => page.evaluate("1"), () => page.locator("a").click(), () => page.context().cookies(), () => expect(page).toHaveURL("**"), () => page.close(), () => page.context().close(), () => browser.close(), () => browser.newPage()];
      await new Promise((resolve) => setTimeout(resolve, 1));
      for (const call of calls) await call().catch((error) => errors.push(error));
      assert.equal(page.url(), "about:blank");
      await route.fulfill();
      await page.title();
      errors.push("decided");
    });
    await page.goto("http://a/");
    while (errors.at(-1) !== "decided") await new Promise((resolve) => setImmediate(resolve));
    assert.equal(errors.length, 9);
    for (const error of errors.slice(0, -1)) {
      assert.equal(error.kind, "RouteDeadlock");
      assert.match(error.message, /has not decided/);
    }
    assert.deepEqual(sent().map(([method]) => method), ["page.route", "page.goto", "route.decide", "page.title"]);
    await page.title();
  });

  test("other calls and other browsers are not held back by a handler", async (t) => {
    const { page: other } = await mockPage(t);
    const { page } = await mockPage(t, asks({}));
    let title;
    await page.route("**/api", async (route) => {
      title = await other.title();
      await route.abort();
    });
    const [, own] = await Promise.all([page.goto("http://a/"), page.title()]);
    assert.deepEqual([title, own], ["title", "title"]);
  });

  test("a second decision is refused", async (t) => {
    const { page, sent } = await mockPage(t, asks({}));
    let second;
    await page.route("**/api", async (route) => {
      await route.fulfill();
      second = await route.continue().catch((error) => error);
    });
    await page.goto("http://a/");
    while (!second) await new Promise((resolve) => setImmediate(resolve));
    assert.match(second.message, /already handled/);
    assert.equal(decisions(sent).length, 1);
    await page.title();
  });

  test("a handler that throws aborts the request, and the call says so", async (t) => {
    const { page, sent } = await mockPage(t, asks({}));
    const oops = new RangeError("oops");
    await page.route("**/api", () => {
      throw oops;
    });
    await assert.rejects(page.goto("http://a/"), oops);
    assert.deepEqual(decisions(sent), [{ request: "r1", decision: { abort: "Failed" } }]);
    await page.title();
  });

  test("its error comes before the failure that it caused", async (t) => {
    const steps = asks({});
    Object.assign(steps["page.goto"][0], failure("PageUnreachable", "net::ERR_FAILED"));
    const { page } = await mockPage(t, steps);
    await page.route("**/api", async () => assert.fail("not this one"));
    await assert.rejects(page.goto("http://a/"), { name: "AssertionError", message: "not this one" });
  });

  test("an error that no call has told is told when the page is closed", async (t) => {
    const { page } = await mockPage(t, asks({}));
    await page.route("**/api", async (route) => {
      await route.fulfill();
      await new Promise((resolve) => setTimeout(resolve, 30));
      throw new Error("late");
    });
    await page.goto("http://a/");
    await new Promise((resolve) => setTimeout(resolve, 80));
    await assert.rejects(page.close(), { message: "late" });
    assert.equal(page.isClosed(), true);
  });

  test("what a handler throws later is told by whatever is closed next, or is a warning", async (t) => {
    const steps = { "page.goto": [{ routes: ["a", "b", "c"].map((name) => ({ pattern: "**", url: `http://${name}/` })) }] };
    const browser = await chromium.launch({ loupePath: [process.execPath, MOCK, JSON.stringify({ steps })] });
    t.after(() => browser.close().catch(() => {}));
    const context = await browser.newContext();
    const page = await context.newPage();
    const fail = {};
    await page.route("**", async (route, request) => {
      await route.fulfill();
      await new Promise((resolve) => (fail[request.url()[7]] = resolve));
      throw new Error(`late ${request.url()}`);
    });
    await page.goto("http://x/");
    const wait = () => new Promise((resolve) => setImmediate(resolve));
    await page.close();
    fail.a();
    await wait();
    await assert.rejects(context.close(), { message: "late http://a/" });
    fail.b();
    await wait();
    await assert.rejects(browser.close(), { message: "late http://b/" });
    const warned = once(process, "warning");
    fail.c();
    const [warning] = await warned;
    assert.equal(warning.name, "LoupeWarning");
    assert.match(warning.message, /Error: late http:\/\/c\//);
  });

  test("a decision that fails is told, although the handler did not wait for it", async (t) => {
    const { page, sent } = await mockPage(t, { "page.goto": [1, 2, 3].map(() => ({ routes: [{ pattern: "**/api", url: "http://a/api" }] })) });
    const wrong = [{ path: join(dir, "missing.json") }, { status: 9999 }, { response: {} }];
    await page.route("**/api", (route) => {
      route.fulfill(wrong.shift());
    });
    for (const expected of [{ code: "ENOENT" }, { kind: "InvalidParams" }, { kind: "Unsupported" }]) await assert.rejects(page.goto("http://a/"), expected);
    assert.deepEqual(decisions(sent).map(({ decision }) => decision.abort ?? decision.fulfill), ["Failed", { status: 9999 }, "Failed", "Failed"]);
    await page.title();
  });

  const REFUSED = { fulfill: { status: 9999 } };
  /** What the handler does fails with what is `expected`, once, and then these are its decisions. */
  const failing = (name, handler, expected, wanted) =>
    test(name, async (t) => {
      const { page, sent } = await mockPage(t, asks({}));
      await page.route("**/api", handler);
      const act = async () => {
        await page.goto("http://a/");
        await page.title(); // An error after the decision can come too late for goto().
      };
      await assert.rejects(act, expected);
      assert.deepEqual(decisions(sent).map(({ decision }) => decision), wanted);
      await page.title();
    });

  failing("a second decision does not hide that the first was refused", (route) => {
    route.fulfill({ status: 9999 });
    route.continue();
  }, { kind: "InvalidParams" }, [REFUSED, { abort: "Failed" }]);

  failing("a handler that throws while its decision is refused", (route) => {
    route.fulfill({ status: 9999 });
    throw new RangeError("oops");
  }, { name: "RangeError", message: "oops" }, [REFUSED, { abort: "Failed" }]);

  failing("a handler that throws after a good decision", (route) => {
    route.fulfill();
    throw new RangeError("oops");
  }, { name: "RangeError", message: "oops" }, [{ fulfill: {} }]);

  failing("a second decision that a handler waits for is an error of it", async (route) => {
    await route.fulfill();
    await route.continue();
  }, { kind: "RouteHandled" }, [{ fulfill: {} }]);

  failing("a second decision says why there was no first one", async (route) => {
    route.fulfill({ status: 9999 });
    await route.continue();
  }, (error) => error.kind === "RouteHandled" && error.cause.kind === "InvalidParams", [REFUSED, { abort: "Failed" }]);

  test("another decision can follow a refused one, although the handler waits for neither", async (t) => {
    const { page, sent } = await mockPage(t, asks({}));
    await page.route("**/api", (route) => void route.fulfill({ status: 9999 }).catch(() => route.continue()));
    await page.goto("http://a/");
    await page.title();
    assert.deepEqual(decisions(sent).map(({ decision }) => decision), [REFUSED, { continue: {} }]);
  });

  test("a decision that is refused while the page is being closed", async (t) => {
    const { page, sent } = await mockPage(t, asks({}));
    let closed;
    await page.route("**/api", (route) => {
      route.fulfill({ status: 9999 }).catch(() => {});
      closed = page.close();
      return new Promise(() => {});
    });
    await page.goto("http://a/");
    await closed;
    assert.deepEqual(decisions(sent).map(({ decision }) => decision), [REFUSED, { abort: "Aborted" }]);
  });

  test("what a handler throws is told, although everything was closed before it decided", async (t) => {
    for (const end of ["page", "daemon"]) {
      const browser = await chromium.launch({ loupePath: [process.execPath, MOCK, JSON.stringify({ steps: asks({}, {}) })] });
      t.after(() => browser.close().catch(() => {}));
      const context = await browser.newContext();
      const page = await context.newPage();
      let fail;
      const isAsked = new Promise((resolve) => {
        page.route("**/api", async (route) => {
          await new Promise((own) => resolve((fail = own)));
          await route.fulfill().catch((error) => assert.equal(error.kind, "UnknownRouteRequest"));
          throw new RangeError("oops");
        });
      });
      const loaded = page.goto("http://a/").catch((error) => error);
      await isAsked;
      if (end === "page") await page.close();
      else browser._connection.abandon(new LoupeError("gone", "DaemonExited"));
      await loaded;
      fail();
      await new Promise((resolve) => setImmediate(resolve));
      await assert.rejects(end === "page" ? context.close() : browser.close(), { name: "RangeError", message: "oops" }, end);
    }
  });

  test("a decision that is refused leaves the route open for another one", async (t) => {
    const { page, sent } = await mockPage(t, asks({}, {}));
    let count = 0;
    let refusal;
    await page.route("**/api", async (route) => {
      if (++count === 1) {
        refusal = await route.fulfill({ status: 99 }).catch((error) => error);
        await assert.rejects(route.abort("nonsense"), { kind: "InvalidValue" });
        return route.fulfill({ status: 200 });
      }
      return route.fulfill({ status: 1000 });
    });
    await assert.rejects(page.goto("http://a/"), { kind: "InvalidParams" });
    assert.equal(refusal.kind, "InvalidParams");
    assert.deepEqual(decisions(sent).map(({ decision }) => decision), [{ fulfill: { status: 99 } }, { fulfill: { status: 200 } }, { fulfill: { status: 1000 } }, { abort: "Failed" }]);
  });

  test("a handler can keep the route and decide later", async (t) => {
    const { page } = await mockPage(t, asks({}));
    const kept = new Promise((resolve) => page.route("**/api", (route) => void resolve(route)));
    const loaded = page.goto("http://a/");
    await (await kept).continue();
    await loaded;
  });

  test("a decision that comes too late is refused, and the page tells why", async (t) => {
    const { page } = await mockPage(t, asks({ giveUp: { afterMs: 20, kind: "Timeout" } }));
    let kept;
    await page.route("**/api", (route) => void (kept = route));
    await assert.rejects(page.goto("http://a/"), { kind: "RouteTimeout", message: /http:\/\/a\/api was given up: no decision came/ });
    await assert.rejects(kept.fulfill(), { kind: "UnknownRouteRequest", message: /given up/ });
    await page.title();
  });

  test("the latest handler wins, and nobody is asked after unroute()", async (t) => {
    const { page, sent } = await mockPage(t, { "page.goto": [1, 2].map(() => ({ routes: [{ pattern: "**/api", url: "http://a/api" }] })) });
    const seen = [];
    const own = (route) => (seen.push("own"), route.abort());
    await page.route("**/api", (route) => (seen.push("first"), route.abort()));
    await page.route("**/api", own);
    await page.goto("http://a/");
    await assert.rejects(page.unroute("**/api", own), isUnsupported);
    await page.unroute("**/api", () => {});
    await page.unroute("**/api");
    await page.goto("http://a/");
    assert.deepEqual(seen, ["own"]);
    assert.deepEqual(decisions(sent).map(({ decision }) => decision), [{ abort: "Failed" }, { continue: {} }]);
    assert.equal(sent().length, 0);
  });

  test("closing a page decides for its routes", async (t) => {
    const { page, sent } = await mockPage(t, asks({}, {}));
    let asked;
    const isAsked = new Promise((resolve) => (asked = resolve));
    await page.route("**/api", () => (asked(), new Promise(() => {})));
    const loaded = page.goto("http://a/");
    await isAsked;
    await page.close();
    await loaded;
    assert.deepEqual(decisions(sent).map(({ decision }) => decision), [{ abort: "Aborted" }, { abort: "Aborted" }]);
  });
});

describe("what is not supported is refused at once", { concurrency: true, timeout: 60_000 }, () => {
  const refused = {
    "headless: false": () => chromium.launch({ headless: false }),
    "a channel": () => chromium.launch({ channel: "chrome" }),
    "another transport": () => chromium.launch({ transport: "smoke" }),
    launchPersistentContext: async () => chromium.launchPersistentContext(dir),
    slowMo: () => chromium.connectOverCDP("http://a", { slowMo: 1 }),
    userAgent: (page, browser) => browser.newContext({ userAgent: "x" }),
    deviceScaleFactor: (page, browser) => browser.newPage({ deviceScaleFactor: 2 }),
    networkidle: (page) => page.goto("http://a/", { waitUntil: "networkidle" }),
    commit: (page) => page.waitForURL("**", { waitUntil: "commit" }),
    referer: (page) => page.goto("http://a/", { referer: "b" }),
    fullPage: (page) => page.screenshot({ fullPage: true }),
    jpeg: (page) => page.screenshot({ path: "a.jpeg" }),
    clip: (page) => page.screenshot({ clip: {} }),
    polling: (page) => page.waitForFunction("1", undefined, { polling: 100 }),
    "an argument for an expression": (page) => page.evaluate("1", 2),
    "a date as an argument": (page) => page.evaluate((x) => x, { a: [new Date()] }),
    "NaN as an argument": (page) => page.evaluate((x) => x, NaN),
    "undefined in a list": (page) => page.evaluate((x) => x, [undefined]),
    "a function as an argument": (page) => page.evaluate((x) => x, { a() {} }),
    "a BigInt as an argument": (page) => page.evaluate((x) => x, 1n),
    xpath: async (page) => page.locator("//a"),
    "xpath=": async (page) => page.locator("xpath=//a"),
    ">>": (page) => page.click("a >> b"),
    ":has-text": (page) => page.click("a:has-text('b')"),
    ":visible": (page) => page.isVisible("a:visible"),
    "role=": async (page) => page.locator("role=button"),
    "text=/a/": async (page) => page.locator("text=/a/i"),
    hasText: async (page) => page.locator("a", { hasText: "b" }),
    "a RegExp as name": async (page) => page.getByRole("button", { name: /a/ }),
    "checked: true": async (page) => page.getByRole("checkbox", { checked: true }),
    "a RegExp as text": async (page) => page.getByText(/a/),
    "a RegExp as label": async (page) => page.getByLabel(/a/),
    "a RegExp as testId": async (page) => page.getByTestId(/a/),
    "locator.locator": async (page) => page.locator("a").locator("b"),
    "locator.filter": async (page) => page.locator("a").filter({ hasText: "b" }),
    "nth of first": async (page) => page.locator("a").first().nth(1),
    "nth(-2)": async (page) => page.locator("a").nth(-2),
    force: (page) => page.click("a", { force: true }),
    button: (page) => page.locator("a").click({ button: "right" }),
    delay: (page) => page.press("a", "b", { delay: 5 }),
    state: (page) => page.locator("a").waitFor({ state: "gone" }),
    index: (page) => page.selectOption("a", { index: 1 }),
    "page.on": async (page) => page.on("console", () => {}),
    "page.keyboard": async (page) => page.keyboard.press("a"),
    "page.reload": async (page) => page.reload(),
    "a RegExp for a route": (page) => page.route(/a/, () => {}),
    "a function for a route": (page) => page.route(() => true, () => {}),
    times: (page) => page.route("**", () => {}, { times: 1 }),
    "a function for an address": (page) => page.waitForURL(() => true),
    "context.route": async (page) => page.context().route("**", () => {}),
    "cookies of an address": (page) => page.context().cookies("http://a/"),
    "some cookies": (page) => page.context().clearCookies({ name: "a" }),
    partitionKey: (page) => page.context().addCookies([{ name: "a", value: "b", url: "http://a/", partitionKey: "c" }]),
    indexedDB: (page) => page.context().storageState({ indexedDB: true }),
    "expect(5)": async () => expect(5),
    "a message": async (page) => expect(page, "a"),
    ignoreCase: (page) => expect(page.locator("a")).toHaveText("b", { ignoreCase: true }),
    "a list of texts": (page) => expect(page.locator("a")).toHaveText(["b"]),
    toHaveCount: async (page) => expect(page.locator("a")).toHaveCount(1),
    toHaveTitle: async (page) => expect(page).toHaveTitle("a"),
  };
  test("each of them", async (t) => {
    const { browser, page, sent } = await mockPage(t);
    for (const [name, act] of Object.entries(refused)) await assert.rejects(act(page, browser), isUnsupported, name);
    assert.deepEqual(sent({ withUrls: true }), []);
  });

  test("values that Playwright has by default are fine", async (t) => {
    const { page } = await mockPage(t);
    await page.screenshot({ fullPage: false, clip: undefined });
    await page.waitForFunction("1", undefined, { polling: "raf" });
    await page.close({ runBeforeUnload: false });
  });

  test("what is wrong in Playwright as well is a TypeError", async (t) => {
    const { page, sent } = await mockPage(t);
    for (const act of [() => page.fill("a", 5), () => page.goto(), () => page.click("a", 500), () => page.route("**"), () => page.evaluate(5), () => page.setViewportSize({ width: 1 }), () => page.locator("a").press(null)]) await assert.rejects(act, TypeError);
    assert.deepEqual(sent(), []);
  });
});
