// Stands in for `loupe` in mock.test.js. It checks each message against the protocol of `loupe --pipe`, and answers without a browser.
//
//   node mock-loupe.js '{"log": "<file>", "steps": {"<method>": [<step>, ...]}, ...}' --pipe
//
// The log gets each request as a line of JSON. A step says what happens to the next request of that method, and has any of:
//   result, error: {kind, detail, code}   the answer
//   routes: [{pattern, url, ...}]         ask the client about these requests first
//   delayMs, stderr, raw, exit, kill      wait, write something, or die
import { appendFileSync } from "node:fs";

const scenario = JSON.parse(process.argv[2]);
if (process.argv[3] !== "--pipe" || process.argv.length !== 4) {
  console.error("usage: loupe --pipe");
  process.exit(2);
}

// What a parameter may be. A name that ends in `?` can be left out.
const text = (value) => typeof value === "string";
const flag = (value) => typeof value === "boolean";
const uint = (max) => (value) => Number.isInteger(value) && value >= 0 && value <= max;
const ms = (value) => uint(2 ** 32 - 1)(value) && value > 0;
const number = (value) => typeof value === "number";
const anything = () => true;
const oneOf = (...names) => (value) => names.includes(value);
const list = (item) => (value) => Array.isArray(value) && value.every((own, index) => accepts(item, own, `[${index}]`));
const object = (fields, check = anything) => Object.assign((value) => value !== null && typeof value === "object" && !Array.isArray(value) && checkFields(fields, value) && check(value), { fields });
const count = (value, ...names) => names.filter((name) => value[name] !== undefined).length;

let problem;
function accepts(test, value, name) {
  if (test(value)) return true;
  problem ??= `${name} does not fit: ${JSON.stringify(value)?.slice(0, 100)}`;
  return false;
}
function checkFields(fields, value) {
  for (const name of Object.keys(value)) {
    if (!(name in fields) && !(`${name}?` in fields)) return (problem ??= `unknown field "${name}"`), false;
  }
  return Object.entries(fields).every(([spelled, test]) => {
    const name = spelled.replace("?", "");
    if (value[name] === undefined) return spelled.endsWith("?") || ((problem ??= `${name}: missing`), false);
    return accepts(test, value[name], name);
  });
}

const STATE = oneOf("attached", "detached", "visible", "hidden");
const HEADERS = list(object({ name: text, value: text }));
const LOCATOR = object(
  { "css?": text, "role?": text, "name?": text, "text?": text, "label?": text, "testId?": text, "exact?": flag, "first?": flag, "last?": flag, "nth?": uint(2 ** 32 - 1) },
  (own) =>
    count(own, "css", "role", "text", "label", "testId") === 1 && count(own, "first", "last", "nth") <= 1 &&
    (own.name === undefined || own.role !== undefined) && (own.exact === undefined || (own.css === undefined && own.testId === undefined)),
);
const COOKIE = object(
  { name: text, value: text, "url?": text, "domain?": text, "path?": text, "expires?": number, "httpOnly?": flag, "secure?": flag, "sameSite?": oneOf("Strict", "Lax", "None", null) },
  (own) => own.url !== undefined || (own.domain !== undefined && own.path !== undefined),
);
const STORAGE = object({ "cookies?": list(COOKIE), "origins?": list(object({ origin: text, "localStorage?": list(object({ name: text, value: text })) })) });
const DECISION = object(
  {
    "fulfill?": object({ "status?": (own) => uint(599)(own) && own >= 200, "headers?": HEADERS, "contentType?": text, "body?": text, "bodyBase64?": text }, (own) => count(own, "body", "bodyBase64") <= 1),
    "continue?": object({ "url?": text, "method?": text, "headers?": HEADERS, "postData?": text, "postDataBase64?": text }, (own) => count(own, "postData", "postDataBase64") <= 1),
    "abort?": oneOf("Failed", "Aborted", "TimedOut", "AccessDenied", "ConnectionClosed", "ConnectionReset", "ConnectionRefused", "ConnectionAborted", "ConnectionFailed", "NameNotResolved", "InternetDisconnected", "AddressUnreachable", "BlockedByClient", "BlockedByResponse"),
  },
  (own) => Object.keys(own).length === 1,
);
const script = (own) => count(own, "expression", "function") === 1 && (own.arg === undefined || own.function !== undefined);

const page = (fields, check) => object({ page: text, ...fields, "timeoutMs?": ms }, check);
const located = (fields) => page({ locator: LOCATOR, ...fields });
const METHODS = {
  initialize: object({ protocolVersion: ms, "client?": object({ name: text, "version?": text }) }),
  shutdown: object({}),
  "browser.launch": object({ "executable?": text, "args?": list(text), "transport?": oneOf("websocket", "pipe"), "hasNoSandbox?": flag, "profileParent?": text, "timeoutMs?": ms }),
  "browser.connectOverCDP": object({ endpoint: text, "timeoutMs?": ms }),
  "browser.newContext": object({ browser: text, "storageState?": STORAGE }),
  "browser.defaultContext": object({ browser: text }),
  "browser.close": object({ browser: text }),
  "context.newPage": object({ context: text }),
  "context.close": object({ context: text }),
  "context.cookies": object({ context: text }),
  "context.addCookies": object({ context: text, cookies: list(COOKIE) }),
  "context.clearCookies": object({ context: text }),
  "context.storageState": object({ context: text, "origins?": list(text) }),
  "page.goto": page({ url: text, "waitUntil?": oneOf("load", "domcontentloaded") }),
  "page.evaluate": page({ "expression?": text, "function?": text, "arg?": anything }, script),
  "page.waitForFunction": page({ "expression?": text, "function?": text, "arg?": anything }, script),
  "page.screenshot": page({}),
  "page.failureScreenshot": page({ reason: text, "locator?": LOCATOR }),
  "page.setViewport": page({ width: uint(2 ** 32 - 1), height: uint(2 ** 32 - 1), "deviceScaleFactor?": number }),
  "page.url": page({}),
  "page.title": page({}),
  "page.content": page({}),
  "page.waitForSelector": page({ selector: text, "state?": STATE }),
  "page.waitForURL": page({ url: text }),
  "page.close": page({}),
  "page.route": page({ pattern: text, "decision?": DECISION, "callback?": flag }, (own) => (own.callback === true) !== (own.decision !== undefined)),
  "page.unroute": object({ page: text, pattern: text }),
  "route.decide": object({ request: text, decision: DECISION }),
  "locator.click": located({}),
  "locator.check": located({}),
  "locator.uncheck": located({}),
  "locator.fill": located({ value: text }),
  "locator.press": located({ key: text }),
  "locator.selectOption": located({ values: list(text) }),
  "locator.waitFor": located({ "state?": STATE }),
  "locator.textContent": located({}),
  "locator.inputValue": located({}),
  "locator.isVisible": located({}),
  "locator.count": located({}),
  "expect.visible": located({}),
  "expect.hidden": located({}),
  "expect.text": located({ expected: object({ "exact?": text, "contains?": text }, (own) => Object.keys(own).length === 1) }),
  "expect.value": located({ expected: text }),
  "expect.url": page({ url: text }),
};

const last = { b: 0, c: 0, p: 0, r: 0 };
const open = new Set();
const make = (kind) => {
  const handle = `${kind}${++last[kind]}`;
  open.add(handle);
  return handle;
};
const RESULTS = {
  initialize: () => ({ protocolVersion: 1, version: "mock", methods: Object.keys(METHODS), notifications: ["route.request", "route.failed"], limits: { lineBytes: 65536, queuedRequests: 256, deferredRequests: 256, handles: 1024, depth: 128 } }),
  "browser.launch": () => ({ browser: make("b") }),
  "browser.connectOverCDP": () => ({ browser: make("b") }),
  "browser.newContext": () => ({ context: make("c") }),
  "browser.defaultContext": () => ({ context: make("c") }),
  "context.newPage": () => ({ page: make("p") }),
  "context.cookies": () => ({ cookies: [] }),
  "context.storageState": () => ({ cookies: [], origins: [] }),
  "page.evaluate": () => ({ value: null }),
  "page.screenshot": () => ({ format: "png", data: "iVBORw==" }),
  "page.failureScreenshot": () => ({ format: "png", data: "iVBORw==" }),
  "page.url": () => ({ url: "http://mock/" }),
  "page.title": () => ({ title: "title" }),
  "page.content": () => ({ content: "<html></html>" }),
  "page.unroute": () => ({ removed: 1 }),
  "locator.textContent": () => ({ text: "text" }),
  "locator.inputValue": () => ({ value: "value" }),
  "locator.isVisible": () => ({ visible: true }),
  "locator.count": () => ({ count: 2 }),
};

const log = (entry) => scenario.log && appendFileSync(scenario.log, JSON.stringify(entry) + "\n");
const write = (text) => {
  const bytes = Buffer.from(text + "\n");
  if (!scenario.chunkBytes) return void process.stdout.write(bytes);
  for (let at = 0; at < bytes.length; at += scenario.chunkBytes) pieces.push(bytes.subarray(at, at + scenario.chunkBytes));
};
// Small pieces with a pause in between arrive one by one.
const pieces = [];
if (scenario.chunkBytes) setInterval(() => pieces.length > 0 && process.stdout.write(pieces.shift()), 1).unref();
const say = (message) => write(JSON.stringify({ jsonrpc: "2.0", ...message }));
const refuse = (id, code, kind, detail) => say({ id, error: { code, message: `${kind}: ${detail}`, data: { kind, detail } } });
const sleep = (delay) => new Promise((resolve) => setTimeout(resolve, delay));

// Lines wait here until their turn, as in loupe. While a route waits for its decision, `route.decide` is taken out of them.
const inbox = [];
let wake = () => {};
let asked = null;

function takeDecision(line) {
  const { id, method, params } = JSON.parse(line);
  if (method !== "route.decide" || !asked) return false;
  log({ id, method, params });
  problem = undefined;
  if (!METHODS[method](params)) refuse(id, -32602, "InvalidParams", problem);
  else if (params.request !== asked.request) refuse(id, -32000, "UnknownRouteRequest", params.request);
  else {
    say({ id, result: null });
    asked.resolve();
    asked = null;
  }
  return true;
}

async function ask(data, page) {
  const { giveUp, ...own } = data;
  const request = `r${++last.r}`;
  const decided = new Promise((resolve) => (asked = { request, resolve }));
  say({ method: "route.request", params: { page, request, method: "GET", resourceType: "Fetch", headers: [], postData: null, postDataBase64: null, ...own } });
  if (giveUp) {
    await sleep(giveUp.afterMs);
    asked = null;
    return say({ method: "route.failed", params: { page, request, url: own.url, kind: giveUp.kind } });
  }
  await decided;
}

async function answer(line) {
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    return refuse(null, -32700, "ParseError", "the line is not JSON");
  }
  const { id, method, params = {} } = request;
  log({ id, method, params: request.params, pid: process.pid });
  const isRequest = request.jsonrpc === "2.0" && Number.isInteger(id) && Object.keys(request).every((key) => ["jsonrpc", "id", "method", "params"].includes(key));
  if (!isRequest) return refuse(null, -32600, "InvalidRequest", line);
  if (!(method in METHODS)) return refuse(id, -32601, "MethodNotFound", method);
  problem = undefined;
  if (!METHODS[method](params)) return refuse(id, -32602, "InvalidParams", `params: ${problem}`);
  for (const name of ["browser", "context", "page"]) if (params[name] !== undefined && !open.has(params[name])) return refuse(id, -32000, "UnknownHandle", params[name]);
  const step = scenario.steps?.[method]?.shift() ?? {};
  for (const data of step.routes ?? []) await ask(data, params.page);
  if (step.delayMs) await sleep(step.delayMs);
  if (step.stderr) await new Promise((resolve) => process.stderr.write(step.stderr, resolve));
  if (step.exit !== undefined) process.exit(step.exit);
  if (step.kill) process.kill(process.pid, "SIGKILL");
  if (step.raw !== undefined) return write(step.raw);
  if (step.error) return refuse(id, step.error.code ?? -32000, step.error.kind, step.error.detail ?? "");
  say({ id, result: step.result ?? RESULTS[method]?.() ?? null });
  if (/\.close$/.test(method)) open.delete(params[method.split(".")[0]]);
  if (method === "shutdown") await finish();
}

async function finish() {
  while (pieces.length > 0) await sleep(2);
  if (scenario.staysAfterShutdown) await sleep(60_000);
  log({ method: "(end)" });
  process.exit(0);
}

let part = "";
let hasEnded = false;
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  const lines = (part + chunk).split("\n");
  part = lines.pop();
  for (const line of lines) if (!asked || !takeDecision(line)) inbox.push(line);
  wake();
});
process.stdin.on("end", () => {
  hasEnded = true;
  wake();
});
while (true) {
  if (inbox.length > 0) await answer(inbox.shift());
  else if (hasEnded) await finish();
  else await new Promise((resolve) => (wake = resolve));
}
