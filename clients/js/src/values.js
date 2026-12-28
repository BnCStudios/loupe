// Turns the arguments of Playwright's methods into those of the protocol. Whatever cannot be turned is refused here.
import { Script } from "node:vm";
import { LoupeError, unsupported } from "./errors.js";

export const DEFAULT_TIMEOUT = 30_000;
/** The protocol has it as an unsigned number of 32 bits. */
const MAX_TIMEOUT = 2 ** 32 - 1;

/** Milliseconds for the protocol. 0 is no limit in Playwright, and here about 50 days. */
export function toTimeoutMs(timeout, fallback = DEFAULT_TIMEOUT) {
  const wanted = timeout ?? fallback;
  if (typeof wanted !== "number" || !(wanted >= 0)) throw new TypeError(`timeout: expected a number of milliseconds, not ${wanted}`);
  return wanted === 0 ? MAX_TIMEOUT : Math.min(Math.ceil(wanted), MAX_TIMEOUT);
}

/** The options, after a look at their names. `harmless` has values that change nothing. */
export function toOptions(method, options, names, harmless = {}) {
  if (options === undefined || options === null) return {};
  if (typeof options !== "object") throw new TypeError(`${method}: expected an object with options, not ${typeof options}`);
  for (const [name, value] of Object.entries(options)) {
    if (value === undefined || names.includes(name)) continue;
    if (!(name in harmless)) throw unsupported(`${method}: the option "${name}"`);
    if (value !== harmless[name]) throw unsupported(`${method}: ${name}: ${JSON.stringify(value)}`);
  }
  return options;
}

export function toText(method, name, value) {
  if (value instanceof RegExp) throw unsupported(`${method}: a RegExp as ${name}`);
  if (typeof value !== "string") throw new TypeError(`${method}: ${name}: expected a string, not ${value === null ? "null" : typeof value}`);
  return value;
}

export function toChoice(method, name, value, choices) {
  if (value === undefined || choices.includes(value)) return value;
  throw unsupported(`${method}: ${name}: ${JSON.stringify(value)}`);
}

// Selectors.

const NOT_CSS = /:(?:has-text|text|text-is|text-matches|visible|nth-match|light|left-of|right-of|above|below|near)\b/;
const quotedText = (text) => {
  const [, quote, inner] = /^(["'])(.*)\1$/s.exec(text) ?? [];
  return quote ? { text: inner.replace(/\\(.)/gs, "$1"), exact: true } : { text };
};

/** The locator of the protocol for a selector of Playwright. */
export function toLocator(selector) {
  const text = toText("locator", "selector", selector).trim();
  if (/^["']/.test(text)) return quotedText(text);
  const bare = text.replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/gs, '""');
  if (bare.includes(">>")) throw unsupported(`the selector "${text}": ">>"`);
  if (/^(\/\/|\.\.|\(\/\/)/.test(text)) throw unsupported(`the selector "${text}": XPath`);
  const [, engine, body] = /^([a-zA-Z_][\w:-]*)\s*=(.*)$/s.exec(text) ?? [];
  if (engine === "text") {
    if (/^\s*\/.*\/\w*$/s.test(body)) throw unsupported(`the selector "${text}": a RegExp`);
    return quotedText(body.trim());
  }
  if (engine === "data-testid") return { testId: body.trim() };
  if (engine && engine !== "css") throw unsupported(`the selector "${text}": the engine "${engine}"`);
  const [pseudo] = NOT_CSS.exec(bare) ?? [];
  if (pseudo) throw unsupported(`the selector "${text}": "${pseudo}"`);
  return { css: engine ? body.trim() : text };
}

// Addresses.

const isWhole = (url) => /^[a-z][a-z\d+.-]*:/i.test(url);
const parsed = (url, base) => {
  try {
    return new URL(url, base).href;
  } catch {
    return url;
  }
};

export const toUrl = (url, baseURL) => (baseURL === undefined ? url : parsed(url, baseURL));

/** An address or a glob, relative to `baseURL`, as the browser would write it. */
export function toPattern(method, pattern, baseURL) {
  if (typeof pattern === "function") throw unsupported(`${method}: a function for the address`);
  const text = toText(method, "url", pattern);
  if (isWhole(text)) return /[*{]/.test(text) ? text : parsed(text);
  if (baseURL === undefined || /^[*{]/.test(text)) return text;
  return parsed(text, baseURL).replace(/%7B/g, "{").replace(/%7D/g, "}");
}

/** The same as a glob of the protocol, for what is looked at here. */
export function toRegExp(glob) {
  // Brackets without a partner are plain characters, and so are commas outside of brackets.
  const pairs = new Set();
  const open = [];
  glob.split("").forEach((char, at) => {
    if (char === "{") open.push(at);
    else if (char === "}" && open.length > 0) pairs.add(open.pop()).add(at);
  });
  let depth = 0;
  const source = Array.from(glob.matchAll(/\*\*+|[^]/g)).map(({ 0: part, index }) => {
    if (part[0] === "*") return part.length > 1 ? "[^]*" : "[^/]*";
    if (pairs.has(index)) return (depth += part === "{" ? 1 : -1), part === "{" ? "(?:" : ")";
    return part === "," && depth > 0 ? "|" : part.replace(/[\\^$.*+?()[\]{}|/]/g, "\\$&");
  });
  return new RegExp(`^${source.join("")}$`);
}

// Scripts.

const compiles = (source) => {
  try {
    return Boolean(new Script(`(${source}\n)`));
  } catch {
    return false;
  }
};

/** Whether the text is one function, and not a call of it or something else. */
function isFunctionText(text) {
  const start = text.replace(/^(?:\s|\/\/.*\n|\/\*[^]*?\*\/)+/, "");
  if (/^(async\s+)?function\b/.test(start)) return true;
  const head = start.replace(/^async\b(?!\s*=>)\s*/, "");
  if (/^[\p{ID_Start}$_][\p{ID_Continue}$]*\s*=>/u.test(head)) return true;
  // What is before the arrow is a list of parameters. Few of them have arrows of their own.
  let at = -1;
  for (let count = 0; count < 3 && head.startsWith("("); count++) {
    at = head.indexOf("=>", at + 1);
    if (at === -1) return false;
    if (compiles(`${head.slice(0, at)}=> 0`)) return true;
  }
  return false;
}

function toFunctionText(method, own) {
  const text = own.toString();
  if (compiles(text)) return text;
  // A method of an object or a class is written without the word.
  const spelled = text.startsWith("async ") ? `async function ${text.slice(6)}` : `function ${text}`;
  if (compiles(spelled)) return spelled;
  throw new TypeError(`${method}: the function has no source that the page could run`);
}

/** Refuses what JSON would change without a word. */
function checkJson(method, arg) {
  JSON.stringify(arg, function (key) {
    const value = this[key];
    const tag = Object.prototype.toString.call(value).slice(8, -1);
    const isFine = ["String", "Boolean", "Null", "Array", "Object"].includes(tag) || (tag === "Number" && Number.isFinite(value)) || (tag === "Undefined" && !Array.isArray(this));
    if (!isFine) throw unsupported(`${method}: ${tag === "Number" ? value : tag} in the argument`);
    return value;
  });
}

/** `function` and `arg`, or `expression`. */
export function toScript(method, script, arg) {
  const isFunction = typeof script === "function";
  if (!isFunction && typeof script !== "string") throw new TypeError(`${method}: expected a function or a string, not ${typeof script}`);
  if (isFunction || isFunctionText(script)) {
    checkJson(method, arg);
    return { function: isFunction ? toFunctionText(method, script) : script, arg };
  }
  if (arg !== undefined) throw unsupported(`${method}: an argument for an expression, which is no function,`);
  return { expression: script };
}

// Routes.

const toHeaders = (headers) => headers && Object.entries(headers).filter(([, value]) => value !== undefined).map(([name, value]) => ({ name, value: String(value) }));
const toBytes = (value) => Buffer.from(value.buffer, value.byteOffset, value.byteLength).toString("base64");

const TYPES = {
  css: "text/css", gif: "image/gif", htm: "text/html", html: "text/html", ico: "image/x-icon", jpeg: "image/jpeg", jpg: "image/jpeg", js: "text/javascript",
  json: "application/json", mjs: "text/javascript", pdf: "application/pdf", png: "image/png", svg: "image/svg+xml", txt: "text/plain", wasm: "application/wasm",
  webp: "image/webp", woff: "font/woff", woff2: "font/woff2", xml: "application/xml",
};

export function toFulfill(options, readFile) {
  const { status, headers, contentType, body, json, path } = toOptions("route.fulfill", options, ["status", "headers", "contentType", "body", "json", "path"]);
  if ([body, json, path].filter((value) => value !== undefined).length > 1) throw new TypeError("route.fulfill: takes only one of body, json and path");
  let list = toHeaders(headers);
  let type = contentType;
  const hasType = list?.some(({ name }) => name.toLowerCase() === "content-type");
  if (type !== undefined) list = list?.filter(({ name }) => name.toLowerCase() !== "content-type");
  else if (!hasType && json !== undefined) type = "application/json";
  else if (!hasType && path !== undefined) type = TYPES[/\.(\w+)$/.exec(path)?.[1].toLowerCase()] ?? "application/octet-stream";
  const out = { status, headers: list, contentType: type };
  if (json !== undefined) out.body = JSON.stringify(json);
  else if (path !== undefined) out.bodyBase64 = toBytes(readFile(path));
  else if (ArrayBuffer.isView(body)) out.bodyBase64 = toBytes(body);
  else if (body !== undefined) out.body = toText("route.fulfill", "body", body);
  return { fulfill: out };
}

export function toContinue(options) {
  const { url, method, headers, postData } = toOptions("route.continue", options, ["url", "method", "headers", "postData"]);
  const out = { url, method, headers: toHeaders(headers) };
  if (ArrayBuffer.isView(postData)) out.postDataBase64 = toBytes(postData);
  else if (postData !== undefined && postData !== null) out.postData = typeof postData === "string" ? postData : JSON.stringify(postData);
  return { continue: out };
}

const REASONS = [
  "Failed", "Aborted", "TimedOut", "AccessDenied", "ConnectionClosed", "ConnectionReset", "ConnectionRefused", "ConnectionAborted", "ConnectionFailed",
  "NameNotResolved", "InternetDisconnected", "AddressUnreachable", "BlockedByClient", "BlockedByResponse",
];

export function toAbort(errorCode = "failed") {
  const reason = REASONS.find((name) => name.toLowerCase() === errorCode);
  if (!reason) throw new LoupeError(`route.abort: there is no error code ${JSON.stringify(errorCode)}`, "InvalidValue");
  return { abort: reason };
}

// Everything else.

/** Values or labels. */
export function toOptionNames(method, values) {
  return (values === null ? [] : [values].flat()).map((value) => {
    if (typeof value !== "object" || value === null) return toText(method, "values", value);
    const { value: own, label } = toOptions(method, value, ["value", "label"]);
    if ((own === undefined) === (label === undefined)) throw unsupported(`${method}: an option by both its value and its label`);
    return toText(method, "values", own ?? label);
  });
}

/** Gives `prototype` a method that says so for each name that Playwright has and this client has not. */
export function refuse(prototype, type, names) {
  for (const name of names.split(" ")) {
    if (name in prototype) continue;
    Object.defineProperty(prototype, name, {
      value() {
        throw unsupported(`${type}.${name}`);
      },
    });
  }
}
