import { Locator, matches, Page, poll } from "./api.js";
import { ExpectationError, unsupported } from "./errors.js";
import { refuse, toOptions, toRegExp, toText, toTimeoutMs } from "./values.js";

const DEFAULT_EXPECT_TIMEOUT = 5_000;

const normalize = (text) => text.replace(/\s+/g, " ").trim();
const show = (value) => (value instanceof RegExp ? String(value) : `'${value}'`);

class Assertions {
  constructor(target, isNot = false) {
    this._target = target;
    this._isNot = isNot;
  }

  get not() {
    return new this.constructor(this._target, !this._isNot);
  }

  /** Fails unless `test` holds for what `read` gives, or does not hold after `not`, before the time is up. */
  _retry(...how) {
    return this._target._withPicture(this.#retry(...how));
  }

  async #retry(name, subject, expected, timeout, read, test) {
    const timeoutMs = toTimeoutMs(timeout, DEFAULT_EXPECT_TIMEOUT);
    const { holds, seen, problem } = await poll(timeoutMs, read, (value) => test(value) !== this._isNot);
    if (holds) return;
    const what = `expect(${subject}).${this._isNot ? "not." : ""}${name}(${show(expected)})`;
    throw new ExpectationError(`${what}: Timeout ${timeoutMs}ms exceeded: ${seen === undefined ? problem || "there was no answer" : `it is ${show(seen)}`}`);
  }
}

class LocatorAssertions extends Assertions {
  async #native(method, options, params) {
    const { timeout } = toOptions(method, options, ["timeout"]);
    await this._target._act(method, { timeout: timeout ?? DEFAULT_EXPECT_TIMEOUT }, params);
  }

  /** Once of many times, so that an error is not the end yet. */
  #read(what, timeout) {
    return this._target._call(`locator.${what}`, { timeout });
  }

  toBeVisible(options) {
    return this.#native(this._isNot ? "expect.hidden" : "expect.visible", options);
  }

  toBeHidden(options) {
    return this.#native(this._isNot ? "expect.visible" : "expect.hidden", options);
  }

  async #text(name, expected, options, isPart) {
    const isPattern = expected instanceof RegExp;
    if (Array.isArray(expected)) throw unsupported(`expect.${name}: a list`);
    if (!isPattern) toText(`expect.${name}`, "expected", expected);
    if (!isPattern && !this._isNot) return this.#native("expect.text", options, { expected: { [isPart ? "contains" : "exact"]: expected } });
    const { timeout } = toOptions(`expect.${name}`, options, ["timeout"]);
    const wanted = isPattern ? null : normalize(expected);
    const test = (text) => (isPattern ? matches(expected, text) : isPart ? normalize(text).includes(wanted) : normalize(text) === wanted);
    return this._retry(name, this._target, expected, timeout, (left) => this.#read("textContent", left).then(({ text }) => text), test);
  }

  toHaveText(expected, options) {
    return this.#text("toHaveText", expected, options, false);
  }

  toContainText(expected, options) {
    return this.#text("toContainText", expected, options, true);
  }

  async toHaveValue(expected, options) {
    const isPattern = expected instanceof RegExp;
    if (!isPattern) toText("expect.toHaveValue", "expected", expected);
    if (!isPattern && !this._isNot) return this.#native("expect.value", options, { expected });
    const { timeout } = toOptions("expect.toHaveValue", options, ["timeout"]);
    const test = (value) => (isPattern ? matches(expected, value) : value === expected);
    return this._retry("toHaveValue", this._target, expected, timeout, (left) => this.#read("inputValue", left).then(({ value }) => value), test);
  }
}
refuse(LocatorAssertions.prototype, "expect(locator)", "toBeAttached toBeChecked toBeDisabled toBeEditable toBeEmpty toBeEnabled toBeFocused toBeInViewport toContainClass " +
  "toHaveAccessibleDescription toHaveAccessibleName toHaveAttribute toHaveClass toHaveCount toHaveCSS toHaveId toHaveJSProperty toHaveRole toHaveScreenshot toHaveValues " +
  "toMatchAriaSnapshot");

class PageAssertions extends Assertions {
  async toHaveURL(expected, options) {
    const { timeout } = toOptions("expect.toHaveURL", options, ["timeout"]);
    const page = this._target;
    const url = expected instanceof RegExp ? expected : page._toPattern("expect.toHaveURL", expected);
    if (expected instanceof RegExp || this._isNot) {
      const pattern = url instanceof RegExp ? url : toRegExp(url);
      return this._retry("toHaveURL", "page", expected, timeout, (left) => page._readUrl(left), (own) => matches(pattern, own));
    }
    await page._withPicture(page._call("expect.url", { url, timeoutMs: toTimeoutMs(timeout, DEFAULT_EXPECT_TIMEOUT) }));
  }
}
refuse(PageAssertions.prototype, "expect(page)", "toHaveTitle toHaveScreenshot toMatchAriaSnapshot");

/** Assertions that try again until they hold. */
export function expect(target, message) {
  if (message !== undefined) throw unsupported("expect: a message");
  if (target instanceof Locator) return new LocatorAssertions(target);
  if (target instanceof Page) return new PageAssertions(target);
  throw unsupported("expect: something else than a page or a locator");
}
