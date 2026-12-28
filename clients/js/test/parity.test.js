// The client with the real loupe and a browser. Needs --loupe-bin, see README.md.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { after, before, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { chromium, expect } from "loupe-client";

const { values: flags } = parseArgs({ options: { "loupe-bin": { type: "string" }, "no-sandbox": { type: "boolean" } } });
const loupePath = flags["loupe-bin"];
const skip = !loupePath && "--loupe-bin is not given";
// Without a GPU it only takes longer until Chromium has found out.
const launchOptions = { loupePath, args: ["--disable-gpu"], ...(flags["no-sandbox"] && { chromiumSandbox: false }) };

const INDEX = `<!doctype html><html lang="en"><head><title>Shop</title></head><body>
<h1>Hello   <b>world</b></h1>
<ul><li>one</li><li>two</li><li>three</li></ul>
<a href="/next">Next page</a>
<label>Email <input id="email" type="email"></label>
<label><input id="agree" type="checkbox"> I agree</label>
<select id="color" aria-label="Color"><option value="r">Red</option><option value="b">Blue</option></select>
<select id="many" multiple><option>x</option><option>y</option><option>z</option></select>
<button id="save" onclick="this.dataset.count = (this.dataset.count ?? 0) * 1 + 1; count.textContent = 'saved ' + this.dataset.count">Save</button>
<button disabled id="late" onclick="count.textContent = 'late'">Late</button>
<p id="count" data-testid="count">nothing</p>
<p id="hidden" style="display: none">secret</p>
<input id="keys" onkeydown="this.dataset.key = event.key">
<script>
  window.ready = true;
  const count = document.getElementById("count");
  window.enableLate = () => setTimeout(() => (late.disabled = false), 150);
  window.addLater = (html, delay) => setTimeout(() => document.body.insertAdjacentHTML("beforeend", html), delay);
</script></body></html>`;

/** Answers with the page above, or with what the request was at /echo. */
function answer(request, response) {
  const { pathname } = new URL(request.url, "http://x");
  const send = (type, body, headers = {}) => response.writeHead(200, { "Content-Type": `${type}; charset=utf-8`, "Cache-Control": "no-store", ...headers }).end(body);
  if (pathname === "/echo") {
    let body = "";
    request.on("data", (chunk) => (body += chunk)).on("end", () => send("application/json", JSON.stringify({ method: request.method, url: request.url, custom: request.headers["x-custom"], cookie: request.headers.cookie, body })));
  } else if (pathname === "/slow") setTimeout(() => send("text/html", "slow"), 3_000);
  else if (pathname === "/csp") send("text/html", "<title>strict</title>", { "Content-Security-Policy": "default-src 'none'" });
  else if (pathname === "/next") send("text/html", "<title>Next</title><h1>Next</h1>");
  else if (pathname === "/login") send("text/html", "<script>localStorage.setItem('user', 'Ada'); localStorage.setItem('é', '🎭')</script>in", { "Set-Cookie": "session=abc; HttpOnly; Path=/" });
  else send("text/html", INDEX);
}

const dir = mkdtempSync(join(tmpdir(), "loupe-parity-"));
const server = createServer(answer);
let base;
before(async () => {
  await once(server.listen(0, "127.0.0.1"), "listening");
  base = `http://127.0.0.1:${server.address().port}`;
});
after(() => {
  server.close();
  server.closeAllConnections();
  rmSync(dir, { recursive: true, force: true });
});

/** A group of tests that share a browser, one after the other. Each has a page of its own, which is at the index. */
function group(name, define) {
  describe(name, { skip, concurrency: 1 }, () => {
    let browser;
    before(async () => (browser = await chromium.launch(launchOptions)));
    after(() => browser?.close());
    define((title, run) =>
      test(title, { timeout: 60_000 }, async () => {
        const page = await browser.newPage({ baseURL: base });
        try {
          page.setDefaultTimeout(10_000);
          await page.goto("/");
          await run(page, browser);
        } finally {
          await page.close();
        }
      }),
    );
  });
}

describe("with a browser", { concurrency: 3 }, () => {
  test("an error comes with a picture", { skip, timeout: 60_000 }, async () => {
    const browser = await chromium.launch({ ...launchOptions, failureScreenshots: true });
    try {
      const page = await browser.newPage({ baseURL: base, viewport: { width: 600, height: 500 } });
      await page.goto("/");
      const plain = await page.screenshot();
      const error = await page.locator("#late").click({ timeout: 200 }).catch((own) => own);
      assert.equal(error.kind, "ElementNotClickable");
      // The same size, and not the same picture.
      assert.deepEqual(error.screenshot.subarray(0, 24), plain.subarray(0, 24));
      assert.notDeepEqual(error.screenshot, plain);
      await assert.rejects(page.evaluate("missing"), (own) => own.screenshot === undefined);
    } finally {
      await browser.close();
    }
  });

  group("pages", (check) => {
    check("goto, url, title and content", async (page) => {
      assert.equal(page.url(), `${base}/`);
      assert.equal(await page.title(), "Shop");
      assert.match(await page.content(), /^<!DOCTYPE html><html lang="en">.*<h1>Hello/s);
      assert.equal(await page.goto(`${base}/next`, { waitUntil: "domcontentloaded" }), null);
      assert.equal(page.url(), `${base}/next`);
      await assert.rejects(page.goto("http://127.0.0.1:1/"), { kind: "PageUnreachable" });
      await assert.rejects(page.goto("/slow", { timeout: 200 }), { name: "TimeoutError", message: /200ms/ });
    });

    check("evaluate", async (page) => {
      const value = { a: [1, 2.5, "é🎭", null, true], b: { __proto__: null, c: "\u2028</script>" } };
      assert.deepEqual(await page.evaluate((own) => own, value), { ...value, b: { ...value.b } });
      assert.equal(await page.evaluate("1 + 1"), 2);
      assert.equal(await page.evaluate("async (x) => x * 2", 21), 42);
      assert.equal(await page.evaluate(() => document.title), "Shop");
      assert.equal(await page.evaluate("undefined"), null);
      assert.equal(await page.evaluate(async () => (await fetch("/echo")).status), 200);
      await assert.rejects(page.evaluate(() => { throw new RangeError("oh no"); }), { kind: "ScriptFailed", detail: /RangeError: oh no/ });
      await page.evaluate(() => history.pushState({}, "", "/pushed"));
      assert.equal(page.url(), `${base}/pushed`);
      await page.goto("/csp");
      assert.equal(await page.evaluate("(x) => x + document.title", "very "), "very strict");
    });

    check("waitForFunction", async (page) => {
      await page.waitForFunction("window.ready");
      await page.evaluate(() => { setTimeout(() => (window.later = 5), 100); });
      await page.waitForFunction((least) => window.later >= least, 5);
      await assert.rejects(page.waitForFunction("window.never", undefined, { timeout: 100 }), { name: "TimeoutError" });
    });

    check("screenshot and setViewportSize", async (page) => {
      const size = (png) => [png.readUInt32BE(16), png.readUInt32BE(20)];
      assert.deepEqual(size(await page.screenshot()), [1280, 720]);
      assert.deepEqual(await page.evaluate(() => [innerWidth, innerHeight]), [1280, 720]);
      await page.setViewportSize({ width: 300, height: 200 });
      const path = join(dir, "page.png");
      const image = await page.screenshot({ path, timeout: 5_000 });
      assert.deepEqual(size(image), [300, 200]);
      assert.deepEqual(readFileSync(path), image);
    });

    check("waitForSelector", async (page) => {
      await page.evaluate(() => window.addLater("<p class=new>first</p><p class=new>second</p>", 100));
      const locator = await page.waitForSelector(".new");
      assert.equal(await locator.textContent(), "first");
      await page.waitForSelector("#hidden", { state: "attached" });
      assert.equal(await page.waitForSelector("#hidden", { state: "hidden" }), null);
      await page.evaluate(() => { setTimeout(() => document.querySelector("h1").remove(), 100); });
      assert.equal(await page.waitForSelector("h1", { state: "detached" }), null);
      await assert.rejects(page.waitForSelector("#hidden", { timeout: 100 }), { name: "TimeoutError" });
    });

    check("waitForURL and the address after a click", async (page) => {
      await page.getByRole("link", { name: "Next page" }).click();
      await page.waitForURL("**/next");
      assert.equal(page.url(), `${base}/next`);
      assert.equal(await page.title(), "Next");
      await page.evaluate(() => { setTimeout(() => (location.href = "/?q=1"), 50); });
      await page.waitForURL(/q=\d/);
      assert.equal(page.url(), `${base}/?q=1`);
      assert.equal(await page.evaluate("document.readyState"), "complete");
      await page.waitForURL("/?q=1");
      await assert.rejects(page.waitForURL("**/never", { timeout: 100 }), { name: "TimeoutError" });
      await assert.rejects(page.waitForURL(/never/, { timeout: 100 }), { name: "TimeoutError", message: /q=1/ });
    });

    check("pages and contexts are closed", async (page, browser) => {
      const context = await browser.newContext({ viewport: null });
      const [one, two] = await Promise.all([context.newPage(), context.newPage()]);
      assert.deepEqual(context.pages(), [one, two]);
      await one.close();
      assert.equal(one.isClosed(), true);
      assert.deepEqual(context.pages(), [two]);
      await assert.rejects(one.title(), /has been closed/);
      assert.ok(browser.contexts().includes(context));
      await context.close();
      assert.equal(two.isClosed(), true);
      assert.ok(!browser.contexts().includes(context));
      assert.equal(page.isClosed(), false);
    });
  });

  group("locators", (check) => {
    check("each way to find something", async (page) => {
      assert.equal(await page.locator("h1").textContent(), "Hello   world");
      assert.equal(await page.getByRole("heading", { name: "hello world" }).count(), 1);
      assert.equal(await page.getByRole("heading", { name: "hello world", exact: true }).count(), 0);
      assert.equal(await page.getByText("tw").textContent(), "two");
      assert.equal(await page.locator("text='two'").count(), 1);
      assert.equal(await page.locator("text='tw'").count(), 0);
      assert.equal(await page.getByLabel("Email").isVisible(), true);
      assert.equal(await page.getByTestId("count").textContent(), "nothing");
      assert.deepEqual(await Promise.all([page.locator("li").count(), page.locator("li").first().textContent(), page.locator("li").nth(1).textContent(), page.locator("li").last().textContent()]), [3, "one", "two", "three"]);
      assert.equal(await page.locator("#hidden").isVisible(), false);
      assert.equal(await page.locator("#nothing").isVisible(), false);
    });

    check("more than one match is an error, but not for the shortcuts of a page", async (page) => {
      for (const act of ["click", "textContent", "isVisible"]) await assert.rejects(page.locator("li")[act](), { kind: "AmbiguousLocator", message: /strict mode violation.*3 elements.*<li> "one"/ });
      assert.equal(await page.textContent("li"), "one");
      assert.equal(await page.isVisible("li"), true);
      await page.click("li");
    });

    check("click waits for what comes late, or is enabled late", async (page) => {
      await page.evaluate(() => window.enableLate());
      await page.locator("#late").click();
      assert.equal(await page.textContent("#count"), "late");
      await page.evaluate(() => window.addLater("<button onclick=\"count.textContent = 'new'\">New</button>", 150));
      await page.getByRole("button", { name: "New" }).click();
      await expect(page.locator("#count")).toHaveText("new");
      await assert.rejects(page.locator("#nothing").click({ timeout: 100 }), { name: "TimeoutError", kind: "ElementNotFound" });
      await page.evaluate(() => { document.getElementById("late").disabled = true; });
      await assert.rejects(page.locator("#late").click({ timeout: 100 }), { name: "TimeoutError", kind: "ElementNotClickable", message: /disabled/ });
    });

    check("fill, press and inputValue", async (page) => {
      await page.getByLabel("Email").fill("ada@example.com");
      assert.equal(await page.inputValue("#email"), "ada@example.com");
      await page.fill("#keys", "abc");
      await page.press("#keys", "Backspace");
      await page.locator("#keys").press("d");
      assert.equal(await page.locator("#keys").inputValue(), "abd");
      await page.press("#keys", "Enter");
      assert.equal(await page.evaluate(() => document.getElementById("keys").dataset.key), "Enter");
      await assert.rejects(page.fill("#save", "x"), { kind: "WrongElement" });
      await assert.rejects(page.press("#keys", "Nonsense"), { kind: "InvalidKey" });
    });

    check("check, uncheck and selectOption", async (page) => {
      const isChecked = () => page.evaluate(() => document.getElementById("agree").checked);
      await page.getByLabel("I agree").check();
      assert.equal(await isChecked(), true);
      await page.uncheck("#agree");
      assert.equal(await isChecked(), false);
      await page.check("#agree");
      assert.equal(await isChecked(), true);
      await page.locator("#agree").uncheck();
      assert.equal(await isChecked(), false);
      const color = page.getByRole("combobox", { name: "Color" });
      await color.selectOption({ label: "Blue" });
      assert.equal(await color.inputValue(), "b");
      await page.selectOption("#color", "r");
      assert.equal(await color.inputValue(), "r");
      await assert.rejects(color.selectOption("green", { timeout: 100 }), { kind: "OptionNotFound" });
      const chosen = () => page.evaluate(() => [...document.getElementById("many").selectedOptions].map((option) => option.value));
      await page.locator("#many").selectOption(["x", "z"]);
      assert.deepEqual(await chosen(), ["x", "z"]);
      await page.locator("#many").selectOption(null);
      assert.deepEqual(await chosen(), []);
    });

    check("waitFor", async (page) => {
      await page.evaluate(() => window.addLater("<i id=new>new</i>", 100));
      await page.locator("#new").waitFor();
      await page.locator("#hidden").waitFor({ state: "attached" });
      await page.locator("#hidden").waitFor({ state: "hidden" });
      await page.locator("#nothing").waitFor({ state: "detached" });
      await assert.rejects(page.locator("#hidden").waitFor({ timeout: 100 }), { name: "TimeoutError" });
    });
  });

  group("expectations", (check) => {
    const isFailure = (pattern) => ({ name: "ExpectationError", kind: "ExpectationFailed", message: pattern });

    check("they wait until they hold", async (page) => {
      const count = page.locator("#count");
      const later = (script) => page.evaluate(`setTimeout(() => { ${script} }, 200), 0`);
      await later("count.textContent = ' a  1 '");
      await expect(count).toHaveText("a 1");
      await later("count.textContent = 'b 22'");
      await expect(count).toContainText("22");
      await later("count.textContent = 'c 33'");
      await expect(count).toHaveText(/^c \d+$/);
      await later("count.textContent = 'd'");
      await expect(count).not.toHaveText("c 33");
      await later("count.textContent = 'e'");
      await expect(count).not.toContainText(/[a-d]/);
      await later("count.style.display = 'none'");
      await expect(count).toBeHidden();
      await expect(count).not.toBeVisible();
      await later("count.style.display = ''");
      await expect(count).toBeVisible();
      await expect(count).not.toBeHidden();
      await later("email.value = 'x@y'");
      await expect(page.locator("#email")).toHaveValue("x@y");
      await expect(page.locator("#email")).toHaveValue(/@/);
      await later("email.value = ''");
      await expect(page.locator("#email")).not.toHaveValue(/@/);
      await later("location.href = '/next'");
      await expect(page).toHaveURL("/next");
      await expect(page).toHaveURL(/next$/);
      await later("location.href = '/'");
      await expect(page).not.toHaveURL("**/next");
      assert.equal(page.url(), `${base}/`);
    });

    check("they fail when the time is up, and say what there was", async (page) => {
      const h1 = page.locator("h1");
      const options = { timeout: 150 };
      await assert.rejects(expect(h1).toBeHidden(options), isFailure(/to be hidden, but it is visible/));
      await assert.rejects(expect(h1).not.toBeVisible(options), isFailure(/to be hidden/));
      await assert.rejects(expect(page.locator("#hidden")).toBeVisible(options), isFailure(/to be visible/));
      await assert.rejects(expect(page.locator("#hidden")).not.toBeHidden(options), isFailure(/to be visible/));
      await assert.rejects(expect(h1).toHaveText("Hello", options), isFailure(/Hello +world/));
      await assert.rejects(expect(h1).toContainText("bye", options), isFailure(/bye/));
      await assert.rejects(expect(h1).toHaveText(/bye/, options), isFailure(/toHaveText\(\/bye\/\).*150ms.*Hello +world/));
      await assert.rejects(expect(h1).not.toHaveText("Hello world", options), isFailure(/not\.toHaveText/));
      await assert.rejects(expect(page.locator("#email")).toHaveValue("a", options), isFailure(/value/));
      await assert.rejects(expect(page.locator("#email")).not.toHaveValue("", options), isFailure(/not\.toHaveValue/));
      await assert.rejects(expect(page.locator("#nothing")).not.toHaveText("a", options), isFailure(/not\.toHaveText/));
      await assert.rejects(expect(page).toHaveURL("**/next", options), isFailure(/next/));
      await assert.rejects(expect(page).not.toHaveURL("/", options), isFailure(/not\.toHaveURL/));
      await assert.rejects(expect(page.locator("li")).toHaveText("one"), /strict mode violation/);
      await assert.rejects(expect(page.locator("li")).not.toHaveText("one"), /strict mode violation/);
    });
  });

  group("routes", (check) => {
    const load = (page, url, init) => page.evaluate(async ([own, options]) => { const response = await fetch(own, options ?? undefined); return [response.status, response.headers.get("content-type"), await response.text()]; }, [url, init ?? null]);

    check("fulfill", async (page) => {
      const file = join(dir, "answer.txt");
      writeFileSync(file, "from a file");
      const answers = [
        { json: { name: "Ada 🎭" } },
        { status: 418, headers: { "X-A": "b" }, contentType: "text/plain", body: "short" },
        { body: Buffer.from([0xff, 0x00]), contentType: "application/octet-stream" },
        { path: file },
      ];
      const seen = [];
      await page.route("**/api/*", async (route, request) => {
        // Chromium has one word for both when it asks about a request.
        assert.ok(["fetch", "xhr"].includes(request.resourceType()));
        seen.push([request.method(), new URL(request.url()).pathname, request.postData(), request.headers()["x-b"]]);
        await route.fulfill(answers.shift());
      });
      assert.deepEqual(await load(page, "/api/1", { method: "POST", body: "é", headers: { "X-B": "c" } }), [200, "application/json", '{"name":"Ada 🎭"}']);
      assert.deepEqual(await load(page, "/api/2"), [418, "text/plain", "short"]);
      assert.equal(await page.evaluate(async () => new Uint8Array(await (await fetch("/api/3")).arrayBuffer()).join()), "255,0");
      assert.deepEqual(await load(page, "/api/4"), [200, "text/plain", "from a file"]);
      assert.deepEqual(seen, [["POST", "/api/1", "é", "c"], ["GET", "/api/2", null, undefined], ["GET", "/api/3", null, undefined], ["GET", "/api/4", null, undefined]]);
    });

    check("continue, with and without changes", async (page) => {
      const changes = [{}, { url: `${base}/echo?changed`, method: "PUT", headers: { "X-Custom": "yes" }, postData: { a: 1 } }];
      await page.route("**/echo*", (route) => route.continue(changes.shift()));
      assert.deepEqual(JSON.parse((await load(page, "/echo?1"))[2]), { method: "GET", url: "/echo?1", body: "" });
      const { method, url, custom, body } = JSON.parse((await load(page, "/echo?2", { method: "POST", body: "x" }))[2]);
      assert.deepEqual([method, url, custom, body], ["PUT", "/echo?changed", "yes", '{"a":1}']);
    });

    check("abort and unroute", async (page) => {
      const handler = (route) => route.abort("internetdisconnected");
      await page.route("/echo", handler);
      await assert.rejects(load(page, "/echo"), { kind: "ScriptFailed", message: /Failed to fetch/ });
      await page.unroute("/echo", handler);
      assert.equal((await load(page, "/echo"))[0], 200);
      await page.route("**/next", (route) => route.abort());
      await assert.rejects(page.goto("/next"), { kind: "PageUnreachable", message: /ERR_FAILED/ });
    });

    check("a handler that asks the page is told at once, and one that throws is not silent", async (page) => {
      const start = performance.now();
      let asked = 0;
      await page.route("**/next", async (route) => {
        // Chrome loads the page of a failed navigation again by itself, after a second.
        if (++asked > 1) return route.abort();
        assert.equal(page.url(), `${base}/`);
        await route.fulfill({ body: await page.title() });
      });
      await assert.rejects(page.goto("/next"), { kind: "RouteDeadlock" });
      assert.ok(performance.now() - start < 5_000);
      await page.unroute("**/next");
      await page.goto("/next");
      assert.equal(await page.title(), "Next");
    });

    check("a page is closed while its handler thinks", async (page, browser) => {
      const other = await browser.newPage();
      let asked;
      const isAsked = new Promise((resolve) => (asked = resolve));
      await other.route("**", () => asked());
      const loaded = assert.rejects(other.goto(`${base}/`));
      await isAsked;
      await other.close();
      await loaded;
      assert.equal(await page.title(), "Shop");
    });
  });

  group("storage", (check) => {
    check("cookies", async (page) => {
      const context = page.context();
      const [cookie, more] = [{ name: "a", value: "1", url: base }, { name: "b", value: "2", domain: "127.0.0.1", path: "/echo", httpOnly: true, sameSite: "Lax", expires: 4e9 }];
      await context.addCookies([cookie, more]);
      const byName = new Map((await context.cookies()).map((own) => [own.name, own]));
      assert.deepEqual([byName.get("a").value, byName.get("a").path, byName.get("a").expires], ["1", "/", -1]);
      assert.deepEqual([byName.get("b").path, byName.get("b").httpOnly, byName.get("b").sameSite], ["/echo", true, "Lax"]);
      const { cookie: sent } = await page.evaluate(async () => (await fetch("/echo")).json());
      assert.deepEqual(sent.split("; ").sort(), ["a=1", "b=2"]);
      await context.clearCookies();
      assert.deepEqual(await context.cookies(), []);
      await assert.rejects(context.addCookies([{ name: "c", value: "3" }]), { kind: "InvalidCookie" });
    });

    check("a state goes into a new context, also from pages that are closed", async (_, browser) => {
      const context = await browser.newContext({ baseURL: base });
      const page = await context.newPage();
      await page.goto("/login");
      await page.close();
      const path = join(dir, "state.json");
      const state = await context.storageState({ path });
      await context.close();
      assert.deepEqual(state.cookies.map(({ name, value, httpOnly }) => [name, value, httpOnly]), [["session", "abc", true]]);
      assert.deepEqual(state.origins.map(({ origin }) => origin), [base]);
      for (const storageState of [state, path]) {
        const next = await browser.newContext({ storageState, baseURL: base });
        const own = await next.newPage();
        await own.goto("/");
        assert.deepEqual(await own.evaluate(async () => [localStorage.getItem("user"), localStorage.getItem("é"), (await (await fetch("/echo")).json()).cookie]), ["Ada", "🎭", "session=abc"]);
        await next.close();
      }
      const clean = await browser.newContext({ baseURL: base });
      const own = await clean.newPage();
      await own.goto("/");
      assert.equal(await own.evaluate(() => localStorage.length), 0);
      await clean.close();
    });
  });

  describe("processes", { skip, concurrency: 2 }, () => {
    /** All processes, as `{pid, parent, line}`. */
    const processes = () => {
      const text = process.platform === "win32"
        ? execFileSync("powershell", ["-NoProfile", "-Command", 'Get-CimInstance Win32_Process | ForEach-Object { "$($_.ProcessId) $($_.ParentProcessId) $($_.CommandLine)" }'], { encoding: "utf8", maxBuffer: 2 ** 26 })
        : execFileSync("ps", ["-A", "-ww", "-o", "pid=,ppid=,args="], { encoding: "utf8", maxBuffer: 2 ** 26 });
      return [...text.matchAll(/^ *(\d+) +(\d+) (.*?)\r?$/gm)].map(([, pid, parent, line]) => ({ pid: Number(pid), parent: Number(parent), line }));
    };
    /** Runs a program that launches a browser with its files in a directory of its own. */
    const run = async (source) => {
      // The sockets of Chromium are in there, and their paths must not be long.
      const own = mkdtempSync(join(tmpdir(), "l-"));
      after(() => rmSync(own, { recursive: true, force: true }));
      const text = `import { chromium } from "loupe-client"; const browser = await chromium.launch(${JSON.stringify(launchOptions)}); const page = await browser.newPage(); console.log("ready"); ${source}`;
      const child = spawn(process.execPath, ["--input-type=module", "-e", text], { cwd: fileURLToPath(new URL("..", import.meta.url)), env: { ...process.env, TMPDIR: own, TEMP: own, TMP: own }, stdio: ["pipe", "pipe", "inherit"] });
      const ended = once(child, "exit");
      assert.equal(String((await Promise.race([once(child.stdout, "data"), ended]))[0]).trim(), "ready");
      /** What is left of loupe and the browser, whose profile is in `own`. */
      let daemon;
      const left = () => processes().filter(({ pid, line }) => pid === daemon || (line.includes("--user-data-dir=") && line.includes(basename(own)))).map(({ line }) => line).concat(readdirSync(own));
      daemon = processes().find(({ parent, line }) => parent === child.pid && /--pipe\s*$/.test(line))?.pid;
      assert.ok(daemon, "there is no daemon");
      assert.ok(left().length >= 3, "there is no browser, or it has no profile");
      child.stdin.write("go\n");
      const [code] = await ended;
      return { code, left };
    };

    test("close() leaves no process and no files, and lets the program end", { timeout: 60_000 }, async () => {
      const { code, left } = await run("process.stdin.once('data', async () => { process.stdin.destroy(); await browser.close(); });");
      assert.equal(code, 0);
      assert.deepEqual(left(), []);
    });

    test("a program that is killed takes the daemon and the browser with it", { timeout: 60_000 }, async () => {
      const { code, left } = await run("process.stdin.once('data', () => process.kill(process.pid, 'SIGKILL'));");
      assert.notEqual(code, 0);
      const end = performance.now() + 20_000;
      while (left().length > 0 && performance.now() < end) await new Promise((resolve) => setTimeout(resolve, 100));
      assert.deepEqual(left(), []);
    });

    test("the browser is lost, and close() still works", { timeout: 60_000 }, async () => {
      const browser = await chromium.launch(launchOptions);
      const page = await browser.newPage();
      await assert.rejects(page.goto("chrome://crash", { timeout: 5_000 }));
      await assert.rejects(page.title(), { kind: "PageCrashed" });
      await page.close();
      const next = await browser.newPage();
      assert.equal(await next.evaluate("1"), 1);
      await browser.close();
      await assert.rejects(browser.newPage(), { kind: "Closed" });
    });

    test("a browser that runs already is used and stays", { timeout: 60_000 }, async () => {
      const port = await new Promise((resolve) => { const probe = createServer().listen(0, "127.0.0.1", () => { const own = probe.address().port; probe.close(() => resolve(own)); }); });
      const owner = await chromium.launch({ ...launchOptions, args: [...launchOptions.args, `--remote-debugging-port=${port}`], transport: process.platform === "win32" ? "websocket" : "pipe" });
      try {
        const guest = await chromium.connectOverCDP(`http://127.0.0.1:${port}`, { loupePath, timeout: 20_000 });
        const [context] = guest.contexts();
        const page = await context.newPage();
        await page.goto(`${base}/`);
        assert.equal(await page.title(), "Shop");
        const other = await guest.newPage();
        await other.goto(`${base}/next`);
        await guest.close();
        const own = await owner.newPage();
        await own.goto(`${base}/`);
        assert.equal(await own.title(), "Shop");
      } finally {
        await owner.close();
      }
    });

    test("the pipe as transport, and errors of a launch", { timeout: 60_000 }, async () => {
      await assert.rejects(chromium.launch({ ...launchOptions, executablePath: join(dir, "nothing") }), { kind: "BrowserNotFound" });
      const browser = await chromium.launch({ ...launchOptions, transport: "pipe", timeout: 20_000, args: [...launchOptions.args, "--lang=de"] });
      const page = await browser.newPage();
      await page.goto(`${base}/`);
      assert.equal(await page.title(), "Shop");
      await browser.close();
    });
  });
});
