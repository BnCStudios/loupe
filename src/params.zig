//! Turns the JSON of a request into a Zig value, and is strict about it.
//!
//! `std.json` takes numbers in quotes and arrays of bytes for text, and does not
//! say where it stopped. A client in another language needs to know.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Deepest nesting of a request. The JSON writer of `std` has a limit as well.
pub const MAX_DEPTH: usize = 128;

pub const Decoder = struct {
    /// Holds the result, which also points into the JSON value.
    arena: Allocator,
    /// Where in the value it is.
    path: std.ArrayList(u8) = .empty,
    /// Says what is wrong after `error.InvalidParams`.
    problem: []const u8 = "",

    pub const Error = error{InvalidParams} || Allocator.Error;

    pub fn fail(self: *Decoder, comptime format: []const u8, args: anytype) Error {
        self.problem = try std.fmt.allocPrint(self.arena, "{s}: " ++ format, .{self.path.items} ++ args);
        return error.InvalidParams;
    }

    /// A struct takes an object with no other names than its fields, an enum the
    /// name of a tag, and a union an object with one tag. `Value` takes anything.
    pub fn decode(self: *Decoder, comptime T: type, value: Value) Error!T {
        if (T == Value) return value;
        switch (@typeInfo(T)) {
            .bool => return if (value == .bool) value.bool else self.fail("expected a boolean", .{}),
            .int => {
                const text = numberText(value) orelse switch (value) {
                    .integer => |own| return std.math.cast(T, own) orelse self.fail("the number does not fit", .{}),
                    else => return self.fail("expected a whole number", .{}),
                };
                return std.fmt.parseInt(T, text, 10) catch |err| switch (err) {
                    error.Overflow => self.fail("{s} does not fit", .{short(text)}),
                    error.InvalidCharacter => self.fail("expected a whole number, not {s}", .{short(text)}),
                };
            },
            .float => {
                const number: T = switch (value) {
                    .integer => |own| @floatFromInt(own),
                    .float => |own| @floatCast(own),
                    .number_string => |text| std.fmt.parseFloat(T, text) catch return self.fail("expected a number", .{}),
                    else => return self.fail("expected a number", .{}),
                };
                return if (std.math.isFinite(number)) number else self.fail("the number is too large", .{});
            },
            .optional => |info| return if (value == .null) null else try self.decode(info.child, value),
            .@"enum" => {
                if (value == .string) if (std.meta.stringToEnum(T, value.string)) |tag| return tag;
                return self.fail("expected one of {s}", .{comptime names(@typeInfo(T).@"enum".field_names)});
            },
            .@"struct" => return self.decodeStruct(T, value),
            .@"union" => |info| {
                if (value != .object or value.object.count() != 1) return self.fail("expected an object with one of {s}", .{comptime names(info.field_names)});
                const name = value.object.keys()[0];
                const len = self.path.items.len;
                try self.path.print(self.arena, ".{s}", .{short(name)});
                inline for (info.field_names, info.field_types) |own, Payload| if (std.mem.eql(u8, own, name)) {
                    const payload = try self.decode(Payload, value.object.values()[0]);
                    self.path.shrinkRetainingCapacity(len);
                    return @unionInit(T, own, payload);
                };
                return self.fail("unknown, expected one of {s}", .{comptime names(info.field_names)});
            },
            .pointer => |info| {
                comptime std.debug.assert(info.size == .slice);
                if (info.child == u8) return if (value == .string) value.string else self.fail("expected a string", .{});
                if (value != .array) return self.fail("expected an array", .{});
                const out = try self.arena.alloc(info.child, value.array.items.len);
                for (out, value.array.items, 0..) |*own, item, index| {
                    const len = self.path.items.len;
                    try self.path.print(self.arena, "[{d}]", .{index});
                    own.* = try self.decode(info.child, item);
                    self.path.shrinkRetainingCapacity(len);
                }
                return out;
            },
            else => @compileError("no JSON for " ++ @typeName(T)),
        }
    }

    fn decodeStruct(self: *Decoder, comptime T: type, value: Value) Error!T {
        if (value != .object) return self.fail("expected an object", .{});
        const info = @typeInfo(T).@"struct";
        var out: T = undefined;
        var known: usize = 0;
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            const len = self.path.items.len;
            try self.path.print(self.arena, ".{s}", .{name});
            if (value.object.get(name)) |own| {
                known += 1;
                @field(out, name) = try self.decode(Field, own);
            } else @field(out, name) = (comptime attrs.defaultValue(Field)) orelse return self.fail("missing", .{});
            self.path.shrinkRetainingCapacity(len);
        }
        if (known == value.object.count()) return out;
        for (value.object.keys()) |key| {
            inline for (info.field_names) |name| {
                if (std.mem.eql(u8, key, name)) break;
            } else return self.fail("unknown field \"{s}\"", .{short(key)});
        }
        unreachable;
    }
};

/// Enough of what the client sent to know it again.
fn short(text: []const u8) []const u8 {
    return text[0..@min(text.len, 100)];
}

/// Text of a number that the parser left alone.
fn numberText(value: Value) ?[]const u8 {
    return if (value == .number_string) value.number_string else null;
}

fn names(comptime list: []const [:0]const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (list, 0..) |name, index| out = out ++ (if (index > 0) ", " else "") ++ name;
    return out;
}

/// Whether nothing in the text of a JSON value is nested deeper than `MAX_DEPTH`.
/// The text does not have to be valid.
pub fn isShallow(text: []const u8) bool {
    var depth: usize = 0;
    var index: usize = 0;
    var is_quoted = false;
    while (index < text.len) : (index += 1) switch (text[index]) {
        '"' => is_quoted = !is_quoted,
        '\\' => if (is_quoted) {
            index += 1;
        },
        '[', '{' => if (!is_quoted) {
            depth += 1;
            if (depth > MAX_DEPTH) return false;
        },
        ']', '}' => if (!is_quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return true;
}

/// The same for a value that is already parsed.
pub fn isShallowValue(value: Value, left: usize) bool {
    if (left == 0) return value != .array and value != .object;
    switch (value) {
        .array => |array| for (array.items) |item| if (!isShallowValue(item, left - 1)) return false,
        .object => |object| for (object.values()) |item| if (!isShallowValue(item, left - 1)) return false,
        else => {},
    }
    return true;
}

const testing = std.testing;

const Sample = struct {
    text: []const u8,
    count: u32 = 7,
    ratio: ?f64 = null,
    list: []const []const u8 = &.{},
    mode: enum { fast, slow } = .fast,
    pick: ?union(enum) { exact: []const u8, contains: []const u8 } = null,
    any: Value = .null,
};

fn decodeSample(arena: Allocator, text: []const u8, decoder: *Decoder) !Sample {
    const value = try std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false });
    decoder.* = .{ .arena = arena };
    try decoder.path.appendSlice(arena, "params");
    return decoder.decode(Sample, value);
}

test "a value is read field by field" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var decoder: Decoder = undefined;
    const least = try decodeSample(arena, "{\"text\":\"a\"}", &decoder);
    try testing.expectEqualStrings("a", least.text);
    try testing.expectEqual(7, least.count);
    try testing.expectEqual(null, least.ratio);
    const most = try decodeSample(arena,
        \\{"text":"","count":4294967295,"ratio":1,"list":["x","y"],"mode":"slow","pick":{"contains":"c"},"any":[1.50]}
    , &decoder);
    try testing.expectEqual(std.math.maxInt(u32), most.count);
    try testing.expectEqual(1.0, most.ratio.?);
    try testing.expectEqualStrings("y", most.list[1]);
    try testing.expectEqual(.slow, most.mode);
    try testing.expectEqualStrings("c", most.pick.?.contains);
    try testing.expectEqualStrings("1.50", most.any.array.items[0].number_string);
    try testing.expectEqualStrings("params", decoder.path.items);
}

test "whatever does not fit is refused, and says where" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "{}", "params.text: missing" },
        .{ "[]", "params: expected an object" },
        .{ "{\"text\":\"a\",\"texts\":1}", "params: unknown field \"texts\"" },
        .{ "{\"text\":null}", "params.text: expected a string" },
        .{ "{\"text\":[97]}", "params.text: expected a string" },
        .{ "{\"text\":\"\",\"count\":\"5\"}", "params.count: expected a whole number" },
        .{ "{\"text\":\"\",\"count\":-1}", "params.count: -1 does not fit" },
        .{ "{\"text\":\"\",\"count\":1.5}", "params.count: expected a whole number, not 1.5" },
        .{ "{\"text\":\"\",\"count\":4294967296}", "params.count: 4294967296 does not fit" },
        .{ "{\"text\":\"\",\"ratio\":\"1\"}", "params.ratio: expected a number" },
        .{ "{\"text\":\"\",\"ratio\":1e999}", "params.ratio: the number is too large" },
        .{ "{\"text\":\"\",\"list\":[\"a\",2]}", "params.list[1]: expected a string" },
        .{ "{\"text\":\"\",\"mode\":\"medium\"}", "params.mode: expected one of fast, slow" },
        .{ "{\"text\":\"\",\"mode\":0}", "params.mode: expected one of fast, slow" },
        .{ "{\"text\":\"\",\"pick\":{}}", "params.pick: expected an object with one of exact, contains" },
        .{ "{\"text\":\"\",\"pick\":{\"exact\":\"\",\"contains\":\"\"}}", "params.pick: expected an object with one of exact, contains" },
        .{ "{\"text\":\"\",\"pick\":{\"regex\":\"\"}}", "params.pick.regex: unknown, expected one of exact, contains" },
    }) |case| {
        var decoder: Decoder = undefined;
        try testing.expectError(error.InvalidParams, decodeSample(arena, case[0], &decoder));
        try testing.expectEqualStrings(case[1], decoder.problem);
    }
}

test "nesting is measured outside of strings" {
    const open: [MAX_DEPTH]u8 = @splat('[');
    const close: [MAX_DEPTH]u8 = @splat(']');
    try testing.expect(isShallow(&open ++ &close ++ "[]"));
    try testing.expect(!isShallow(&open ++ "{"));
    try testing.expect(isShallow("\"" ++ &open ++ "\\\"" ++ &open ++ "\""));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const value = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), "{\"a\":[[1]]}", .{});
    try testing.expect(isShallowValue(value, 3));
    try testing.expect(!isShallowValue(value, 2));
}
