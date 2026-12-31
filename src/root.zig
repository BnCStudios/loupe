//! loupe: drives, inspects and tests pages in a headless Chromium, over the
//! Chrome DevTools Protocol.
//!
//! `Browser.launch` starts Chromium with a profile of its own, `Browser.openPage`
//! gives a `Page` to navigate, click and look at, and `Server` serves the files
//! under test on a loopback port. Everything waits with a time limit.

pub const version = "0.1.0";

pub const bench = @import("bench.zig");
pub const bound = @import("bound.zig");
pub const browser = @import("browser.zig");
pub const connection = @import("connection.zig");
pub const daemon = @import("daemon.zig");
pub const endpoint = @import("endpoint.zig");
pub const expect = @import("expect.zig");
pub const failure = @import("failure.zig");
pub const frame = @import("frame.zig");
pub const hub = @import("hub.zig");
pub const locator = @import("locator.zig");
pub const network = @import("network.zig");
pub const page = @import("page.zig");
pub const pipe = @import("pipe.zig");
pub const png = @import("png.zig");
pub const probe = @import("probe.zig");
pub const process_tree = @import("process_tree.zig");
pub const runner = @import("runner.zig");
pub const spec = @import("spec.zig");
pub const static_server = @import("static_server.zig");
pub const storage = @import("storage.zig");
pub const websocket = @import("websocket.zig");

pub const Browser = browser.Browser;
pub const Context = browser.Context;
pub const SharedBrowser = browser.SharedBrowser;
pub const LaunchOptions = browser.Options;
pub const ConnectOptions = browser.ConnectOptions;
pub const findExecutable = browser.findExecutable;
pub const removeStaleProfiles = browser.removeStaleProfiles;

pub const Navigation = page.Navigation;
pub const Page = page.Page;
pub const PageError = page.PageError;
pub const Ready = page.Ready;

pub const Locator = locator.Locator;
pub const Router = network.Router;
pub const StorageState = storage.StorageState;

pub const Server = static_server.Server;
pub const ServerOptions = static_server.Options;
pub const MemoryFile = static_server.MemoryFile;
pub const Request = static_server.Request;
pub const serveDir = static_server.serveDir;
pub const serveFiles = static_server.serveFiles;
/// Headers for `serveDir`, `serveFiles` and `ServerOptions`.
pub const cross_origin_isolation = static_server.cross_origin_isolation;

test {
    _ = bench;
    _ = bound;
    _ = browser;
    _ = connection;
    _ = daemon;
    _ = endpoint;
    _ = expect;
    _ = failure;
    _ = frame;
    _ = hub;
    _ = locator;
    _ = network;
    _ = page;
    _ = pipe;
    _ = png;
    _ = probe;
    _ = process_tree;
    _ = runner;
    _ = spec;
    _ = static_server;
    _ = storage;
    _ = websocket;
}
