import { readFileSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import { closedError, LoupeError, TimeoutError, unsupported } from "./errors.js";
import { Connection, deciding } from "./transport.js";
import {
  DEFAULT_TIMEOUT, refuse, toAbort, toChoice, toContinue, toFulfill, toLocator, toOptionNames, toOptions, toPattern, toScript, toText, toTimeoutMs, toUrl,
} from "./values.js";

const DEFAULT_VIEWPORT = { width: 1280, height: 720 };
/** For the question where the page is, after a request that has already been answered. */
const MAX_REFRESH_MS = 5_000;
const POLL_MS = 100;
/** The daemon tells these once, to whichever request comes next. */
const TOLD_ONCE = new Set(["EventsLost", "RouteFailed"]);
/** What a page answers that is on its way to another address, busy, or without the element. */
const PASSING = new Set(["BrowserRefused", "Timeout", "ElementNotFound"]);
/** Errors of a route handler that only say that somebody has closed everything. */
const GONE = new Set(["Closed", "DaemonExited"]);
/** And those that say no more than that once its page has been closed, or its request was given up. */
const LOST = new Set(["UnknownRouteRequest", "UnknownHandle", "PageClosed"]);
const STATES = ["attached", "detached", "visible", "hidden"];
const LOAD_STATES = ["load", "domcontentloaded"];
/** How much longer than its own time limit a launch may take. A daemon that works says before that why it failed. */
const LAUNCH_GRACE_MS = 5_000;
/** The longest time of a timer in Node, about 24 days. */
const MAX_TIMER_MS = 2 ** 31 - 1;

async function save(path, data) {
  await mkdir(dirname(path), { recursive: true });
  await writeFile(path, data);
}

/** Throws the first of these errors of route handlers, which no call has told, and warns of the others. */
function tellLate(errors) {
  const [first, ...others] = errors.splice(0).filter((error) => !TOLD_ONCE.has(error?.kind));
  others.forEach(warn);
  if (first !== undefined) throw first;
}

/** For errors of route handlers that no call is left to throw. */
function warn(error) {
  process.emitWarning(`a route handler failed, and no call was left to throw this: ${error?.stack ?? error}`, "LoupeWarning");
}

/** Tries until `test` holds for what `read(remainingMs)` gives, or the time is up, and at least once. */
export async function poll(timeoutMs, read, test) {
  const end = performance.now() + timeoutMs;
  const last = { holds: false, seen: undefined, problem: "" };
  while (true) {
    try {
      last.seen = await read(Math.max(1, Math.ceil(end - performance.now())));
      if (test(last.seen)) return { ...last, holds: true };
    } catch (error) {
      if (!PASSING.has(error.kind)) throw error;
      last.problem = error.detail;
    }
    if (performance.now() >= end) return last;
    await new Promise((resolve) => setTimeout(resolve, Math.min(POLL_MS, Math.max(0, end - performance.now()))));
  }
}

export const chromium = {
  name: () => "chromium",

  async launch(options) {
    const names = ["executablePath", "args", "timeout", "chromiumSandbox", "transport", "loupePath", "failureScreenshots"];
    const own = toOptions("chromium.launch", options, names, { headless: true });
    const params = {
      executable: own.executablePath,
      args: own.args,
      transport: toChoice("chromium.launch", "transport", own.transport, ["websocket", "pipe"]),
      hasNoSandbox: own.chromiumSandbox === false ? true : undefined,
      timeoutMs: toTimeoutMs(own.timeout),
    };
    return start(own.loupePath, "browser.launch", params, async (browser) => {
      browser._takesPictures = own.failureScreenshots;
    });
  },

  async connectOverCDP(endpoint, options) {
    const own = toOptions("chromium.connectOverCDP", options, ["timeout", "loupePath", "failureScreenshots"]);
    const params = { endpoint: toText("chromium.connectOverCDP", "endpoint", endpoint), timeoutMs: toTimeoutMs(own.timeout) };
    return start(own.loupePath, "browser.connectOverCDP", params, async (browser) => {
      browser._takesPictures = own.failureScreenshots;
      const { context } = await browser._connection.call("browser.defaultContext", { browser: browser._handle });
      new BrowserContext(browser, context, { viewport: null });
    });
  },
};
refuse(chromium, "chromium", "connect launchPersistentContext launchServer executablePath");

async function start(program, method, params, prepare) {
  const connection = new Connection(program);
  const giveUp = () => connection.abandon(new TimeoutError(`${method}: Timeout ${params.timeoutMs}ms exceeded: loupe does not answer`));
  const timer = setTimeout(giveUp, Math.min(params.timeoutMs + LAUNCH_GRACE_MS, MAX_TIMER_MS));
  let handle;
  try {
    await connection.initialize();
    handle = (await connection.call(method, params)).browser;
    const browser = new Browser(connection, handle);
    await prepare(browser);
    return browser;
  } catch (error) {
    await connection.close(handle);
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

class Browser {
  _contexts = new Set();
  /** Open pages by their handles. */
  _pages = new Map();
  /** Whether errors of locators and expectations get a `screenshot`. */
  _takesPictures = false;
  /** Errors of route handlers whose context has been closed. */
  #errors = [];
  #isClosed = false;
  #closing;

  constructor(connection, handle) {
    this._connection = connection;
    this._handle = handle;
    connection.onNotification = (method, params) => {
      const page = this._pages.get(params?.page);
      if (method === "route.request") Route._ask(connection, page, params);
      else if (method === "route.failed") page?._route?._giveUp(params);
    };
    connection.onEnd = () => this.#forgetAll();
  }

  #forgetAll() {
    for (const context of this.contexts()) context._forget();
  }

  _addError(error) {
    if (this.#isClosed) warn(error);
    else this.#errors.push(error);
  }

  contexts() {
    return [...this._contexts];
  }

  isConnected() {
    return !this._connection.isClosed;
  }

  async newContext(options) {
    const { storageState, viewport = DEFAULT_VIEWPORT, baseURL } = toOptions("browser.newContext", options, ["storageState", "viewport", "baseURL"]);
    if (viewport !== null) checkSize("browser.newContext", viewport);
    const state = typeof storageState === "string" ? JSON.parse(await readFile(storageState, "utf8")) : storageState;
    const { context } = await this._connection.call("browser.newContext", { browser: this._handle, storageState: state });
    return new BrowserContext(this, context, { viewport, baseURL, origins: state?.origins?.map(({ origin }) => origin) });
  }

  async newPage(options) {
    const context = await this.newContext(options);
    try {
      const page = await context.newPage();
      page._ownsContext = true;
      return page;
    } catch (error) {
      await context.close().catch(() => {});
      context._forget();
      throw error;
    }
  }

  async close(options) {
    toOptions("browser.close", options, []);
    this._connection.assertDecided("browser.close");
    return (this.#closing ??= this.#close());
  }

  async #close() {
    await this._connection.close(this._handle);
    this.#forgetAll();
    this.#isClosed = true;
    tellLate(this.#errors);
  }
}
refuse(Browser.prototype, "browser", "on once off version browserType newBrowserCDPSession startTracing stopTracing");

function checkSize(method, size) {
  const { width, height } = toOptions(`${method}: viewport`, size, ["width", "height"]);
  if (!(Number.isInteger(width) && Number.isInteger(height) && width >= 0 && height >= 0)) throw new TypeError(`${method}: a viewport needs a width and a height in whole pixels`);
  return { width, height };
}

class BrowserContext {
  _pages = new Set();
  #browser;
  #handle;
  #viewport;
  #timeout;
  /** Whose storage `storageState` reads: all that a page of this context was at. */
  #origins;
  /** Errors of route handlers whose page has been closed. */
  #errors = [];
  #closing;

  constructor(browser, handle, { viewport, baseURL, origins }) {
    this.#browser = browser;
    this.#handle = handle;
    this.#viewport = viewport;
    this.#origins = new Set(origins);
    this._baseURL = baseURL;
    browser._contexts.add(this);
  }

  browser() {
    return this.#browser;
  }

  pages() {
    return [...this._pages];
  }

  setDefaultTimeout(timeout) {
    toTimeoutMs(timeout);
    this.#timeout = timeout;
  }

  get _timeout() {
    return this.#timeout ?? DEFAULT_TIMEOUT;
  }

  /** @returns {Promise<any>} */
  #call(method, params) {
    if (this.#isClosed) return Promise.reject(this.#browser._connection.closedError());
    return this.#browser._connection.call(method, { context: this.#handle, ...params });
  }

  get #isClosed() {
    return !this.#browser._contexts.has(this);
  }

  _addError(error) {
    if (this.#isClosed) this.#browser._addError(error);
    else this.#errors.push(error);
  }

  /** Its pages go with it, and its errors to the browser. */
  _forget() {
    for (const page of this.pages()) page._forget();
    this.#browser._contexts.delete(this);
    for (const error of this.#errors.splice(0)) this.#browser._addError(error);
  }

  async newPage() {
    const { page: handle } = await this.#call("context.newPage");
    // The page goes with its context.
    if (this.#isClosed || this.#closing) throw this.#browser._connection.closedError();
    const page = new Page(this, handle);
    if (this.#viewport) {
      try {
        await page.setViewportSize(this.#viewport);
      } catch (error) {
        await page.close().catch(() => {});
        page._forget();
        throw error;
      }
    }
    return page;
  }

  async cookies(urls) {
    if (urls !== undefined) throw unsupported("context.cookies: a list of addresses");
    return (await this.#call("context.cookies")).cookies;
  }

  async addCookies(cookies) {
    const names = ["name", "value", "url", "domain", "path", "expires", "httpOnly", "secure", "sameSite"];
    for (const cookie of cookies) toOptions("context.addCookies", cookie, names);
    await this.#call("context.addCookies", { cookies });
  }

  async clearCookies(options) {
    toOptions("context.clearCookies", options, []);
    await this.#call("context.clearCookies");
  }

  async storageState(options) {
    const { path } = toOptions("context.storageState", options, ["path"], { indexedDB: false });
    const state = await this.#call("context.storageState", { origins: [...this.#origins] });
    if (path !== undefined) await save(path, JSON.stringify(state, null, 2));
    return state;
  }

  _visited(url) {
    if (/^https?:/.test(url)) this.#origins.add(new URL(url).origin);
  }

  async close(options) {
    toOptions("context.close", options, []);
    if (this.#isClosed) return this.#closing;
    this.#browser._connection.assertDecided("context.close");
    return (this.#closing ??= this.#close());
  }

  async #close() {
    const sent = this.#call("context.close");
    for (const page of this.pages()) page._letGo();
    try {
      await sent;
    } catch (error) {
      if (!this.#browser._connection.isClosed) throw error;
    }
    for (const page of this.pages()) page._forget();
    const errors = this.#errors.splice(0);
    this._forget();
    tellLate(errors);
  }
}
refuse(BrowserContext.prototype, "context", "on once off route unroute unrouteAll addInitScript exposeFunction exposeBinding grantPermissions clearPermissions " +
  "setExtraHTTPHeaders setGeolocation setOffline setHTTPCredentials setDefaultNavigationTimeout waitForEvent newCDPSession backgroundPages serviceWorkers");

export class Page {
  _ownsContext = false;
  /** The route that waits for a decision. The daemon asks about one at a time. */
  _route = null;
  _handlers = [];
  #context;
  #browser;
  #handle;
  #timeout;
  #url = "about:blank";
  #viewport = null;
  /** Errors that no call has told yet: of route handlers, or about the page. */
  #errors = [];
  #isClosing = false;
  #closing;

  constructor(context, handle) {
    this.#context = context;
    this.#browser = context.browser();
    this.#handle = handle;
    context._pages.add(this);
    this.#browser._pages.set(handle, this);
  }

  context() {
    return this.#context;
  }

  isClosed() {
    return !this.#context._pages.has(this);
  }

  /** Where the page was when the last call was answered. */
  url() {
    return this.#url;
  }

  viewportSize() {
    return this.#viewport && { ...this.#viewport };
  }

  setDefaultTimeout(timeout) {
    toTimeoutMs(timeout);
    this.#timeout = timeout;
  }

  _toTimeoutMs(timeout) {
    return toTimeoutMs(timeout, this.#timeout ?? this.#context._timeout);
  }

  /** @returns {Promise<any>} */
  #send(method, params) {
    return this.#browser._connection.call(method, { page: this.#handle, ...params });
  }

  /**
   * Sends a request about this page, and right behind it the question where the page is then.
   * @returns {Promise<any>}
   */
  async _call(method, params, { isMoving = true } = {}) {
    if (this.isClosed() || this.#isClosing) throw this.#browser._connection.closedError();
    if (this.#errors.length > 0) throw this.#errors.shift();
    const refresh = () => this.#send("page.url", { timeoutMs: Math.min(params.timeoutMs, MAX_REFRESH_MS) });
    const [answer, place] = await Promise.allSettled([this.#send(method, params), isMoving ? refresh() : { url: null }]);
    if (place.status === "rejected") {
      if (TOLD_ONCE.has(place.reason.kind)) this.#errors.push(place.reason);
    } else if (place.value.url !== null) this._isAt(place.value.url);
    if (answer.status === "rejected") {
      // An error of a handler came first, and is likely why this failed.
      const cause = this.#errors.findIndex((error) => !TOLD_ONCE.has(error.kind));
      throw cause === -1 ? answer.reason : this.#errors.splice(cause, 1)[0];
    }
    if (this.#errors.length > 0) throw this.#errors.shift();
    return answer.value;
  }

  _isAt(url) {
    this.#url = url;
    this.#context._visited(url);
  }

  /** Keeps an error for the next call, or for whatever is closed next if this page has been. */
  _addError(error) {
    if (this.isClosed()) this.#context._addError(error);
    else this.#errors.push(error);
  }

  /**
   * What `answer` comes to. An error gets a picture first, if the launch asked for that. It is the error that counts,
   * so nobody hears of a picture that cannot be had.
   */
  async _withPicture(answer, locator) {
    try {
      return await answer;
    } catch (error) {
      if (this.#browser._takesPictures && error instanceof LoupeError) {
        try {
          const { data } = await this.#send("page.failureScreenshot", { reason: error.detail || error.message, locator });
          error.screenshot = Buffer.from(data, "base64");
        } catch {}
      }
      throw error;
    }
  }

  async goto(url, options) {
    const { waitUntil, timeout } = toOptions("page.goto", options, ["waitUntil", "timeout"]);
    toChoice("page.goto", "waitUntil", waitUntil, LOAD_STATES);
    await this._call("page.goto", { url: toUrl(toText("page.goto", "url", url), this.#context._baseURL), waitUntil, timeoutMs: this._toTimeoutMs(timeout) });
    return null;
  }

  async title() {
    return (await this._call("page.title", { timeoutMs: this._toTimeoutMs() })).title;
  }

  async content() {
    return (await this._call("page.content", { timeoutMs: this._toTimeoutMs() })).content;
  }

  async evaluate(script, arg) {
    return (await this._call("page.evaluate", { ...toScript("page.evaluate", script, arg), timeoutMs: this._toTimeoutMs() })).value;
  }

  async waitForFunction(script, arg, options) {
    const { timeout } = toOptions("page.waitForFunction", options, ["timeout"], { polling: "raf" });
    await this._call("page.waitForFunction", { ...toScript("page.waitForFunction", script, arg), timeoutMs: this._toTimeoutMs(timeout) });
  }

  async screenshot(options) {
    const { path, timeout } = toOptions("page.screenshot", options, ["path", "timeout"], { type: "png", fullPage: false });
    if (path !== undefined && !/\.png$/i.test(path)) throw unsupported(`page.screenshot: another format than PNG, such as for ${path},`);
    const image = Buffer.from((await this._call("page.screenshot", { timeoutMs: this._toTimeoutMs(timeout) })).data, "base64");
    if (path !== undefined) await save(path, image);
    return image;
  }

  async waitForSelector(selector, options) {
    const { state, timeout } = toOptions("page.waitForSelector", options, ["state", "timeout"], { strict: false });
    const locator = this.locator(selector).first();
    await locator.waitFor({ state, timeout });
    return state === "hidden" || state === "detached" ? null : locator;
  }

  async waitForURL(url, options) {
    const { waitUntil = "load", timeout } = toOptions("page.waitForURL", options, ["waitUntil", "timeout"]);
    toChoice("page.waitForURL", "waitUntil", waitUntil, LOAD_STATES);
    const timeoutMs = this._toTimeoutMs(timeout);
    const start = performance.now();
    if (url instanceof RegExp) {
      const { holds } = await poll(timeoutMs, (left) => this._readUrl(left), (own) => matches(url, own));
      if (!holds) {
        throw new TimeoutError(`page.waitForURL: Timeout ${timeoutMs}ms exceeded: expected the page to be at ${url}, but it is at ${this.#url}`);
      }
    } else await this._call("page.waitForURL", { url: this._toPattern("page.waitForURL", url), timeoutMs });
    const expression = waitUntil === "load" ? "document.readyState === 'complete'" : "document.readyState !== 'loading'";
    await this._call("page.waitForFunction", { expression, timeoutMs: Math.max(1, Math.ceil(timeoutMs - (performance.now() - start))) });
  }

  _toPattern(method, url) {
    return toPattern(method, url, this.#context._baseURL);
  }

  async _readUrl(timeoutMs) {
    const { url } = await this._call("page.url", { timeoutMs }, { isMoving: false });
    this._isAt(url);
    return url;
  }

  async setViewportSize(size) {
    const { width, height } = checkSize("page.setViewportSize", size);
    await this._call("page.setViewport", { width, height, timeoutMs: this._toTimeoutMs() }, { isMoving: false });
    this.#viewport = { width, height };
  }

  locator(selector, options) {
    toOptions("page.locator", options, []);
    return new Locator(this, toLocator(selector));
  }

  getByRole(role, options) {
    const { name, exact } = toOptions("page.getByRole", options, ["name", "exact"]);
    if (name !== undefined) toText("page.getByRole", "name", name);
    return new Locator(this, { role: toText("page.getByRole", "role", role), name, exact });
  }

  getByText(text, options) {
    const { exact } = toOptions("page.getByText", options, ["exact"]);
    return new Locator(this, { text: toText("page.getByText", "text", text), exact });
  }

  getByLabel(text, options) {
    const { exact } = toOptions("page.getByLabel", options, ["exact"]);
    return new Locator(this, { label: toText("page.getByLabel", "text", text), exact });
  }

  getByTestId(testId) {
    return new Locator(this, { testId: toText("page.getByTestId", "testId", testId) });
  }

  async route(url, handler, options) {
    toOptions("page.route", options, []);
    const pattern = this._toPattern("page.route", url);
    if (typeof handler !== "function") throw new TypeError("page.route: expected a function as handler");
    const entry = { pattern, handler };
    // The daemon can ask before it has answered this.
    this._handlers.push(entry);
    try {
      await this._call("page.route", { pattern, callback: true, timeoutMs: DEFAULT_TIMEOUT }, { isMoving: false });
    } catch (error) {
      this._handlers.splice(this._handlers.indexOf(entry), 1);
      throw error;
    }
  }

  async unroute(url, handler) {
    const pattern = this._toPattern("page.unroute", url);
    const all = this._handlers.filter((entry) => entry.pattern === pattern);
    if (handler !== undefined && !all.some((entry) => entry.handler === handler)) return;
    if (handler !== undefined && all.some((entry) => entry.handler !== handler)) throw unsupported("page.unroute: one of several handlers for the same address");
    await this._call("page.unroute", { pattern }, { isMoving: false });
    this._handlers = this._handlers.filter((entry) => !all.includes(entry));
  }

  async close(options) {
    toOptions("page.close", options, [], { runBeforeUnload: false });
    if (this._ownsContext) return this.#context.close();
    if (this.isClosed()) return this.#closing;
    this.#browser._connection.assertDecided("page.close");
    return (this.#closing ??= this.#close());
  }

  async #close() {
    const sent = this.#send("page.close", { timeoutMs: this._toTimeoutMs() });
    this._letGo();
    try {
      await sent;
    } catch (error) {
      if (!this.#browser._connection.isClosed) throw error;
    }
    const errors = this.#errors.splice(0);
    this._forget();
    tellLate(errors);
  }

  get _isClosing() {
    return this.#isClosing;
  }

  /** Nobody is asked about the requests of a page that is being closed. */
  _letGo() {
    this.#isClosing = true;
    this._route?._drop();
  }

  /** Its errors go to its context. */
  _forget() {
    this._letGo();
    this._handlers = [];
    this.#context._pages.delete(this);
    this.#browser._pages.delete(this.#handle);
    for (const error of this.#errors.splice(0)) this.#context._addError(error);
  }
}
refuse(Page.prototype, "page", "$ $$ $eval $$eval on once off addInitScript addScriptTag addStyleTag bringToFront dblclick dispatchEvent dragAndDrop emulateMedia " +
  "evaluateHandle exposeFunction exposeBinding focus frame frameLocator frames getAttribute getByAltText getByPlaceholder getByTitle goBack goForward hover innerHTML " +
  "innerText isChecked isDisabled isEditable isEnabled isHidden mainFrame opener pause pdf reload requestGC routeFromHAR routeWebSocket setChecked setContent " +
  "setDefaultNavigationTimeout setExtraHTTPHeaders setInputFiles tap type unrouteAll waitForEvent waitForLoadState waitForNavigation waitForRequest waitForResponse waitForTimeout workers");
for (const name of ["keyboard", "mouse", "touchscreen", "request", "clock", "coverage", "accessibility"]) {
  Object.defineProperty(Page.prototype, name, {
    get() {
      throw unsupported(`page.${name}`);
    },
  });
}

/** Whether a RegExp matches, whatever flags it has. */
export const matches = (pattern, text) => new RegExp(pattern.source, pattern.flags.replace(/[gy]/g, "")).test(text);

const quote = (text) => `'${text.replace(/[\\']/g, "\\$&").replace(/\n/g, "\\n")}'`;

export class Locator {
  #page;
  #target;

  constructor(page, target) {
    this.#page = page;
    this.#target = target;
  }

  page() {
    return this.#page;
  }

  #pick(pick) {
    const { first, last, nth } = this.#target;
    if (first === undefined && last === undefined && nth === undefined) return new Locator(this.#page, { ...this.#target, ...pick });
    // One of one element.
    if (pick.nth === undefined || pick.nth === 0) return this;
    throw unsupported(`${this}: .nth(${pick.nth}) of what is already one element`);
  }

  first() {
    return this.#pick({ first: true });
  }

  last() {
    return this.#pick({ last: true });
  }

  nth(index) {
    if (index === -1) return this.last();
    if (!Number.isInteger(index) || index < 0) throw unsupported(`locator.nth(${index})`);
    return this.#pick({ nth: index });
  }

  /** @returns {Promise<any>} */
  _call(method, options, params) {
    const { timeout } = toOptions(method, options, ["timeout"]);
    return this.#page._call(method, { locator: this.#target, ...params, timeoutMs: this.#page._toTimeoutMs(timeout) });
  }

  /** As `_call`, for what a person asked for, whose errors may get a picture. */
  async _act(method, options, params) {
    return this._withPicture(this._call(method, options, params));
  }

  _withPicture(answer) {
    return this.#page._withPicture(answer, this.#target);
  }

  async click(options) {
    await this._act("locator.click", options);
  }

  async check(options) {
    await this._act("locator.check", options);
  }

  async uncheck(options) {
    await this._act("locator.uncheck", options);
  }

  async fill(value, options) {
    await this._act("locator.fill", options, { value: toText("locator.fill", "value", value) });
  }

  async press(key, options) {
    await this._act("locator.press", options, { key: toText("locator.press", "key", key) });
  }

  async selectOption(values, options) {
    await this._act("locator.selectOption", options, { values: toOptionNames("locator.selectOption", values) });
  }

  async waitFor(options) {
    const { state, timeout } = toOptions("locator.waitFor", options, ["state", "timeout"]);
    await this._act("locator.waitFor", { timeout }, { state: toChoice("locator.waitFor", "state", state, STATES) });
  }

  async textContent(options) {
    return (await this._act("locator.textContent", options)).text;
  }

  async inputValue(options) {
    return (await this._act("locator.inputValue", options)).value;
  }

  async isVisible(options) {
    return (await this._act("locator.isVisible", options)).visible;
  }

  async count() {
    return (await this._act("locator.count")).count;
  }

  toString() {
    const { css, role, name, text, label, testId, exact, first, last, nth } = this.#target;
    const more = [name !== undefined && `name: ${quote(name)}`, exact !== undefined && `exact: ${exact}`].filter(Boolean).join(", ");
    const [method, own] = Object.entries({ locator: css, getByRole: role, getByText: text, getByLabel: label, getByTestId: testId }).find(([, value]) => value !== undefined);
    return `${method}(${quote(own)}${more && `, { ${more} }`})${first ? ".first()" : last ? ".last()" : nth !== undefined ? `.nth(${nth})` : ""}`;
  }
}
refuse(Locator.prototype, "locator", "all allInnerTexts allTextContents and ariaSnapshot blur boundingBox clear contentFrame dblclick dispatchEvent dragTo elementHandle " +
  "elementHandles evaluate evaluateAll evaluateHandle filter focus frameLocator getAttribute getByAltText getByLabel getByPlaceholder getByRole getByTestId getByText " +
  "getByTitle highlight hover innerHTML innerText isChecked isDisabled isEditable isEnabled isHidden locator or pressSequentially screenshot scrollIntoViewIfNeeded " +
  "selectText setChecked setInputFiles tap type");

// The shortcuts of a page take the first element that matches.
for (const name of ["click", "fill", "press", "check", "uncheck", "selectOption", "textContent", "inputValue", "isVisible"]) {
  Page.prototype[name] = async function (selector, ...rest) {
    return this.locator(selector).first()[name](...rest);
  };
}

class Request {
  #data;

  constructor(data) {
    this.#data = data;
  }

  url() {
    return this.#data.url;
  }

  method() {
    return this.#data.method;
  }

  resourceType() {
    return this.#data.resourceType.toLowerCase();
  }

  headers() {
    const out = {};
    for (const { name, value } of this.#data.headers) {
      const key = name.toLowerCase();
      out[key] = key in out ? `${out[key]}, ${value}` : value;
    }
    return out;
  }

  postData() {
    const { postData, postDataBase64 } = this.#data;
    return postDataBase64 === null ? postData : Buffer.from(postDataBase64, "base64").toString("utf8");
  }
}

class Route {
  /** For `deciding`. */
  connection;
  isDecided = false;
  #page;
  #request;
  #handle;
  /** Why it is too late for a decision. */
  #lost = null;
  /** Whether a decision that is refused now is the last one that the handler could make. */
  #isDropped = false;
  /** What became of the decisions that the handler made while it ran, and until they were answered. */
  #sent = [];
  #isRunning = false;

  constructor(connection, page, data) {
    this.connection = connection;
    this.#page = page;
    this.#handle = data.request;
    this.#request = new Request(data);
  }

  request() {
    return this.#request;
  }

  fulfill(options) {
    return this.#decide(() => toFulfill(options, readFileSync));
  }

  continue(options) {
    return this.#decide(() => toContinue(options));
  }

  abort(errorCode) {
    return this.#decide(() => toAbort(errorCode));
  }

  #decide(make) {
    const sent = this.#send(make);
    if (this.#isRunning) this.#sent.push(sent.then(() => null, (error) => ({ error })));
    return sent;
  }

  async #send(make) {
    if (this.#lost) throw new LoupeError(this.#lost, "UnknownRouteRequest");
    if (this.isDecided) throw new LoupeError("the route is already handled", "RouteHandled");
    const decision = make();
    this.isDecided = true;
    try {
      await this.connection.call("route.decide", { request: this.#handle, decision }, { isUrgent: true });
    } catch (error) {
      // The daemon still waits for one that is right.
      if (error.kind === "InvalidParams") this.isDecided = false;
      if (this.#isDropped) this._drop();
      throw error;
    }
  }

  /** The page is being closed, and nobody is asked any more. */
  _drop() {
    this.#isDropped = true;
    if (this.isDecided) return;
    this.#send(() => toAbort("aborted")).catch(() => {});
    this.#lost = "the page of the route has been closed";
  }

  /** The daemon did not wait any longer. */
  _giveUp({ kind, url }) {
    if (this.isDecided) return;
    const why = kind === "Timeout" ? `no decision came within ${DEFAULT_TIMEOUT}ms` : kind;
    this.#lost = `the route for ${url} was given up: ${why}`;
    this.isDecided = true;
    if (kind !== "InputEnded") this.#page._addError(new LoupeError(this.#lost, kind === "Timeout" ? "RouteTimeout" : kind));
  }

  async #run(handler) {
    let thrown = null;
    this.#isRunning = true;
    try {
      await deciding.run(this, () => handler(this, this.#request));
    } catch (error) {
      thrown = { error };
      this.#tell(error);
    }
    const refused = await this.#settle();
    this.#isRunning = false;
    if (!thrown && refused) this.#tell(refused.error);
    // The first decision was refused after all, which explains more than that there was a second one.
    if (thrown?.error?.kind === "RouteHandled" && refused) thrown.error.cause ??= refused.error;
    // A handler that has only kept the route can still decide later.
    if ((thrown || refused) && !this.isDecided) await this.abort().catch(() => {});
  }

  /** Waits for all decisions, and gives the error of the last one, for which the handler may not have waited. One too many does no harm. */
  async #settle() {
    let results = [];
    while (results.length < this.#sent.length) results = await Promise.all(this.#sent);
    return results.filter((own) => own?.error?.kind !== "RouteHandled").at(-1);
  }

  /** Has a call throw what went wrong in the handler. */
  #tell(error) {
    if (!GONE.has(error?.kind) && !(this.#lost && LOST.has(error?.kind))) this.#page._addError(error);
  }

  static _ask(connection, page, data) {
    const route = new Route(connection, page, data);
    const handler = page?._handlers.findLast(({ pattern }) => pattern === data.pattern)?.handler;
    if (!handler || page._isClosing) return route.#decide(() => (handler ? toAbort("aborted") : toContinue())).catch(() => {});
    page._route = route;
    route.#run(handler);
  }
}
