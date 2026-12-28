import { AsyncLocalStorage } from "node:async_hooks";
import { spawn } from "node:child_process";
import { closedError, fromReply, LoupeError } from "./errors.js";

const PROTOCOL_VERSION = 1;
const CLIENT = { name: "loupe-client", version: "0.1.0" };
/** Fewer than the daemon reads ahead or sets aside, so that a decision about a route never waits behind other requests. */
const MAX_IN_FLIGHT = 64;
const STDERR_CHARS = 4096;
/** The daemon gives what it works on ten seconds after the end of its input. */
const EXIT_MS = 15_000;
/** For the last words of a daemon that has exited. A browser it left behind can hold its stderr open. */
const LAST_WORDS_MS = 500;
/** How long a daemon that does not answer has for each step of its end: once its input has ended, and after SIGTERM. */
const STEP_MS = 2_000;

/** Says which route is undecided in the code that runs now: `{connection, isDecided}`. */
export const deciding = new AsyncLocalStorage();

/** One `loupe --pipe`, and the requests to it. */
export class Connection {
  #child;
  #program;
  #lastId = 0;
  #pending = new Map();
  /** Requests that wait for others to be answered, or for room in the pipe. */
  #waiting = [];
  #inFlight = 0;
  #isFull = false;
  #part = [];
  #stderr = "";
  /** Why nothing can be sent any more. */
  #failure = null;
  #isEnding = false;
  #exited;
  #limits = { lineBytes: Infinity, depth: Infinity };
  /** Gets the notifications, as `(method, params)`. */
  onNotification = () => {};
  /** Called once, when nothing can be sent any more. */
  onEnd = () => {};

  /** `program` is a path, or an array of a path and its first arguments. */
  constructor(program) {
    this.#spawn([program ?? (process.env.LOUPE_BIN || "loupe")].flat());
  }

  async initialize() {
    const hello = await this.call("initialize", { protocolVersion: PROTOCOL_VERSION, client: CLIENT });
    if (hello.protocolVersion !== PROTOCOL_VERSION) throw new LoupeError(`loupe ${hello.version} speaks version ${hello.protocolVersion} of the protocol`, "UnsupportedProtocol");
    this.#limits = hello.limits;
  }

  #spawn([program, ...args]) {
    this.#program = program;
    // On Windows a child ends together with Node unless it is detached, and would leave its browser behind. So everywhere
    // the end of its input tells the daemon that this program is gone.
    const child = spawn(program, [...args, "--pipe"], { stdio: ["pipe", "pipe", "pipe"], windowsHide: true, detached: process.platform === "win32" });
    this.#child = child;
    child.stdin.on("error", () => {}); // The exit says more.
    child.stdin.on("drain", () => {
      this.#isFull = false;
      this.#flush();
    });
    child.stdout.setEncoding("utf8").on("data", (text) => this.#read(text));
    child.stderr.setEncoding("utf8").on("data", (text) => (this.#stderr = (this.#stderr + text).slice(-STDERR_CHARS)));
    this.#exited = new Promise((resolve) => {
      child.on("error", (error) => {
        if (child.pid !== undefined) return;
        const hint = "Give its path as loupePath to launch(), in LOUPE_BIN, or have loupe in PATH.";
        this.#fail(new LoupeError(`could not start loupe as "${program}": ${error.message}. ${hint}`, "DaemonNotFound", error.message));
        resolve();
      });
      child.on("exit", (code, signal) => {
        const finish = () => {
          clearTimeout(timer);
          const how = signal ? `was ended by ${signal}` : `exited with code ${code}`;
          const words = this.#stderr.trim();
          this.#fail(this.#isEnding ? closedError() : new LoupeError(`loupe ${how}${words ? `, and said:\n${words}` : ""}`, "DaemonExited", words));
          for (const stream of child.stdio) stream.destroy();
          resolve();
        };
        const timer = setTimeout(finish, LAST_WORDS_MS);
        child.on("close", finish);
      });
    });
  }

  get isClosed() {
    return this.#failure !== null || this.#isEnding;
  }

  /** Why a call fails without being sent. */
  closedError() {
    const { message, kind, detail } = this.#failure ?? closedError();
    return new LoupeError(message, kind, detail);
  }

  /** Refuses what a route handler asks for before it has decided. */
  assertDecided(method) {
    const route = deciding.getStore();
    if (route?.connection !== this || route.isDecided) return;
    const text = `${method} was called from a route handler that has not decided about its request yet. loupe does nothing else until then, so this would never end. Call route.fulfill(), route.continue() or route.abort() first.`;
    throw new LoupeError(text, "RouteDeadlock", text);
  }

  /**
   * Sends a request, and resolves to its result. An urgent one goes ahead of those that wait here.
   * @returns {Promise<any>}
   */
  async call(method, params, { isUrgent = false } = {}) {
    if (!isUrgent) this.assertDecided(method);
    if (this.isClosed) throw this.closedError();
    const id = ++this.#lastId;
    const line = JSON.stringify({ jsonrpc: "2.0", id, method, params });
    const problem = this.#problemOf(line);
    if (problem) throw new LoupeError(`${method}: ${problem}`, "InvalidParams", problem);
    // The stack of the caller is gone when the answer comes.
    const origin = new Error();
    Error.captureStackTrace(origin, this.call);
    return new Promise((resolve, reject) => {
      const fail = (error) => {
        error.stack = `${error.name}: ${error.message}\n${origin.stack.split("\n").slice(1).join("\n")}`;
        reject(error);
      };
      this.#pending.set(id, { method, timeoutMs: params?.timeoutMs, isUrgent, resolve, reject, fail });
      if (isUrgent) this.#child.stdin.write(line + "\n");
      else {
        this.#waiting.push({ id, line });
        this.#flush();
      }
    });
  }

  /** The daemon cannot say which request had such a line, so it must not get one. */
  #problemOf(line) {
    if (line.length > this.#limits.lineBytes / 3 && Buffer.byteLength(line) > this.#limits.lineBytes) return `the request is longer than ${this.#limits.lineBytes} bytes`;
    if (line.includes("\\ud") && /(?<!\\)(?:\\\\)*\\ud[89a-f]/.test(line)) return "a text has half of a surrogate pair, which is not Unicode";
    let depth = 0;
    let isQuoted = false;
    for (let at = 0; at < line.length; at++) {
      const char = line[at];
      if (char === '"') isQuoted = !isQuoted;
      else if (isQuoted) at += char === "\\" ? 1 : 0;
      else if (char === "[" || char === "{") depth++;
      else if (char === "]" || char === "}") depth--;
      if (depth > this.#limits.depth) return `the value is nested deeper than ${this.#limits.depth}`;
    }
    return null;
  }

  #flush() {
    while (this.#waiting.length > 0 && !this.#isFull && this.#inFlight < MAX_IN_FLIGHT) {
      this.#inFlight++;
      this.#isFull = !this.#child.stdin.write(this.#waiting.shift().line + "\n");
    }
  }

  #read(text) {
    const lines = text.split("\n");
    this.#part.push(lines[0]);
    if (lines.length === 1) return;
    lines[0] = this.#part.join("");
    this.#part = [lines.pop()];
    for (const line of lines) if (line.trim() !== "" && !this.#failure) this.#receive(line);
  }

  #receive(line) {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      return this.#giveUp(`"${this.#program}" does not speak the protocol of loupe, it said: ${line.slice(0, 200)}`);
    }
    if (message.method !== undefined) return this.onNotification(message.method, message.params);
    const request = this.#pending.get(message.id);
    // Only a request that could not be read is answered without its id.
    if (!request) return this.#giveUp(`loupe answered something that was not asked: ${line.slice(0, 200)}`);
    this.#pending.delete(message.id);
    if (!request.isUrgent) this.#inFlight--;
    if (message.error) request.fail(fromReply(request.method, message.error, request.timeoutMs));
    else request.resolve(message.result);
    this.#flush();
  }

  #giveUp(text) {
    this.#fail(new LoupeError(text, "UnexpectedReply", text));
    this.#child.kill();
  }

  /** Fails all calls, and has a daemon that does not answer end. It may still be able to take its browser with it. */
  abandon(error) {
    this.#fail(error);
    this.#child.stdin.end();
    const timers = [undefined, "SIGKILL"].map((signal, index) => setTimeout(() => this.#child.kill(signal), (index + 1) * STEP_MS));
    this.#exited.then(() => timers.forEach(clearTimeout));
  }

  #fail(error) {
    if (this.#failure) return;
    this.#failure = error;
    const pending = [...this.#pending.values()];
    this.#pending.clear();
    this.#waiting = [];
    // Each gets an error of its own, because each has a stack of its own.
    for (const { fail } of pending) fail(new error.constructor(error.message, error.kind, error.detail));
    this.onEnd();
  }

  /** Closes the browser, ends the daemon and waits until it is gone. */
  async close(browser) {
    if (!this.isClosed) {
      const goodbye = [browser && this.call("browser.close", { browser }), this.call("shutdown")];
      for (const call of goodbye) call?.catch(() => {});
      this.#isEnding = true;
      // What is sent goes on. Nobody waits for the rest.
      this.#isFull = false;
      const last = this.#waiting.splice(browser ? -2 : -1);
      for (const { id } of this.#waiting.splice(0)) {
        this.#pending.get(id).fail(closedError());
        this.#pending.delete(id);
      }
      this.#child.stdin.end(last.map(({ line }) => line + "\n").join(""));
    }
    const timer = setTimeout(() => this.#child.kill("SIGKILL"), EXIT_MS);
    await this.#exited;
    clearTimeout(timer);
  }
}
