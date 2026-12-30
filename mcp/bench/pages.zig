//! The pages of the benchmark, and what is done on them. They have the size and the kind
//! of steps of `benchmarks/rival-comparison.mjs` in Bloodwright, so that results can be
//! compared, but are pages of their own.

const std = @import("std");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;

/// Pages post what they were given here, and the server remembers the address.
pub const post_path = "/post";
/// As long as a real one. Typed key by key in one workload.
pub const note = "change-2291-was-read-twice-and-signed-by-the-night-shift-ok";

pub const Step = union(enum) {
    /// Goes to a page, and waits until it is loaded.
    open: []const u8,
    /// Reads the whole page, and expects this text in it.
    see: []const u8,
    click: []const u8,
    fill: [2][]const u8,
    /// Presses a key for each letter.
    type: [2][]const u8,
    /// Until this text is there.
    wait: []const u8,
    /// Expects the element to have exactly this text.
    read: [2][]const u8,
    /// Expects that the server got exactly one request like this.
    arrived: []const u8,
};

pub const Workload = struct {
    name: []const u8,
    /// What an MCP server is asked to do.
    steps: []const Step = &.{},
    /// Specs for a test runner instead of steps.
    is_runner: bool = false,
};

const desk_steps = [_]Step{
    .{ .open = "/desk.html" },
    .{ .see = "Larkspur" },
    .{ .fill = .{ "#find", "Larkspur" } },
    .{ .click = "#edit-larkspur" },
    .{ .click = "#solve" },
    .{ .click = "#keep" },
    .{ .read = .{ "#state", "Solved" } },
};

const shop_steps = [_]Step{
    .{ .open = "/shop.html" },
    .{ .see = "Kettle" },
    .{ .click = "#only-kitchen" },
    .{ .click = "#take-kettle" },
    .{ .click = "#take-plate" },
    .{ .click = "#to-checkout" },
    .{ .fill = .{ "#who", "Ada Example" } },
    .{ .fill = .{ "#mail", "ada@example.test" } },
    .{ .fill = .{ "#street", "10 Pine Street" } },
    .{ .click = "#buy" },
    .{ .see = "Thank you, Ada Example" },
    .{ .arrived = post_path ++ "?items=Kettle.Plate&who=Ada+Example" },
};

fn fleetSteps(comptime entry: enum { type, fill }) [6]Step {
    return .{
        .{ .fill = .{ "#find", "node-0420" } },
        .{ .click = "#edit-420" },
        @unionInit(Step, @tagName(entry), .{ "#note", note }),
        .{ .click = "#save" },
        .{ .wait = "Saved: " ++ note },
        .{ .arrived = post_path ++ "?note=" ++ note },
    };
}

/// `loupe` lists at most 2000 nodes of a page, and this is among the last of them.
const seen_in_fleet = "node-0320";

pub const workloads = [_]Workload{
    .{ .name = "dashboard", .steps = &desk_steps },
    .{ .name = "store", .steps = &shop_steps },
    .{ .name = "enterprise-500", .steps = &([_]Step{ .{ .open = "/fleet.html" }, .{ .see = seen_in_fleet } } ++ fleetSteps(.type)) },
    .{ .name = "warm-loop", .steps = &(desk_steps ++ shop_steps ++ [_]Step{.{ .open = "/fleet.html" }} ++ fleetSteps(.fill)) },
    .{ .name = "runner-40", .is_runner = true },
};

pub const suites = 8;
pub const tests_per_suite = 5;
const titles = [_][]const u8{ "alpha", "beta", "gamma" };
const board_path = "/board.html";

/// A file for `loupe test`. Its steps are those of `playwrightSpec`.
pub fn loupeSpec(arena: Allocator, site: []const u8, suite: usize) Allocator.Error![]const u8 {
    var tests: std.ArrayList([]const u8) = .empty;
    for (1..tests_per_suite + 1) |number| {
        var steps: std.ArrayList([]const u8) = .empty;
        try steps.append(arena, try std.fmt.allocPrint(arena, "{{\"method\":\"page.goto\",\"params\":{{\"url\":\"{s}{s}\"}}}}", .{ site, board_path }));
        for (titles) |title| {
            try steps.append(arena, try std.fmt.allocPrint(arena, "{{\"method\":\"locator.fill\",\"params\":{{\"locator\":{{\"role\":\"textbox\",\"name\":\"New task\"}},\"value\":\"{s}-{d}\"}}}}", .{ title, number }));
            try steps.append(arena, "{\"method\":\"locator.click\",\"params\":{\"locator\":{\"role\":\"button\",\"name\":\"Add it\"}}}");
        }
        try steps.append(arena, try std.fmt.allocPrint(arena, "{{\"method\":\"locator.check\",\"params\":{{\"locator\":{{\"role\":\"checkbox\",\"name\":\"Done beta-{d}\"}}}}}}", .{number}));
        try steps.append(arena, "{\"method\":\"expect.text\",\"params\":{\"locator\":{\"css\":\"#count\"},\"expected\":{\"exact\":\"3 tasks, 1 done\"}}}");
        try steps.append(arena, "{\"method\":\"locator.fill\",\"params\":{\"locator\":{\"css\":\"#only\"},\"value\":\"gamma\"}}");
        try steps.append(arena, "{\"method\":\"page.waitForFunction\",\"params\":{\"expression\":\"document.querySelectorAll('#tasks li').length === 1\"}}");
        try tests.append(arena, try std.fmt.allocPrint(arena, "{{\"name\":\"board {d}-{d}\",\"steps\":[\n{s}\n]}}", .{ suite, number, try std.mem.join(arena, ",\n", steps.items) }));
    }
    return std.fmt.allocPrint(arena, "{{\"tests\":[{s}]}}\n", .{try std.mem.join(arena, ",", tests.items)});
}

/// The same for runners that take specs of Playwright.
pub fn playwrightSpec(arena: Allocator, site: []const u8, suite: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\import {{ test, expect }} from '@playwright/test';
        \\for (let number = 1; number <= {d}; number++) {{
        \\  test('board {d}-' + number, async ({{ page }}) => {{
        \\    await page.goto('{s}{s}');
        \\    for (const title of ['{s}']) {{
        \\      await page.getByRole('textbox', {{ name: 'New task' }}).fill(title + '-' + number);
        \\      await page.getByRole('button', {{ name: 'Add it' }}).click();
        \\    }}
        \\    await page.getByRole('checkbox', {{ name: 'Done beta-' + number }}).check();
        \\    await expect(page.locator('#count')).toHaveText('3 tasks, 1 done');
        \\    await page.locator('#only').fill('gamma');
        \\    await expect(page.locator('#tasks li')).toHaveCount(1);
        \\  }});
        \\}}
        \\
    , .{ tests_per_suite, suite, site, board_path, try std.mem.join(arena, "', '", &titles) });
}

/// How often this was asked for says how many tests really ran.
pub const board_target = board_path;

pub const files = [_]loupe.MemoryFile{
    .{ .path = "desk.html", .body = page("Help desk", desk_body, desk_script) },
    .{ .path = "shop.html", .body = page("Corner shop", shop_body, shop_script) },
    .{ .path = "fleet.html", .body = page("Fleet", fleet_body, fleet_script) },
    .{ .path = "board.html", .body = page("Board", board_body, board_script) },
};

fn page(comptime title: []const u8, comptime body: []const u8, comptime script: []const u8) []const u8 {
    return "<!doctype html><html lang=en><meta charset=utf-8><link rel=icon href='data:,'><title>" ++ title ++
        "</title><style>body{font:16px system-ui;max-width:720px;margin:24px auto}table{width:100%;border-collapse:collapse}" ++
        "th,td{border-bottom:1px solid #ccc;padding:8px;text-align:left}label{display:block;margin:8px 0}</style>" ++
        "<header><p>Example company</p></header><main><h1>" ++ title ++ "</h1>" ++ body ++
        "<p role=status id=said></p></main><footer><p>A page for a benchmark</p></footer><script>\n" ++
        "const at = (id) => document.getElementById(id);\n" ++
        "const send = (fields) => fetch('" ++ post_path ++ "?' + new URLSearchParams(fields), { method: 'POST', keepalive: true });\n" ++
        script ++ "\n</script></html>";
}

const desk_body =
    \\<label>Find a ticket <input id=find type=search></label>
    \\<table><caption>Open tickets</caption>
    \\<thead><tr><th>Customer</th><th>Urgency</th><th>State</th><th>Do</th></tr></thead>
    \\<tbody>
    \\<tr><th>Larkspur</th><td>High</td><td id=state>New</td><td><button id=edit-larkspur>Edit Larkspur</button></td></tr>
    \\<tr><th>Marigold</th><td>Low</td><td>New</td><td><button>Edit Marigold</button></td></tr>
    \\<tr><th>Foxglove</th><td>Normal</td><td>Waiting</td><td><button>Edit Foxglove</button></td></tr>
    \\<tr><th>Bluebell</th><td>Normal</td><td>In work</td><td><button>Edit Bluebell</button></td></tr>
    \\<tr><th>Cowslip</th><td>High</td><td>New</td><td><button>Edit Cowslip</button></td></tr>
    \\</tbody></table>
    \\<section id=editor hidden><h2>Ticket of Larkspur</h2><p>Say what became of it.</p>
    \\<button id=solve aria-pressed=false>It is solved</button> <button id=keep disabled>Keep</button></section>
;

const desk_script =
    \\at("find").oninput = () => {
    \\  const text = at("find").value.toLowerCase();
    \\  document.querySelectorAll("tbody tr").forEach((row) => { row.hidden = !row.cells[0].textContent.toLowerCase().includes(text); });
    \\};
    \\at("edit-larkspur").onclick = () => { at("editor").hidden = false; };
    \\at("solve").onclick = () => { at("solve").ariaPressed = "true"; at("keep").disabled = false; };
    \\at("keep").onclick = () => {
    \\  at("state").textContent = "Solved";
    \\  at("editor").hidden = true;
    \\  at("said").textContent = "Larkspur is kept as Solved";
    \\  send({ ticket: "Larkspur" });
    \\};
;

const shop_body =
    \\<nav aria-label=Shelves><button id=only-kitchen>Kitchen</button> <button id=to-checkout>To the checkout</button></nav>
    \\<p role=status id=count>Nothing in the basket</p>
    \\<section id=shelf><h2 id=shelf-name>Everything</h2>
    \\<article><h3>Kettle</h3><p>For one liter, 24 euros</p><button id=take-kettle>Take a kettle</button></article>
    \\<article><h3>Plate</h3><p>Of steel, 12 euros</p><button id=take-plate>Take a plate</button></article>
    \\<article class=other><h3>Boots</h3><p>For wet days, 80 euros</p><button>Take boots</button></article>
    \\<article class=other><h3>Rope</h3><p>Ten meters, 22 euros</p><button>Take a rope</button></article></section>
    \\<section id=checkout hidden><h2>Checkout</h2><p id=basket></p><form id=order>
    \\<label>Your name <input id=who required></label><label>Your email <input id=mail type=email required></label>
    \\<label>Your street <input id=street required></label><button id=buy>Buy it</button></form></section>
;

const shop_script =
    \\const basket = [];
    \\const take = (item) => { basket.push(item); at("count").textContent = basket.length + " in the basket"; };
    \\at("take-kettle").onclick = () => take("Kettle");
    \\at("take-plate").onclick = () => take("Plate");
    \\at("only-kitchen").onclick = () => {
    \\  at("shelf-name").textContent = "Kitchen";
    \\  document.querySelectorAll(".other").forEach((article) => { article.hidden = true; });
    \\};
    \\at("to-checkout").onclick = () => { at("shelf").hidden = true; at("checkout").hidden = false; at("basket").textContent = basket.join(" and "); };
    \\at("order").onsubmit = (event) => {
    \\  event.preventDefault();
    \\  at("checkout").hidden = true;
    \\  at("said").textContent = "Thank you, " + at("who").value;
    \\  send({ items: basket.join("."), who: at("who").value });
    \\};
;

const fleet_body = "<label>Find a machine <input id=find type=search></label><table><tbody id=machines>" ++ fleetRows() ++
    "</tbody></table><section id=editor hidden><label>Note <input id=note></label><button id=save>Save the note</button></section>";

fn fleetRows() []const u8 {
    @setEvalBranchQuota(2_000_000);
    comptime var text: []const u8 = "";
    inline for (1..501) |number| text = text ++ std.fmt.comptimePrint(
        "<tr><th>node-{d:0>4}</th><td>north</td><td>{d}ms</td><td><button id=edit-{d}>Edit node-{d:0>4}</button></td></tr>",
        .{ number, 5 + (number * 17) % 200, number, number },
    );
    return text;
}

const fleet_script =
    \\at("find").oninput = () => { for (const row of at("machines").rows) row.hidden = !row.cells[0].textContent.includes(at("find").value); };
    \\at("edit-420").onclick = () => { at("editor").hidden = false; };
    \\at("save").onclick = async () => {
    \\  const note = at("note").value;
    \\  await send({ note });
    \\  at("said").textContent = "Saved: " + note;
    \\};
;

const board_body =
    \\<form id=add><label>New task <input id=task></label><button>Add it</button></form>
    \\<input id=only placeholder="Show only"><ul id=tasks></ul><p id=count>0 tasks, 0 done</p>
;

const board_script =
    \\const tasks = [];
    \\const show = () => {
    \\  at("tasks").replaceChildren(...tasks.filter((task) => task.title.includes(at("only").value)).map((task) => {
    \\    const item = document.createElement("li"), box = document.createElement("input");
    \\    box.type = "checkbox";
    \\    box.checked = task.isDone;
    \\    box.ariaLabel = "Done " + task.title;
    \\    box.onchange = () => { task.isDone = box.checked; show(); };
    \\    item.append(box, task.title);
    \\    return item;
    \\  }));
    \\  at("count").textContent = tasks.length + " tasks, " + tasks.filter((task) => task.isDone).length + " done";
    \\};
    \\at("add").onsubmit = (event) => {
    \\  event.preventDefault();
    \\  tasks.push({ title: at("task").value, isDone: false });
    \\  at("task").value = "";
    \\  show();
    \\};
    \\at("only").oninput = show;
;

test "a spec is JSON and has all its tests" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, try loupeSpec(arena, "http://127.0.0.1:1", 3), .{});
    const tests = value.object.get("tests").?.array.items;
    try std.testing.expectEqual(tests_per_suite, tests.len);
    try std.testing.expectEqualStrings("board 3-5", tests[4].object.get("name").?.string);
    try std.testing.expectEqual(11, tests[0].object.get("steps").?.array.items.len);
    try expectIn(try playwrightSpec(arena, "http://127.0.0.1:1", 3), "for (const title of ['alpha', 'beta', 'gamma']) {");
}

test "each step is about something that the last page has" {
    for (workloads) |workload| {
        var body: []const u8 = "";
        for (workload.steps) |step| switch (step) {
            .open => |path| body = for (files) |file| {
                if (std.mem.eql(u8, file.path, path[1..])) break file.body;
            } else return error.NoSuchPage,
            .see => |text| if (std.mem.find(u8, text, ",") == null) try expectIn(body, text),
            .click => |css| try expectId(body, css[1..]),
            .fill, .type, .read => |pair| try expectId(body, pair[0][1..]),
            .wait, .arrived => {},
        };
    }
    // One call types all of it.
    try std.testing.expect(note.len <= 64);
}

fn expectId(body: []const u8, id: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const last = std.mem.find(u8, body, try std.mem.print(&buffer, " id={s}>", .{id}));
    if (last == null) try expectIn(body, try std.mem.print(&buffer, " id={s} ", .{id}));
}

fn expectIn(body: []const u8, text: []const u8) !void {
    errdefer std.debug.print("there is no {s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, body, text) != null);
}
