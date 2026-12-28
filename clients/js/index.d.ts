// The types of loupe-client. They need neither the DOM library nor @types/node.

/** A `Buffer` where the types of Node are known, and the `Uint8Array` that it is where they are not. */
export type Bytes = typeof globalThis extends { Buffer: { alloc(size: number): infer B } } ? B : Uint8Array;

export interface TimeoutOptions {
  /** Milliseconds. 0 is no limit. By default 30000, or what `setDefaultTimeout` said. */
  timeout?: number;
}

export interface LaunchOptions extends TimeoutOptions {
  /** Chromium or Chrome. Without it, `CHROME`, `PATH` and the usual places are searched. */
  executablePath?: string;
  args?: readonly string[];
  /** The sandbox is on unless this is `false`, unlike in Playwright. */
  chromiumSandbox?: boolean;
  /** Only `true` is supported. */
  headless?: true;
  /** How loupe talks to the browser. With `pipe` no port is open, but not every system has it. */
  transport?: "websocket" | "pipe";
  /** The loupe program, or an array of a program and its first arguments. Otherwise `LOUPE_BIN`, or `loupe` in `PATH`. */
  loupePath?: string | readonly string[];
  /** Whether errors of locators and of `expect` get a `screenshot`. */
  failureScreenshots?: boolean;
}

export interface ConnectOptions extends TimeoutOptions {
  loupePath?: string | readonly string[];
  failureScreenshots?: boolean;
}

export interface ViewportSize {
  width: number;
  height: number;
}

export interface Cookie {
  name: string;
  value: string;
  domain: string;
  path: string;
  /** Seconds since 1970, or -1 for a cookie of the session. */
  expires: number;
  httpOnly: boolean;
  secure: boolean;
  sameSite?: "Strict" | "Lax" | "None" | null;
}

/** Needs `url`, or both `domain` and `path`. */
export interface NewCookie {
  name: string;
  value: string;
  url?: string;
  domain?: string;
  path?: string;
  expires?: number;
  httpOnly?: boolean;
  secure?: boolean;
  sameSite?: "Strict" | "Lax" | "None";
}

export interface StorageState {
  cookies: Cookie[];
  origins: { origin: string; localStorage: { name: string; value: string }[] }[];
}

export interface ContextOptions {
  /** What `context.storageState()` gave, or the path of a file with it. */
  storageState?: string | StorageState;
  /** 1280 x 720 by default. `null` leaves the window as it is. */
  viewport?: ViewportSize | null;
  baseURL?: string;
}

export interface BrowserType {
  name(): string;
  launch(options?: LaunchOptions): Promise<Browser>;
  /** `endpoint` is like `http://127.0.0.1:9222`, or a `ws://` address. */
  connectOverCDP(endpoint: string, options?: ConnectOptions): Promise<Browser>;
}

export const chromium: BrowserType;

export interface Browser {
  contexts(): BrowserContext[];
  isConnected(): boolean;
  newContext(options?: ContextOptions): Promise<BrowserContext>;
  /** A page in a context of its own, which is closed with it. */
  newPage(options?: ContextOptions): Promise<Page>;
  close(): Promise<void>;
}

export interface BrowserContext {
  browser(): Browser;
  pages(): Page[];
  newPage(): Promise<Page>;
  cookies(): Promise<Cookie[]>;
  addCookies(cookies: readonly NewCookie[]): Promise<void>;
  clearCookies(): Promise<void>;
  storageState(options?: { path?: string }): Promise<StorageState>;
  setDefaultTimeout(timeout: number): void;
  close(): Promise<void>;
}

export type WaitUntil = "load" | "domcontentloaded";
export type ElementState = "attached" | "detached" | "visible" | "hidden";
export type OptionNames = string | { value: string } | { label: string } | readonly (string | { value: string } | { label: string })[] | null;
export type RouteHandler = (route: Route, request: Request) => unknown;

export interface Page {
  context(): BrowserContext;
  /** Always resolves to `null`, because loupe does not tell about the response. */
  goto(url: string, options?: TimeoutOptions & { waitUntil?: WaitUntil }): Promise<null>;
  /** Where the page was when the last call was answered. */
  url(): string;
  title(): Promise<string>;
  content(): Promise<string>;
  /** What JSON does not have, such as `undefined`, comes back as `null`. */
  evaluate<R, Arg>(pageFunction: (arg: Arg) => R, arg: Arg): Promise<Awaited<R>>;
  evaluate<R>(pageFunction: () => R): Promise<Awaited<R>>;
  evaluate<R = any>(script: string, arg?: unknown): Promise<R>;
  /** Resolves to nothing, and not to a handle. */
  waitForFunction<Arg>(pageFunction: (arg: Arg) => unknown, arg: Arg, options?: TimeoutOptions): Promise<void>;
  waitForFunction(pageFunction: () => unknown, arg?: undefined, options?: TimeoutOptions): Promise<void>;
  waitForFunction(script: string, arg?: unknown, options?: TimeoutOptions): Promise<void>;
  /** A PNG file. */
  screenshot(options?: TimeoutOptions & { path?: string; type?: "png"; fullPage?: false }): Promise<Bytes>;
  waitForSelector(selector: string, options: TimeoutOptions & { state: "hidden" | "detached" }): Promise<null>;
  waitForSelector(selector: string, options?: TimeoutOptions & { state?: "attached" | "visible" }): Promise<Locator>;
  /** `url` is a whole address, one relative to `baseURL`, a glob or a RegExp. */
  waitForURL(url: string | RegExp, options?: TimeoutOptions & { waitUntil?: WaitUntil }): Promise<void>;
  setViewportSize(size: ViewportSize): Promise<void>;
  viewportSize(): ViewportSize | null;
  setDefaultTimeout(timeout: number): void;

  locator(selector: string): Locator;
  getByRole(role: string, options?: { name?: string; exact?: boolean }): Locator;
  getByText(text: string, options?: { exact?: boolean }): Locator;
  getByLabel(text: string, options?: { exact?: boolean }): Locator;
  getByTestId(testId: string): Locator;

  route(url: string, handler: RouteHandler): Promise<void>;
  unroute(url: string, handler?: RouteHandler): Promise<void>;

  close(): Promise<void>;
  isClosed(): boolean;

  // These take the first element that matches.
  click(selector: string, options?: TimeoutOptions): Promise<void>;
  fill(selector: string, value: string, options?: TimeoutOptions): Promise<void>;
  press(selector: string, key: string, options?: TimeoutOptions): Promise<void>;
  check(selector: string, options?: TimeoutOptions): Promise<void>;
  uncheck(selector: string, options?: TimeoutOptions): Promise<void>;
  selectOption(selector: string, values: OptionNames, options?: TimeoutOptions): Promise<void>;
  textContent(selector: string, options?: TimeoutOptions): Promise<string>;
  inputValue(selector: string, options?: TimeoutOptions): Promise<string>;
  isVisible(selector: string, options?: TimeoutOptions): Promise<boolean>;
}

/** Names an element, and looks for it again each time. More than one match is an error, unless `first`, `last` or `nth` picks one. */
export interface Locator {
  page(): Page;
  first(): Locator;
  last(): Locator;
  nth(index: number): Locator;
  click(options?: TimeoutOptions): Promise<void>;
  fill(value: string, options?: TimeoutOptions): Promise<void>;
  press(key: string, options?: TimeoutOptions): Promise<void>;
  check(options?: TimeoutOptions): Promise<void>;
  uncheck(options?: TimeoutOptions): Promise<void>;
  selectOption(values: OptionNames, options?: TimeoutOptions): Promise<void>;
  waitFor(options?: TimeoutOptions & { state?: ElementState }): Promise<void>;
  textContent(options?: TimeoutOptions): Promise<string>;
  inputValue(options?: TimeoutOptions): Promise<string>;
  /** Does not wait. */
  isVisible(options?: TimeoutOptions): Promise<boolean>;
  /** Does not wait. */
  count(): Promise<number>;
  toString(): string;
}

export interface Request {
  url(): string;
  method(): string;
  /** With names in lower case. */
  headers(): Record<string, string>;
  postData(): string | null;
  /** Such as `document`, `fetch` or `image`. */
  resourceType(): string;
}

export type AbortCode =
  | "aborted" | "accessdenied" | "addressunreachable" | "blockedbyclient" | "blockedbyresponse" | "connectionaborted" | "connectionclosed"
  | "connectionfailed" | "connectionrefused" | "connectionreset" | "failed" | "internetdisconnected" | "namenotresolved" | "timedout";

/** A request that waits for exactly one decision. Until then, no call to the same browser may be made from its handler. */
export interface Route {
  request(): Request;
  /** Takes one of `body`, `json` and `path`. */
  fulfill(options?: {
    status?: number;
    headers?: Record<string, string>;
    contentType?: string;
    body?: string | Uint8Array;
    json?: unknown;
    path?: string;
  }): Promise<void>;
  /** `headers` replaces all headers. */
  continue(options?: { url?: string; method?: string; headers?: Record<string, string>; postData?: string | Uint8Array | object }): Promise<void>;
  abort(errorCode?: AbortCode): Promise<void>;
}

export interface LocatorAssertions {
  not: LocatorAssertions;
  toBeVisible(options?: TimeoutOptions): Promise<void>;
  toBeHidden(options?: TimeoutOptions): Promise<void>;
  /** The whole text, with runs of white space as one space. */
  toHaveText(expected: string | RegExp, options?: TimeoutOptions): Promise<void>;
  toContainText(expected: string | RegExp, options?: TimeoutOptions): Promise<void>;
  toHaveValue(expected: string | RegExp, options?: TimeoutOptions): Promise<void>;
}

export interface PageAssertions {
  not: PageAssertions;
  /** A whole address, one relative to `baseURL`, a glob or a RegExp. */
  toHaveURL(expected: string | RegExp, options?: TimeoutOptions): Promise<void>;
}

/** Tries again until it holds, for 5000 ms unless told otherwise. */
export function expect(locator: Locator): LocatorAssertions;
export function expect(page: Page): PageAssertions;

export class LoupeError extends Error {
  /** A kind of error of `loupe --pipe`, or `Closed`, `DaemonExited`, `DaemonNotFound`, `RouteDeadlock`, `RouteHandled`, `RouteTimeout` or `Unsupported`. */
  readonly kind: string;
  /** The words of loupe. They may change. */
  readonly detail: string;
  /** A PNG file with a frame around the elements that were meant and the reason, after `failureScreenshots`. Not there if it could not be taken. */
  readonly screenshot?: Bytes;
}
export class TimeoutError extends LoupeError {}
export class ExpectationError extends LoupeError {}
