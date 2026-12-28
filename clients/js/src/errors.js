/** Anything that loupe, or this client, refuses or fails at. `kind` is for programs, see docs/protocol.md. */
export class LoupeError extends Error {
  constructor(message, kind = "Other", detail = "") {
    super(message);
    this.name = "LoupeError";
    this.kind = kind;
    this.detail = detail;
  }
}

/** The time was up. */
export class TimeoutError extends LoupeError {
  constructor(message, kind = "Timeout", detail = "") {
    super(message, kind, detail);
    this.name = "TimeoutError";
  }
}

/** What `expect` waited for did not come. */
export class ExpectationError extends LoupeError {
  constructor(message, detail = message) {
    super(message, "ExpectationFailed", detail);
    this.name = "ExpectationError";
  }
}

/** Something of Playwright that this client does not have. */
export const unsupported = (what) => new LoupeError(`${what} is not supported by the loupe client`, "Unsupported", what);

export const closedError = (what = "Target page, context or browser has been closed") => new LoupeError(what, "Closed", what);

const WAITED_IN_VAIN = new Set(["Timeout", "ElementNotFound", "ElementNotClickable", "ElementNotReady"]);

/** The error for the answer of the daemon to `method`. */
export function fromReply(method, { message, data }, timeoutMs) {
  const kind = data?.kind ?? "Other";
  const detail = data?.detail ?? message;
  const text = detail || kind;
  if (kind === "ExpectationFailed") return new ExpectationError(`${method}: ${text}`, detail);
  if (kind === "AmbiguousLocator") return new LoupeError(`${method}: strict mode violation: ${text}`, kind, detail);
  if (WAITED_IN_VAIN.has(kind)) {
    const limit = timeoutMs === undefined ? "the time was up" : `Timeout ${timeoutMs}ms exceeded`;
    return new TimeoutError(`${method}: ${limit}${text === "Timeout" ? "" : `: ${text}`}`, kind, detail);
  }
  return new LoupeError(`${method}: ${detail ? `${kind}: ${detail}` : kind}`, kind, detail);
}
