//! Pictures of 8 bits for each color, read from the PNG files that browsers make and
//! written to new ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

/// Largest picture that is read, which takes three times as many bytes. One of 3840 x 2160
/// with two device pixels for each has a little less.
pub const MAX_PIXELS: usize = 40_000_000;

const signature = "\x89PNG\r\n\x1a\n";

pub const Color = [3]u8;

pub const Picture = struct {
    width: u32,
    height: u32,
    /// Red, green and blue of each pixel, row by row.
    pixels: []u8,

    pub fn deinit(self: *Picture, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }

    pub const Size = struct { width: u32, height: u32 };

    /// What the file says, or null when that is not even the start of one.
    pub fn readSize(bytes: []const u8) ?Size {
        var rest = std.mem.cutPrefix(u8, bytes, signature) orelse return null;
        const head = nextChunk(&rest) orelse return null;
        if (!std.mem.eql(u8, &head.kind, "IHDR") or head.data.len != 13) return null;
        return .{ .width = std.mem.readInt(u32, head.data[0..4], .big), .height = std.mem.readInt(u32, head.data[4..8], .big) };
    }

    /// Null for a file with anything wrong in it, or of another kind than browsers make,
    /// or with more than `MAX_PIXELS`. How opaque a pixel is does not matter.
    pub fn read(gpa: Allocator, bytes: []const u8) Allocator.Error!?Picture {
        const size = readSize(bytes) orelse return null;
        const count = std.math.mul(usize, size.width, size.height) catch return null;
        if (count == 0 or count > MAX_PIXELS) return null;
        var rest = bytes[signature.len..];
        const head = nextChunk(&rest).?.data;
        // One value for each of red, green and blue, and maybe one more for alpha.
        const channels: usize = switch (head[9]) {
            2 => 3,
            6 => 4,
            else => return null,
        };
        // The only ways to pack and to filter that there are, and not interlaced.
        if (head[8] != 8 or !std.mem.eql(u8, head[10..13], &.{ 0, 0, 0 })) return null;
        const packed_rows = try joinData(gpa, rest) orelse return null;
        defer gpa.free(packed_rows);

        // What comes after the rows is their checksum.
        if (packed_rows.len < 6 or std.mem.readInt(u16, packed_rows[0..2], .big) % 31 != 0) return null;
        const pixels = try gpa.alloc(u8, 3 * count);
        var is_whole = false;
        defer if (!is_whole) gpa.free(pixels);
        // The row before, and this one after the byte that says how it is filtered.
        const rows = try gpa.alloc(u8, 2 * (1 + channels * size.width));
        defer gpa.free(rows);
        @memset(rows, 0);
        var above, var row = .{ rows[0 .. rows.len / 2], rows[rows.len / 2 ..] };
        var input: Io.Reader = .fixed(packed_rows);
        var window: [flate.max_window_len]u8 = undefined;
        var inflate: flate.Decompress = .init(&input, .zlib, &window);
        var sum: std.hash.Adler32 = .{};
        for (0..size.height) |y| {
            inflate.reader.readSliceAll(row) catch return null;
            sum.update(row);
            if (row[0] > 4) return null;
            unfilter(row[0], channels, above[1..], row[1..]);
            const out = pixels[3 * size.width * y ..][0 .. 3 * size.width];
            for (0..size.width) |x| out[3 * x ..][0..3].* = row[1 + channels * x ..][0..3].*;
            std.mem.swap([]u8, &above, &row);
        }
        if (inflate.reader.takeByte()) |_| return null else |err| if (err != error.EndOfStream) return null;
        if (input.bufferedLen() > 0 or sum.adler != std.mem.readInt(u32, packed_rows[packed_rows.len - 4 ..][0..4], .big)) return null;
        is_whole = true;
        return .{ .width = size.width, .height = size.height, .pixels = pixels };
    }

    /// A PNG file, which the caller frees. Rather soon than small.
    pub fn write(self: *const Picture, gpa: Allocator) Allocator.Error![]u8 {
        return self.writeFile(gpa) catch return error.OutOfMemory; // The only thing that can fail.
    }

    fn writeFile(self: *const Picture, gpa: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
        defer out.deinit();
        try out.writer.writeAll(signature);
        var head: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 2, 0, 0, 0 };
        std.mem.writeInt(u32, head[0..4], self.width, .big);
        std.mem.writeInt(u32, head[4..8], self.height, .big);
        var place = try startChunk(&out, "IHDR");
        try out.writer.writeAll(&head);
        try endChunk(&out, place);

        place = try startChunk(&out, "IDAT");
        const window = try gpa.alloc(u8, 2 * flate.max_window_len);
        defer gpa.free(window);
        var deflate: flate.Compress = try .init(&out.writer, window, .zlib, .fastest);
        // Each row as what is different from the one above, which is mostly nothing.
        const len = 3 * @as(usize, self.width);
        const row = try gpa.alloc(u8, 1 + len);
        defer gpa.free(row);
        row[0] = 2;
        for (0..self.height) |y| {
            const own = self.pixels[len * y ..][0..len];
            if (y == 0) @memcpy(row[1..], own) else for (row[1..], own, self.pixels[len * (y - 1) ..][0..len]) |*to, byte, above| to.* = byte -% above;
            try deflate.writer.writeAll(row);
        }
        try deflate.finish();
        try endChunk(&out, place);

        place = try startChunk(&out, "IEND");
        try endChunk(&out, place);
        return out.toOwnedSlice();
    }

    /// Paints from `left` and `top` to right before `right` and `bottom`, as far as that is
    /// in the picture.
    pub fn fill(self: *Picture, left: i64, top: i64, right: i64, bottom: i64, color: Color) void {
        const x0, const x1 = .{ self.clampX(left), self.clampX(right) };
        const y0, const y1 = .{ self.clampY(top), self.clampY(bottom) };
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) self.pixels[3 * (y * self.width + x) ..][0..3].* = color;
        }
    }

    fn clampX(self: *const Picture, x: i64) usize {
        return @intCast(std.math.clamp(x, 0, self.width));
    }

    fn clampY(self: *const Picture, y: i64) usize {
        return @intCast(std.math.clamp(y, 0, self.height));
    }

    pub fn at(self: *const Picture, x: usize, y: usize) Color {
        std.debug.assert(x < self.width and y < self.height);
        return self.pixels[3 * (y * self.width + x) ..][0..3].*;
    }
};

/// The rows of a picture as they are packed. `rest` is all that comes after the first
/// chunk. Null if there is anything wrong with it.
fn joinData(gpa: Allocator, all: []const u8) Allocator.Error!?[]u8 {
    var rest = all;
    // They may be cut into chunks anywhere, but with nothing else in between.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var place: enum { before, within, after } = .before;
    var has_palette = false;
    while (true) {
        const chunk = nextChunk(&rest) orelse return null;
        if (std.mem.eql(u8, &chunk.kind, "IDAT")) {
            if (place == .after) return null;
            place = .within;
            try out.appendSlice(gpa, chunk.data);
            continue;
        }
        if (place == .within) place = .after;
        if (std.mem.eql(u8, &chunk.kind, "IEND")) {
            if (place != .after or chunk.data.len > 0 or rest.len > 0) return null;
            return try out.toOwnedSlice(gpa);
        }
        if (std.mem.eql(u8, &chunk.kind, "PLTE")) {
            // Only a hint here: up to 256 colors, once.
            if (place != .before or has_palette or chunk.data.len == 0 or chunk.data.len > 3 * 256 or chunk.data.len % 3 != 0) return null;
            has_palette = true;
        } else if (std.ascii.isUpper(chunk.kind[0])) return null; // A picture cannot be read without knowing it.
    }
}

/// Undoes one of the five filters, all of which add something that came before.
fn unfilter(kind: u8, channels: usize, above: []const u8, row: []u8) void {
    for (row, above, 0..) |*byte, up, index| {
        const left: u8 = if (index < channels) 0 else row[index - channels];
        const corner: u8 = if (index < channels) 0 else above[index - channels];
        byte.* +%= switch (kind) {
            0 => return,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => closest(left, up, corner),
            else => unreachable,
        };
    }
}

/// The one that is closest to `left + up - corner`, in this order.
fn closest(left: u8, up: u8, corner: u8) u8 {
    const goal = @as(i16, left) + up - corner;
    const to_left, const to_up, const to_corner = .{ @abs(goal - left), @abs(goal - up), @abs(goal - corner) };
    if (to_left <= to_up and to_left <= to_corner) return left;
    return if (to_up <= to_corner) up else corner;
}

const Chunk = struct { kind: [4]u8, data: []const u8 };

/// Takes a chunk off `rest`, or gives null if it is not whole.
fn nextChunk(rest: *[]const u8) ?Chunk {
    const text = rest.*;
    if (text.len < 12) return null;
    const len = std.mem.readInt(u32, text[0..4], .big);
    if (len > text.len - 12) return null;
    // The checksum is about the name and the data.
    if (std.hash.Crc32.hash(text[4..][0 .. 4 + len]) != std.mem.readInt(u32, text[8 + len ..][0..4], .big)) return null;
    const kind = text[4..8].*;
    for (kind) |letter| if (!std.ascii.isAlphabetic(letter)) return null;
    rest.* = text[12 + len ..];
    return .{ .kind = kind, .data = text[8..][0..len] };
}

/// Returns where the chunk starts, for `endChunk`.
fn startChunk(out: *Io.Writer.Allocating, kind: *const [4]u8) !usize {
    const place = out.written().len;
    try out.writer.writeAll(&.{ 0, 0, 0, 0 });
    try out.writer.writeAll(kind);
    return place;
}

fn endChunk(out: *Io.Writer.Allocating, place: usize) !void {
    const chunk = out.written()[place..];
    std.mem.writeInt(u32, chunk[0..4], @intCast(chunk.len - 8), .big);
    try out.writer.writeInt(u32, std.hash.Crc32.hash(chunk[4..]), .big);
}

const testing = std.testing;

/// Writes files, right ones and others. Their data is stored without compression.
const Painter = struct {
    arena: Allocator,

    fn chunk(self: Painter, kind: *const [4]u8, data: []const u8) ![]const u8 {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(data.len), .big);
        const named = try std.mem.concat(self.arena, u8, &.{ kind, data });
        var sum: [4]u8 = undefined;
        std.mem.writeInt(u32, &sum, std.hash.Crc32.hash(named), .big);
        return std.mem.concat(self.arena, u8, &.{ &len, named, &sum });
    }

    fn head(self: Painter, width: u32, height: u32, rest: [5]u8) ![]const u8 {
        var data: [13]u8 = undefined;
        std.mem.writeInt(u32, data[0..4], width, .big);
        std.mem.writeInt(u32, data[4..8], height, .big);
        data[8..].* = rest;
        return self.chunk("IHDR", &data);
    }

    /// `pixels` in one block, with their checksum.
    fn pack(self: Painter, pixels: []const u8) ![]const u8 {
        var sizes: [4]u8 = undefined;
        std.mem.writeInt(u16, sizes[0..2], @intCast(pixels.len), .little);
        std.mem.writeInt(u16, sizes[2..4], ~@as(u16, @intCast(pixels.len)), .little);
        var sum: [4]u8 = undefined;
        std.mem.writeInt(u32, &sum, std.hash.Adler32.hash(pixels), .big);
        return std.mem.concat(self.arena, u8, &.{ "\x78\x01\x01", &sizes, pixels, &sum });
    }

    fn file(self: Painter, chunks: []const []const u8) ![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ "\x89PNG\r\n\x1a\n", try std.mem.concat(self.arena, u8, chunks) });
    }
};

fn expectPixels(expected: []const u8, bytes: []const u8) !void {
    var picture = (try Picture.read(testing.allocator, bytes)).?;
    defer picture.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, expected, picture.pixels);
}

test "a picture is only read when all of it is there" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const painter: Painter = .{ .arena = arena };
    const plain = [5]u8{ 8, 2, 0, 0, 0 };
    const head = try painter.head(1, 2, plain);
    const pixels = "\x02\x0a\x6c\xf0" ++ "\x04\x01\x02\x03";
    const data = try painter.pack(pixels);
    const all = try painter.chunk("IDAT", data);
    const end = try painter.chunk("IEND", "");
    const text = try painter.chunk("tEXt", "ab");
    // The second row adds to the first.
    const expected = "\x0a\x6c\xf0" ++ "\x0b\x6e\xf3";

    const good = try painter.file(&.{ head, text, try painter.chunk("PLTE", "abc"), all, text, end });
    try expectPixels(expected, good);
    const cut = try painter.file(&.{ head, try painter.chunk("IDAT", data[0..1]), try painter.chunk("IDAT", ""), try painter.chunk("IDAT", data[1..9]), try painter.chunk("IDAT", data[9..]), end });
    try expectPixels(expected, cut);
    const clear = try painter.file(&.{ try painter.head(1, 1, .{ 8, 6, 0, 0, 0 }), try painter.chunk("IDAT", try painter.pack("\x00\x0a\x6c\xf0\xff")), end });
    try expectPixels(expected[0..3], clear);
    // No memory is taken for what cannot be there.
    for ([_][2]u32{ .{ std.math.maxInt(u32), std.math.maxInt(u32) }, .{ MAX_PIXELS + 1, 1 }, .{ 0, 2 } }) |size| {
        const wrong = try painter.file(&.{ try painter.head(size[0], size[1], plain), all, end });
        try testing.expectEqual(null, try Picture.read(testing.failing_allocator, wrong));
        try testing.expectEqualDeep(Picture.Size{ .width = size[0], .height = size[1] }, Picture.readSize(wrong).?);
    }

    // Every byte counts, and so does every one that is missing.
    for (0..good.len) |len| {
        errdefer std.debug.print("the first {d} bytes\n", .{len});
        try testing.expectEqual(null, try Picture.read(gpa, good[0..len]));
        const changed = try arena.dupe(u8, good);
        changed[len] ^= 1;
        try testing.expectEqual(null, try Picture.read(gpa, changed));
    }
    const wrong_sum = try arena.dupe(u8, data);
    wrong_sum[wrong_sum.len - 1] ^= 1;
    for ([_][]const []const u8{
        &.{ head, all, end, text },
        &.{ head, all },
        &.{ head, end },
        &.{ all, head, end },
        &.{ head, head, all, end },
        &.{ head, try painter.chunk("IDAT", data[0..9]), text, try painter.chunk("IDAT", data[9..]), end },
        &.{ head, all, try painter.chunk("PLTE", "abc"), end },
        &.{ head, try painter.chunk("PLTE", "abc"), try painter.chunk("PLTE", "abc"), all, end },
        &.{ head, try painter.chunk("PLTE", ""), all, end },
        &.{ head, try painter.chunk("PLTE", "ab"), all, end },
        &.{ head, try painter.chunk("PLTE", &@as([3 * 257]u8, @splat(0))), all, end },
        &.{ head, try painter.chunk("ABCD", ""), all, end },
        &.{ head, all, try painter.chunk("IEND", "a") },
        &.{ try painter.head(1, 2, .{ 16, 2, 0, 0, 0 }), all, end },
        &.{ try painter.head(1, 2, .{ 8, 3, 0, 0, 0 }), all, end },
        &.{ try painter.head(1, 2, .{ 8, 2, 0, 0, 1 }), all, end },
        // Too few rows, too many, half of one, and a filter that there is not.
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels[0..4])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels ++ pixels[0..4])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack(pixels[0..6])), end },
        &.{ head, try painter.chunk("IDAT", try painter.pack("\x02abc\x05abc")), end },
        &.{ head, try painter.chunk("IDAT", data[0..1]), end },
        &.{ head, try painter.chunk("IDAT", data[0 .. data.len - 1]), end },
        &.{ head, try painter.chunk("IDAT", wrong_sum), end },
        &.{ head, all, try painter.chunk("IDAT", "more"), end },
    }, 0..) |chunks, index| {
        errdefer std.debug.print("number {d}\n", .{index});
        try testing.expectEqual(null, try Picture.read(gpa, try painter.file(chunks)));
    }
}

test "each filter adds what came before" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const painter: Painter = .{ .arena = arena_state.allocator() };
    // Three pixels in each row, with an alpha that is left out.
    const rows = "\x00" ++ "\x0a\x14\x1e\xff" ++ "\x28\x32\x3c\xff" ++ "\xc8\xd2\xdc\xff" ++
        "\x01" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++ "\xff\xff\xff\xff" ++
        "\x03" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++
        "\x04" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++
        "\x02" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01" ++ "\x01\x01\x01\x01";
    const file = try painter.file(&.{ try painter.head(3, 5, .{ 8, 6, 0, 0, 0 }), try painter.chunk("IDAT", try painter.pack(rows)), try painter.chunk("IEND", "") });
    try expectPixels(&.{
        10, 20, 30, 40, 50, 60, 200, 210, 220,
        1,  1,  1,  2,  2,  2,  1,   1,   1,
        1,  1,  1,  2,  2,  2,  2,   2,   2,
        2,  2,  2,  3,  3,  3,  4,   4,   4,
        3,  3,  3,  4,  4,  4,  5,   5,   5,
    }, file);
}

test "what is written can be read again" {
    const gpa = testing.allocator;
    for ([_]Picture.Size{ .{ .width = 1, .height = 1 }, .{ .width = 7, .height = 3 }, .{ .width = 640, .height = 480 } }) |size| {
        var picture: Picture = .{ .width = size.width, .height = size.height, .pixels = try gpa.alloc(u8, 3 * size.width * size.height) };
        defer picture.deinit(gpa);
        var random: std.Random.DefaultPrng = .init(1);
        random.random().bytes(picture.pixels);
        picture.fill(-5, -5, 3, 2, .{ 1, 2, 3 });
        picture.fill(size.width - 1, size.height - 1, std.math.maxInt(i64), std.math.maxInt(i64), .{ 4, 5, 6 });
        const bytes = try picture.write(gpa);
        defer gpa.free(bytes);
        try expectPixels(picture.pixels, bytes);
        try testing.expectEqual(Color{ 4, 5, 6 }, picture.at(size.width - 1, size.height - 1));
        if (size.width > 1) try testing.expectEqual(Color{ 1, 2, 3 }, picture.at(0, 0));
    }
}

test "without memory no picture is lost on the way" {
    const Task = struct {
        fn run(gpa: Allocator, pixels: []const u8) !void {
            const own: Picture = .{ .width = 2, .height = 2, .pixels = @constCast(pixels) };
            const bytes = try own.write(gpa);
            defer gpa.free(bytes);
            var again = (try Picture.read(gpa, bytes)).?;
            again.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Task.run, .{"abcdefghijkl"});
}
