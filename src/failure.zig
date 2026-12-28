//! Pictures of a page after something went wrong on it, with a frame around the elements
//! that were meant and a label that says why. Nothing is put into the page for that.
//!
//!     button.click(.{}) catch |err| {
//!         if (failure.screenshot(page, .{ .locator = button })) |png| {
//!             defer page.gpa.free(png);
//!             // Keep it somewhere.
//!         } else |_| {}
//!         return err;
//!     };

const std = @import("std");
const Allocator = std.mem.Allocator;
const locators = @import("locator.zig");
const Color = @import("png.zig").Color;
const Page = @import("page.zig").Page;
const Picture = @import("png.zig").Picture;
const earlier = @import("websocket.zig").earlier;
const isOver = @import("websocket.zig").isOver;
const milliseconds = @import("websocket.zig").milliseconds;

pub const TIMEOUT_MS: u32 = 5_000;
/// Longest reason in the label.
const MAX_LINES: usize = 3;
/// Fewer letters than this in a line are not worth large ones.
const MIN_COLUMNS: i64 = 24;
const red: Color = .{ 0xd0, 0x00, 0x3c };
const white: Color = @splat(0xff);

pub const Options = struct {
    /// Whose elements get a frame: all that match if it takes only one. Those that are not
    /// there, or outside of what the page shows now, get none.
    locator: ?locators.Locator = null,
    /// Null takes `Page.problem`.
    reason: ?[]const u8 = null,
    /// For all that is asked of the browser. A callback of a `Router` may take longer.
    timeout_ms: u32 = TIMEOUT_MS,
};

/// A PNG file of what the page shows now, which the caller frees with the allocator of the
/// page. It never waits for the elements. `Page.problem` stays as it is, also when this fails,
/// unless that is with `error.EventsLost` or `error.RouteFailed`. These are told once, and
/// whoever gets them has to know what they are about.
pub fn screenshot(page: *Page, options: Options) ![]u8 {
    const gpa = page.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = page.session;
    // Whoever asks for a picture still has to tell the error itself.
    const problem, const code = .{ try session.connection.gpa.dupe(u8, session.problem), session.problem_code };
    const taken = takePicture(page, arena, options, problem);
    const has_news = if (taken) |_| false else |err| err == error.EventsLost or err == error.RouteFailed;
    if (has_news) session.connection.gpa.free(problem) else {
        session.connection.gpa.free(session.problem);
        session.problem, session.problem_code = .{ problem, code };
    }
    return taken;
}

fn takePicture(page: *Page, arena: Allocator, options: Options, problem: []const u8) ![]u8 {
    const gpa = page.gpa;
    // It may be the problem of the page, which does not last until the end.
    const reason = try arena.dupe(u8, options.reason orelse problem);
    const own_limit, const own_cutoff = .{ page.timeout_ms, page.cutoff };
    defer {
        page.timeout_ms = own_limit;
        page.cutoff = own_cutoff;
    }
    const deadline = milliseconds(page.io, options.timeout_ms);

    // The picture counts more than the frames, so that these get less than half of the time.
    page.timeout_ms = @max(1, options.timeout_ms / 8);
    page.cutoff = earlier(page.io, own_cutoff, milliseconds(page.io, options.timeout_ms / 2));
    const found: ?locators.Reply = if (options.locator) |locator| locator.findBoxes(arena) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.PageCrashed, error.PageClosed, error.ConnectionClosed, error.EventsLost, error.RouteFailed => return err,
        else => null,
    } else null;
    const left = deadline.toDurationFromNow(page.io).?.raw.toMilliseconds();
    if (left <= 0) return error.Timeout;
    page.timeout_ms = @intCast(left);
    page.cutoff = own_cutoff;
    const png = try page.screenshotPng();
    errdefer gpa.free(png);

    // A picture without anything on it is better than none.
    var picture = try Picture.read(gpa, png) orelse return png;
    defer picture.deinit(gpa);
    annotate(&picture, if (found) |reply| reply.boxes else &.{}, if (found) |reply| reply.width else 0, reason);
    const out = try picture.write(gpa);
    gpa.free(png);
    return out;
}

/// Draws on a picture of a view that is `width` CSS pixels wide, or 0 when that is not
/// known. Each box has its left, top, width and height in these.
fn annotate(picture: *Picture, boxes: []const [4]f64, width: f64, reason: []const u8) void {
    const scale = if (width > 0) @as(f64, @floatFromInt(picture.width)) / width else 1;
    const line = @max(2, toPixel(@round(2 * scale)));
    var first: ?Area = null;
    for (boxes) |box| {
        const inner: Area = .{
            .left = toPixel(@floor(box[0] * scale)),
            .top = toPixel(@floor(box[1] * scale)),
            .right = toPixel(@ceil((box[0] + box[2]) * scale)),
            .bottom = toPixel(@ceil((box[1] + box[3]) * scale)),
        };
        if (inner.within(picture).isEmpty()) continue;
        // Around the element, but for the sides where the picture ends.
        const own = (Area{ .left = inner.left - line, .top = inner.top - line, .right = inner.right + line, .bottom = inner.bottom + line }).within(picture);
        picture.fill(own.left, own.top, own.right, own.top + line, red);
        picture.fill(own.left, own.bottom - line, own.right, own.bottom, red);
        picture.fill(own.left, own.top, own.left + line, own.bottom, red);
        picture.fill(own.right - line, own.top, own.right, own.bottom, red);
        if (first == null) first = own;
    }
    drawLabel(picture, first, line, reason);
}

const Area = struct {
    left: i64,
    top: i64,
    right: i64,
    bottom: i64,

    fn within(self: Area, picture: *const Picture) Area {
        return .{ .left = @max(self.left, 0), .top = @max(self.top, 0), .right = @min(self.right, picture.width), .bottom = @min(self.bottom, picture.height) };
    }

    fn isEmpty(self: Area) bool {
        return self.left >= self.right or self.top >= self.bottom;
    }
};

/// Pages can put elements anywhere, even where numbers end.
fn toPixel(value: f64) i64 {
    return @trunc(std.math.clamp(value, -1e9, 1e9));
}

/// Above the first frame, or below it, or else over it. Without one, in the corner.
fn drawLabel(picture: *Picture, frame: ?Area, padding: i64, reason: []const u8) void {
    // How large each dot of a letter is.
    var dot = padding;
    while (dot > 1 and @divFloor(picture.width - 2 * padding, dot * letter_width) < MIN_COLUMNS) dot -= 1;
    const columns: usize = @intCast(@max(1, @divFloor(picture.width - 2 * padding, dot * letter_width)));
    const rows: usize = @intCast(std.math.clamp(@divFloor(picture.height - 2 * padding, dot * letter_height), 1, MAX_LINES));
    var buffer: [4096]u8 = undefined;
    const text = shorten(&buffer, reason, columns * rows);
    if (text.len == 0) return;
    const lines = std.math.divCeil(usize, text.len, columns) catch unreachable;
    const width = 2 * padding + dot * letter_width * @as(i64, @intCast(@min(text.len, columns)));
    const height = 2 * padding + dot * letter_height * @as(i64, @intCast(lines));

    const left: i64 = if (frame) |own| @max(0, @min(own.left, picture.width - width)) else 0;
    const top: i64 = if (frame) |own| (if (own.top >= height) own.top - height else if (own.bottom + height <= picture.height) own.bottom else 0) else 0;
    picture.fill(left, top, left + width, top + height, red);
    for (text, 0..) |letter, index| {
        const x = left + padding + dot * letter_width * @as(i64, @intCast(index % columns));
        const y = top + padding + dot * letter_height * @as(i64, @intCast(index / columns));
        for (glyphs[letter - ' '], 0..) |row, down| for (0..5) |across| {
            if (row & @as(u5, 1) << @intCast(4 - across) == 0) continue;
            const dot_x, const dot_y = .{ x + dot * @as(i64, @intCast(across)), y + dot * @as(i64, @intCast(down)) };
            picture.fill(dot_x, dot_y, dot_x + dot, dot_y + dot, white);
        };
    }
}

/// `text` in letters that there are, in one line. The end is `...` when there is more than
/// `max` of it.
fn shorten(buffer: []u8, text: []const u8, max: usize) []const u8 {
    const room = @min(buffer.len, max);
    var len: usize = 0;
    var rest = text;
    const has_more = while (rest.len > 0) {
        const size = @min(rest.len, std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
        const letter: u8 = if (size > 1 or rest[0] >= 0x7f) '?' else if (rest[0] <= ' ') ' ' else rest[0];
        rest = rest[size..];
        if (letter == ' ' and (len == 0 or buffer[len - 1] == ' ')) continue;
        if (len == room) break true;
        buffer[len] = letter;
        len += 1;
    } else false;
    if (has_more) @memset(buffer[len - @min(len, 3) .. len], '.');
    return std.mem.trimEnd(u8, buffer[0..len], " ");
}

/// With the space to the next one.
const letter_width = 6;
const letter_height = 9;

/// Rows of the letters from the space on, with the leftmost dot as the highest bit.
const glyphs: [95][7]u5 = glyphs: {
    @setEvalBranchQuota(100_000);
    var out: [95][7]u5 = @splat(@splat(0));
    var lines = std.mem.splitScalar(u8, drawn, '\n');
    var place: usize = 0;
    while (lines.next()) |line| : (place += 1) {
        var index: usize = 0;
        while (6 * index < line.len) : (index += 1) {
            for (line[6 * index ..][0..5]) |char| {
                const row = &out[1 + 16 * (place / 8) + index][place % 8];
                row.* = row.* << 1 | @intFromBool(char == '#');
            }
        }
    }
    break :glyphs out;
};

/// From `!` to `~`.
const drawn =
    \\..#.. .#.#. .#.#. ..#.. ##..# .##.. ..#.. ...#. .#... ..... ..... ..... ..... ..... ....# .###.
    \\..#.. .#.#. .#.#. .#### ##..# #..#. ..#.. ..#.. ..#.. ..#.. ..#.. ..... ..... ..... ....# #...#
    \\..#.. .#.#. ##### #.#.. ...#. #.#.. ..#.. .#... ...#. #.#.# ..#.. ..... ..... ..... ...#. #..##
    \\..#.. ..... .#.#. .###. ..#.. .#... ..... .#... ...#. .###. ##### ..... ##### ..... ..#.. #.#.#
    \\..#.. ..... ##### ..#.# .#... #.#.# ..... .#... ...#. #.#.# ..#.. .##.. ..... ..... .#... ##..#
    \\..... ..... .#.#. ####. #..## #..#. ..... ..#.. ..#.. ..#.. ..#.. ..#.. ..... .##.. #.... #...#
    \\..#.. ..... .#.#. ..#.. #..## .##.# ..... ...#. .#... ..... ..... .#... ..... .##.. #.... .###.
    \\
    \\..#.. .###. .###. ...#. ##### ..##. ##### .###. .###. ..... ..... ....# ..... #.... .###. .###.
    \\.##.. #...# #...# ..##. #.... .#... ....# #...# #...# .##.. .##.. ...#. ..... .#... #...# #...#
    \\..#.. ....# ....# .#.#. ####. #.... ...#. #...# #...# .##.. .##.. ..#.. ##### ..#.. ....# #.###
    \\..#.. ...#. ..##. #..#. ....# ####. ..#.. .###. .#### ..... ..... .#... ..... ...#. ...#. #.#.#
    \\..#.. ..#.. ....# ##### ....# #...# ..#.. #...# ....# .##.. .##.. ..#.. ##### ..#.. ..#.. #.###
    \\..#.. .#... #...# ...#. #...# #...# .#... #...# ...#. .##.. ..#.. ...#. ..... .#... ..... #....
    \\.###. ##### .###. ...#. .###. .###. .#... .###. .##.. ..... .#... ....# ..... #.... ..#.. .####
    \\
    \\.###. ####. .###. ####. ##### ##### .###. #...# .###. ..### #...# #.... #...# #...# .###. ####.
    \\#...# #...# #...# #...# #.... #.... #...# #...# ..#.. ...#. #..#. #.... ##.## ##..# #...# #...#
    \\#...# #...# #.... #...# #.... #.... #.... #...# ..#.. ...#. #.#.. #.... #.#.# ##..# #...# #...#
    \\##### ####. #.... #...# ####. ####. #.### ##### ..#.. ...#. ##... #.... #.#.# #.#.# #...# ####.
    \\#...# #...# #.... #...# #.... #.... #...# #...# ..#.. ...#. #.#.. #.... #...# #..## #...# #....
    \\#...# #...# #...# #...# #.... #.... #...# #...# ..#.. #..#. #..#. #.... #...# #..## #...# #....
    \\#...# ####. .###. ####. ##### #.... .#### #...# .###. .##.. #...# ##### #...# #...# .###. #....
    \\
    \\.###. ####. .#### ##### #...# #...# #...# #...# #...# ##### .###. #.... .###. ..#.. ..... .#...
    \\#...# #...# #.... ..#.. #...# #...# #...# #...# #...# ....# .#... #.... ...#. .#.#. ..... ..#..
    \\#...# #...# #.... ..#.. #...# #...# #...# .#.#. .#.#. ...#. .#... .#... ...#. #...# ..... ...#.
    \\#...# ####. .###. ..#.. #...# #...# #.#.# ..#.. ..#.. ..#.. .#... ..#.. ...#. ..... ..... .....
    \\#.#.# #.#.. ....# ..#.. #...# .#.#. #.#.# .#.#. ..#.. .#... .#... ...#. ...#. ..... ..... .....
    \\#..#. #..#. ....# ..#.. #...# .#.#. ##.## #...# ..#.. #.... .#... ....# ...#. ..... ..... .....
    \\.##.# #...# ####. ..#.. .###. ..#.. #...# #...# ..#.. ##### .###. ....# .###. ..... ##### .....
    \\
    \\..... #.... ..... ....# ..... ..##. ..... #.... ..#.. ...#. #.... .##.. ..... ..... ..... .....
    \\..... #.... ..... ....# ..... .#..# .#### #.... ..... ..... #.... ..#.. ..... ..... ..... ####.
    \\.###. ####. .#### .#### .###. .#... #...# ####. .##.. ..##. #..#. ..#.. ##.#. ####. .###. #...#
    \\....# #...# #.... #...# #...# ###.. #...# #...# ..#.. ...#. #.#.. ..#.. #.#.# #...# #...# #...#
    \\.#### #...# #.... #...# ##### .#... .#### #...# ..#.. ...#. ##... ..#.. #.#.# #...# #...# ####.
    \\#...# #...# #.... #...# #.... .#... ....# #...# ..#.. #..#. #.#.. ..#.. #.#.# #...# #...# #....
    \\.#### ####. .#### .#### .###. .#... .###. #...# .###. .##.. #..#. .###. #.#.# #...# .###. #....
    \\
    \\..... ..... ..... .#... ..... ..... ..... ..... ..... ..... ...## ..#.. ##... .....
    \\.#### ..... ..... .#... ..... ..... ..... ..... #...# ..... ..#.. ..#.. ..#.. .....
    \\#...# #.##. .#### ###.. #...# #...# #...# #...# #...# ##### ..#.. ..#.. ..#.. .#...
    \\#...# ##..# #.... .#... #...# #...# #...# .#.#. #...# ...#. .#... ..#.. ...#. #.#.#
    \\.#### #.... .###. .#... #...# #...# #.#.# ..#.. .#### ..#.. ..#.. ..#.. ..#.. ...#.
    \\....# #.... ....# .#..# #..## .#.#. #.#.# .#.#. ....# .#... ..#.. ..#.. ..#.. .....
    \\....# #.... ####. ..##. .##.# ..#.. .#.#. #...# .###. ##### ...## ..#.. ##... .....
;

const testing = std.testing;

fn blank(width: u32, height: u32) !Picture {
    const picture: Picture = .{ .width = width, .height = height, .pixels = try testing.allocator.alloc(u8, 3 * width * height) };
    @memset(picture.pixels, 0xee);
    return picture;
}

/// The smallest area with everything in it that is red.
fn findRed(picture: *const Picture) ?Area {
    var out: ?Area = null;
    for (0..picture.height) |y| for (0..picture.width) |x| if (std.mem.eql(u8, &picture.at(x, y), &red)) {
        const own: Area = .{ .left = @intCast(x), .top = @intCast(y), .right = @intCast(x + 1), .bottom = @intCast(y + 1) };
        out = if (out) |all| .{ .left = @min(all.left, own.left), .top = @min(all.top, own.top), .right = @max(all.right, own.right), .bottom = @max(all.bottom, own.bottom) } else own;
    };
    return out;
}

test "a frame stands around its element, as far as the picture goes" {
    const none = [3]u8{ 0xee, 0xee, 0xee };
    for ([_]struct { [4]f64, f64, ?Area }{
        .{ .{ 20, 30, 40, 10 }, 100, .{ .left = 18, .top = 28, .right = 62, .bottom = 42 } },
        // Two device pixels for each, and one and a half.
        .{ .{ 10, 15, 20, 5 }, 50, .{ .left = 16, .top = 26, .right = 64, .bottom = 44 } },
        .{ .{ 20.5, 30, 10, 10 }, 100.0 / 1.5, .{ .left = 27, .top = 42, .right = 49, .bottom = 63 } },
        // Partly outside, and larger than all of it.
        .{ .{ -20, 70, 40, 100 }, 100, .{ .left = 0, .top = 68, .right = 22, .bottom = 80 } },
        .{ .{ -1e300, -50, 1e301, 1000 }, 100, .{ .left = 0, .top = 0, .right = 100, .bottom = 80 } },
        // Nothing of it can be seen.
        .{ .{ 100, 0, 10, 10 }, 100, null },
        .{ .{ -10, 0, 10, 10 }, 100, null },
        .{ .{ 20, 20, 0, 10 }, 100, null },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case[0]});
        var picture = try blank(100, 80);
        defer picture.deinit(testing.allocator);
        annotate(&picture, &.{case[0]}, case[1], "");
        try testing.expectEqualDeep(case[2], findRed(&picture));
        const own = case[2] orelse continue;
        // All four sides, and nothing in the middle.
        for ([_][2]i64{ .{ own.left, own.bottom - 1 }, .{ own.right - 1, own.top }, .{ own.right - 1, own.bottom - 1 } }) |corner| try testing.expectEqual(red, picture.at(@intCast(corner[0]), @intCast(corner[1])));
        try testing.expectEqual(none, picture.at(@intCast(@divFloor(own.left + own.right, 2)), @intCast(@divFloor(own.top + own.bottom, 2))));
    }
}

test "a label has room for its reason, or for the start of it" {
    // Next to the frame, which is where it can be read.
    for ([_]struct { [4]f64, i64, i64 }{
        .{ .{ 50, 50, 20, 20 }, 48, 26 },
        .{ .{ 50, 5, 20, 20 }, 48, 27 },
        .{ .{ 380, 50, 20, 20 }, 400 - 4 - 12 * 5, 26 },
        .{ .{ 0, 0, 400, 100 }, 0, 0 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case[0]});
        var picture = try blank(400, 100);
        defer picture.deinit(testing.allocator);
        // Its dots are 2 pixels wide, and the first letter has all of them on the left.
        annotate(&picture, &.{case[0]}, 400, "Hello");
        const x: usize, const y: usize = .{ @intCast(case[1] + 2), @intCast(case[2] + 2) };
        for (0..14) |down| for (0..2) |across| try testing.expectEqual(white, picture.at(x + across, y + down));
        try testing.expectEqual(red, picture.at(x + 2, y));
        try testing.expectEqual(red, picture.at(x - 1, y - 1));
    }
    // However small the picture is, nothing is drawn outside of it.
    for ([_][2]u32{ .{ 1, 1 }, .{ 3, 200 }, .{ 200, 3 }, .{ 30, 30 }, .{ 200, 100 }, .{ 2000, 1000 } }) |size| {
        errdefer std.debug.print("{any}\n", .{size});
        var picture = try blank(size[0], size[1]);
        defer picture.deinit(testing.allocator);
        annotate(&picture, &.{.{ 5, 5, 10, 10 }}, @floatFromInt(size[0]), &@as([5000]u8, @splat('x')));
        try testing.expect(findRed(&picture) != null);
    }
    var picture = try blank(200, 100);
    defer picture.deinit(testing.allocator);
    annotate(&picture, &.{}, 0, &@as([5000]u8, @splat('x')));
    // Three lines with letters of one dot, as there is no room for 24 larger ones.
    try testing.expectEqualDeep(Area{ .left = 0, .top = 0, .right = 4 + 6 * 32, .bottom = 4 + 9 * 3 }, findRed(&picture));
}

test "a reason is one line of letters that there are" {
    var buffer: [16]u8 = undefined;
    for ([_][2][]const u8{
        .{ "plain", "plain" },
        .{ " a\n\t b \x00", "a b" },
        .{ "\u{e9}t\u{1f600}\xff\x7f\xc3", "?t????" },
        .{ "twelve chars", "twelve chars" },
        .{ "twelve chars!", "twelve ch..." },
        .{ "", "" },
    }) |case| try testing.expectEqualStrings(case[1], shorten(&buffer, case[0], 12));
    try testing.expectEqualStrings(".", shorten(&buffer, "ab", 1));
    try testing.expectEqualStrings("aaaaaaaaaaaaa...", shorten(&buffer, "aaaaaaaaaaaaaaaaaaaa", 100));
}

test "all letters are drawn, and each in its own way" {
    for (glyphs, 0..) |glyph, index| {
        errdefer std.debug.print("{c}\n", .{@as(u8, @intCast(' ' + index))});
        for (glyphs[0..index]) |other| try testing.expect(!std.mem.eql(u5, &glyph, &other));
    }
    try testing.expectEqualSlices(u5, &.{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 }, &glyphs['A' - ' ']);
    try testing.expectEqualSlices(u5, &.{ 0, 0, 0b01000, 0b10101, 0b00010, 0, 0 }, &glyphs['~' - ' ']);
}
