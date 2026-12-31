//! What a page looked like at a revision, what changed since, and whether a node is
//! still the one that somebody saw. Knows nothing of browsers.
//!
//! A `View` lists nodes in document order. Each one names its parent and the sibling
//! before it, so that the order follows from the nodes alone, and a delta needs no
//! positions: a node that moved is one that changed.

const std = @import("std");
const budget = @import("budget.zig");
const Allocator = std.mem.Allocator;

/// Most nodes in a view, and most bytes of text in them. A page can have any number.
pub const MAX_NODES: usize = 2_000;
pub const MAX_VIEW_BYTES: usize = 256 * 1024;
/// Longest text shown of a name, a value or an attribute.
pub const MAX_TEXT_BYTES: usize = 300;
/// Longest address shown of a page, in bytes of JSON.
pub const MAX_URL_BYTES: usize = 2_000;
/// Most revisions kept for a page.
pub const MAX_REVISIONS: usize = 16;
/// How often another budget is remembered for a page, also of revisions that are not kept.
const MAX_BUDGETS: usize = 256;

/// Names one node for as long as it lives, and never another one. Clients treat it as
/// opaque.
pub const Ref = struct {
    /// The name of a page, which is not used again, not even by the next server.
    page: []const u8,
    /// Counts the documents that the page showed, from 1.
    document: u32,
    /// The `backendNodeId`, which Chromium gives once in a document.
    node: i64,

    pub fn format(self: Ref, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}.{d}.{d}", .{ self.page, self.document, self.node });
    }

    /// Null for anything that `format` does not write.
    pub fn parse(text: []const u8) ?Ref {
        var parts = std.mem.splitScalar(u8, text, '.');
        const page = parts.next().?;
        const document = number(u32, parts.next() orelse return null) orelse return null;
        const node = number(i64, parts.next() orelse return null) orelse return null;
        if (page.len == 0 or parts.next() != null) return null;
        return .{ .page = page, .document = document, .node = node };
    }

    /// Without the signs, underscores and leading zeros that `parseInt` allows, so that
    /// a node has one ref only.
    fn number(comptime T: type, text: []const u8) ?T {
        if (text.len == 0 or text[0] == '0') return null;
        for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
        return std.fmt.parseInt(T, text, 10) catch null;
    }
};

/// A text of a page. Only its start is kept, but all of it is compared.
pub const Text = struct {
    shown: []const u8 = "",
    digest: [16]u8 = @splat(0),

    pub fn of(arena: Allocator, full: []const u8) Allocator.Error!Text {
        return .{ .shown = try clip(arena, full, MAX_TEXT_BYTES), .digest = digestOf(full) };
    }

    /// Shows not more than `max` bytes of JSON, and a mark if that is not all.
    pub fn within(arena: Allocator, full: []const u8, max: usize) Allocator.Error!Text {
        var room = max;
        const end = for (full, 0..) |byte, at| {
            const cost: usize = switch (byte) {
                '"', '\\' => 2,
                0...0x1f => 6,
                else => 1,
            };
            if (cost > room) break at;
            room -= cost;
        } else full.len;
        return .{ .shown = try clip(arena, full, end), .digest = digestOf(full) };
    }

    fn digestOf(full: []const u8) [16]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(full, &digest, .{});
        return digest[0..16].*;
    }

    pub fn eql(a: Text, b: Text) bool {
        return std.mem.eql(u8, &a.digest, &b.digest);
    }
};

/// A copy of `text`, of which the end is left out when it is too long.
pub fn clip(arena: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    if (text.len <= max) return arena.dupe(u8, text);
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ text[0..end], "\u{2026}" });
}

pub const Attribute = struct { name: []const u8, value: Text };

pub const Node = struct {
    id: i64,
    /// Null at the top.
    parent: ?i64 = null,
    /// The sibling before it, or null for the first one.
    after: ?i64 = null,
    role: []const u8,
    name: Text,
    value: ?Text = null,
    /// Such as `disabled`, `checked` and `expanded=false`.
    states: []const []const u8 = &.{},
    attributes: []const Attribute = &.{},
    /// Only for a view with a budget, and not compared: a page that is scrolled is the
    /// same.
    place: Place = .rest,

    /// How much a node matters when there is no room for all, most of all first.
    pub const Place = enum {
        /// The focused element, a modal dialog, and the controls in it.
        front,
        /// What else is in a modal dialog.
        front_rest,
        control_in_view,
        in_view,
        control,
        rest,
    };

    /// Whether it is there to be used, and not only read.
    pub fn isControl(self: Node) bool {
        const Role = enum { button, checkbox, combobox, link, listbox, menuitem, menuitemcheckbox, menuitemradio, option, radio, searchbox, slider, spinbutton, @"switch", tab, textbox, treeitem, DisclosureTriangle, ColorWell, Date, DateTime, InputTime };
        return std.meta.stringToEnum(Role, self.role) != null;
    }

    /// A copy with all its texts.
    pub fn dupe(self: Node, arena: Allocator) Allocator.Error!Node {
        var own = self;
        own.role = try arena.dupe(u8, self.role);
        own.name.shown = try arena.dupe(u8, self.name.shown);
        if (own.value) |*value| value.shown = try arena.dupe(u8, value.shown);
        const states = try arena.alloc([]const u8, self.states.len);
        for (states, self.states) |*to, text| to.* = try arena.dupe(u8, text);
        own.states = states;
        const attributes = try arena.dupe(Attribute, self.attributes);
        // The names are those of the program.
        for (attributes) |*to| to.value.shown = try arena.dupe(u8, to.value.shown);
        own.attributes = attributes;
        return own;
    }

    pub fn eql(a: Node, b: Node) bool {
        if (a.id != b.id or a.parent != b.parent or a.after != b.after) return false;
        if (!std.mem.eql(u8, a.role, b.role) or !a.name.eql(b.name)) return false;
        if ((a.value == null) != (b.value == null)) return false;
        if (a.value) |value| if (!value.eql(b.value.?)) return false;
        if (a.states.len != b.states.len or a.attributes.len != b.attributes.len) return false;
        for (a.states, b.states) |one, other| if (!std.mem.eql(u8, one, other)) return false;
        for (a.attributes, b.attributes) |one, other| {
            if (!std.mem.eql(u8, one.name, other.name) or !one.value.eql(other.value)) return false;
        }
        return true;
    }

    fn attribute(self: Node, name: []const u8) ?Text {
        for (self.attributes) |own| if (std.mem.eql(u8, own.name, name)) return own.value;
        return null;
    }

    /// How a state is written, or that it is not there.
    pub fn state(self: Node, name: []const u8) []const u8 {
        for (self.states) |own| if (std.mem.startsWith(u8, own, name)) {
            if (own.len == name.len or own[name.len] == '=') return own;
        };
        return "absent";
    }

    pub fn size(self: Node) usize {
        var total = self.role.len + self.name.shown.len + if (self.value) |value| value.shown.len else 0;
        for (self.states) |own| total += own.len;
        for (self.attributes) |own| total += own.name.len + own.value.shown.len;
        return total;
    }
};

/// Says how a node now means something else than it did, or returns null if it does not.
///
/// Its meaning is its role and name, where a link goes, the type of an input, and whether
/// it is disabled. For a click it is also whether it is checked, pressed or expanded,
/// because the same click then does the opposite. Values, focus and places do not count.
pub fn difference(arena: Allocator, was: Node, is: Node, is_click: bool) Allocator.Error!?[]const u8 {
    if (!std.mem.eql(u8, was.role, is.role)) return try std.fmt.allocPrint(arena, "its role was {s} and is {s} now", .{ was.role, is.role });
    if (!was.name.eql(is.name)) return try std.fmt.allocPrint(arena, "its name was \"{s}\" and is \"{s}\" now", .{ was.name.shown, is.name.shown });
    for ([_][]const u8{ "href", "type" }) |name| {
        const old = was.attribute(name);
        const new = is.attribute(name);
        if (old == null and new == null) continue;
        if (old != null and new != null and old.?.eql(new.?)) continue;
        return try std.fmt.allocPrint(arena, "its {s} was \"{s}\" and is \"{s}\" now", .{ name, if (old) |own| own.shown else "", if (new) |own| own.shown else "" });
    }
    const states: []const []const u8 = if (is_click) &.{ "disabled", "checked", "pressed", "expanded" } else &.{"disabled"};
    for (states) |name| {
        const old = was.state(name);
        const new = is.state(name);
        if (!std.mem.eql(u8, old, new)) return try std.fmt.allocPrint(arena, "its state {s} was {s} and is {s} now", .{ name, old, new });
    }
    return null;
}

pub const View = struct {
    document: u32,
    url: Text,
    title: Text,
    /// Parents come before their children, and siblings in order.
    nodes: []const Node,
    /// How many nodes did not fit. Those at the end, unless there is a budget.
    cut: usize = 0,
    /// How many of them are controls.
    cut_controls: usize = 0,
    /// The budget it was made with, which the next one takes over.
    max_bytes: ?usize = null,

    fn eql(a: View, b: View) bool {
        if (a.document != b.document or a.cut != b.cut or a.cut_controls != b.cut_controls or a.max_bytes != b.max_bytes or a.nodes.len != b.nodes.len) return false;
        if (!a.url.eql(b.url) or !a.title.eql(b.title)) return false;
        for (a.nodes, b.nodes) |one, other| if (!one.eql(other)) return false;
        return true;
    }

    fn find(self: View, id: i64) ?*const Node {
        for (self.nodes) |*node| if (node.id == id) return node;
        return null;
    }
};

pub const Delta = struct {
    /// Nodes that are new or changed, as they are now.
    upsert: []const Node,
    removed: []const i64,
};

/// What leads from one view of a document to a later one.
pub fn diff(arena: Allocator, old: View, new: View) Allocator.Error!Delta {
    std.debug.assert(old.document == new.document);
    var before: std.array_hash_map.Auto(i64, Node) = .empty;
    for (old.nodes) |node| try before.put(arena, node.id, node);
    var upsert: std.ArrayList(Node) = .empty;
    for (new.nodes) |node| {
        const was = before.fetchSwapRemove(node.id);
        if (was == null or !was.?.value.eql(node)) try upsert.append(arena, node);
    }
    // In document order again, which `fetchSwapRemove` did not keep.
    var removed: std.ArrayList(i64) = .empty;
    for (old.nodes) |node| if (before.contains(node.id)) try removed.append(arena, node.id);
    return .{ .upsert = upsert.items, .removed = removed.items };
}

/// What a client does with a delta. The tests hold `diff` to it.
pub fn apply(arena: Allocator, base: []const Node, delta: Delta) error{ OutOfMemory, BrokenOrder }![]const Node {
    var nodes: std.array_hash_map.Auto(i64, Node) = .empty;
    for (base) |node| try nodes.put(arena, node.id, node);
    for (delta.removed) |id| if (!nodes.swapRemove(id)) return error.BrokenOrder;
    for (delta.upsert) |node| try nodes.put(arena, node.id, node);

    const Place = struct { parent: ?i64, after: ?i64 };
    var places: std.array_hash_map.Auto(Place, i64) = .empty;
    for (nodes.values()) |node| {
        const place = try places.getOrPut(arena, .{ .parent = node.parent, .after = node.after });
        if (place.found_existing) return error.BrokenOrder;
        place.value_ptr.* = node.id;
    }
    var out: std.ArrayList(Node) = .empty;
    var open: std.ArrayList(Place) = .empty;
    try open.append(arena, .{ .parent = null, .after = null });
    while (open.pop()) |place| {
        const id = places.get(place) orelse continue;
        try out.append(arena, nodes.get(id).?);
        // Its children come before its next sibling.
        try open.append(arena, .{ .parent = place.parent, .after = id });
        try open.append(arena, .{ .parent = id, .after = null });
    }
    if (out.items.len != nodes.count()) return error.BrokenOrder;
    return out.items;
}

pub fn noRevisionYet(arena: Allocator, number: u32, last: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "there was no revision {d} yet, the last one is {d}", .{ number, last });
}

pub fn revisionTooOld(arena: Allocator, number: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "revision {d} is too old, only the last {d} are kept", .{ number, MAX_REVISIONS });
}

/// The last views of one page. A revision is a number that only grows.
pub const History = struct {
    gpa: Allocator,
    revisions: std.ArrayList(Revision) = .empty,
    last: u32 = 0,
    /// The budgets of all revisions, in order. One is listed only if it is another one than that
    /// of the revision before it.
    budgets: std.ArrayList(Budget) = .empty,

    const Budget = struct { first: u32, max_bytes: ?usize };

    pub const Revision = struct {
        number: u32,
        /// Holds the view.
        arena: std.heap.ArenaAllocator,
        view: View,
    };

    pub fn deinit(self: *History) void {
        for (self.revisions.items) |*own| own.arena.deinit();
        self.revisions.deinit(self.gpa);
        self.budgets.deinit(self.gpa);
        self.* = undefined;
    }

    /// Takes over the arena that holds `view`, unless it fails. A view like the last one
    /// is not a new revision.
    pub fn add(self: *History, arena: std.heap.ArenaAllocator, view: View) Allocator.Error!*const Revision {
        const items = self.revisions.items;
        if (items.len > 0 and items[items.len - 1].view.eql(view)) {
            var own = arena;
            own.deinit();
            return &items[items.len - 1];
        }
        try self.revisions.ensureUnusedCapacity(self.gpa, 1);
        try self.budgets.ensureUnusedCapacity(self.gpa, 1);
        if (items.len == MAX_REVISIONS) {
            var oldest = self.revisions.orderedRemove(0);
            oldest.arena.deinit();
        }
        self.last += 1;
        if (self.budgets.items.len == 0 or self.budgets.getLast().max_bytes != view.max_bytes) {
            if (self.budgets.items.len == MAX_BUDGETS) _ = self.budgets.orderedRemove(0);
            self.budgets.appendAssumeCapacity(.{ .first = self.last, .max_bytes = view.max_bytes });
        }
        self.revisions.appendAssumeCapacity(.{ .number = self.last, .arena = arena, .view = view });
        return &self.revisions.items[self.revisions.items.len - 1];
    }

    /// The budget that revision `number` was made with, also when it is not kept any more. For a
    /// number that nothing is known of it is the last budget that there was.
    pub fn budgetOf(self: *const History, number: u32) ?usize {
        const budgets = self.budgets.items;
        if (number <= self.last) {
            var index = budgets.len;
            while (index > 0) {
                index -= 1;
                if (budgets[index].first <= number) return budgets[index].max_bytes;
            }
        }
        var index = budgets.len;
        while (index > 0) {
            index -= 1;
            if (budgets[index].max_bytes) |max| return max;
        }
        return null;
    }

    pub const Found = union(enum) {
        revision: *const Revision,
        /// Why it is not here.
        missing: []const u8,
    };

    pub fn find(self: *const History, arena: Allocator, number: u32) Allocator.Error!Found {
        for (self.revisions.items) |*own| if (own.number == number) return .{ .revision = own };
        return .{ .missing = if (number > self.last or number == 0)
            try noRevisionYet(arena, number, self.last)
        else
            try revisionTooOld(arena, number) };
    }

    pub const Judged = union(enum) {
        /// The node as it was at the revision.
        node: *const Node,
        /// Why the ref cannot be used.
        stale: []const u8,
    };

    /// Finds what a caller saw who read `ref` at a revision. Whether the page still has
    /// it is for `difference` to say.
    pub fn judge(self: *const History, arena: Allocator, ref: Ref, number: u32) Allocator.Error!Judged {
        const revision = switch (try self.find(arena, number)) {
            .revision => |revision| revision,
            .missing => |why| return .{ .stale = why },
        };
        if (revision.view.document != ref.document) return .{ .stale = "it is from another document than the revision" };
        const node = revision.view.find(ref.node) orelse return .{ .stale = try std.fmt.allocPrint(arena, "it was not in revision {d}", .{number}) };
        return .{ .node = node };
    }
};

const testing = std.testing;

test "a ref survives the round trip, and nothing else is one" {
    var buffer: [64]u8 = undefined;
    for ([_]Ref{ .{ .page = "p1abcdef", .document = 1, .node = 7 }, .{ .page = "x", .document = std.math.maxInt(u32), .node = std.math.maxInt(i64) } }) |ref| {
        const text = try std.mem.print(&buffer, "{f}", .{ref});
        const parsed = Ref.parse(text).?;
        try testing.expectEqualStrings(ref.page, parsed.page);
        try testing.expectEqual(ref.document, parsed.document);
        try testing.expectEqual(ref.node, parsed.node);
        for (0..text.len) |len| if (Ref.parse(text[0..len])) |other| try testing.expect(other.node != ref.node or other.document != ref.document);
    }
    for ([_][]const u8{ "", "p1", "p1.1", ".1.1", "p1.1.", "p1..1", "p1.1.1.1", "p1.01.1", "p1.1.01", "p1.+1.1", "p1.1.-1", "p1.1.1_0", "p1.0.1", "p1.1.0", "p1.4294967296.1", "p1.1.9223372036854775808", " p1.1.1x" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectEqual(null, Ref.parse(text));
    }
}

test "a long text is cut between characters, and compared as a whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ab\u{2026}", try clip(arena, "ab\u{e9}d", 3));
    try testing.expectEqualStrings("ab\u{e9}", try clip(arena, "ab\u{e9}", 4));
    const long: [MAX_TEXT_BYTES]u8 = @splat('a');
    const one: Text = try .of(arena, long ++ "b");
    const other: Text = try .of(arena, long ++ "c");
    try testing.expectEqualStrings(one.shown, other.shown);
    try testing.expect(!one.eql(other));
}

test "a node that means something else is told from one that only looks different" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const link: []const Attribute = &.{.{ .name = "href", .value = try .of(arena, "/a") }};
    const was: Node = .{ .id = 1, .role = "link", .name = try .of(arena, "Go"), .states = &.{ "focused", "expanded=false" }, .attributes = link };

    var is = was;
    is.parent = 9;
    is.after = 8;
    is.value = try .of(arena, "typed");
    is.states = &.{"expanded=false"};
    try testing.expectEqual(null, try difference(arena, was, is, true));

    is = was;
    is.states = &.{ "focused", "expanded" };
    try testing.expectEqual(null, try difference(arena, was, is, false));
    try testing.expectEqualStrings("its state expanded was expanded=false and is expanded now", (try difference(arena, was, is, true)).?);

    is = was;
    is.role = "button";
    try testing.expectEqualStrings("its role was link and is button now", (try difference(arena, was, is, false)).?);
    is = was;
    is.name = try .of(arena, "Leave");
    try testing.expectEqualStrings("its name was \"Go\" and is \"Leave\" now", (try difference(arena, was, is, false)).?);
    is = was;
    is.attributes = &.{.{ .name = "href", .value = try .of(arena, "/b") }};
    try testing.expectEqualStrings("its href was \"/a\" and is \"/b\" now", (try difference(arena, was, is, false)).?);
    is.attributes = &.{};
    try testing.expect(try difference(arena, was, is, false) != null);
    is = was;
    is.states = &.{ "disabled", "expanded=false" };
    try testing.expectEqualStrings("its state disabled was absent and is disabled now", (try difference(arena, was, is, false)).?);
}

/// A page of nodes that changes at random.
const Toy = struct {
    random: std.Random,
    arena: Allocator,
    next_id: i64 = 1,
    children: std.array_hash_map.Auto(i64, std.ArrayList(i64)) = .empty,
    names: std.array_hash_map.Auto(i64, u8) = .empty,

    fn change(self: *Toy) !void {
        const ids = self.names.keys();
        const pick = if (ids.len == 0) 0 else ids[self.random.uintLessThan(usize, ids.len)];
        switch (self.random.uintLessThan(u8, 5)) {
            0, 1 => {
                const id = self.next_id;
                self.next_id += 1;
                try self.names.put(self.arena, id, self.random.int(u2));
                try self.place(id, pick);
            },
            2 => if (pick != 0) self.remove(pick),
            3 => if (pick != 0) {
                self.names.getPtr(pick).?.* = self.random.int(u2);
            },
            4 => if (pick != 0) {
                // Not into itself.
                var at = ids[self.random.uintLessThan(usize, ids.len)];
                const parent = at;
                while (at != 0) : (at = self.parentOf(at)) if (at == pick) return;
                self.take(pick);
                try self.place(pick, parent);
            },
            else => unreachable,
        }
    }

    fn place(self: *Toy, id: i64, parent: i64) !void {
        const own = try self.children.getOrPutValue(self.arena, parent, .empty);
        try own.value_ptr.insert(self.arena, self.random.uintAtMost(usize, own.value_ptr.items.len), id);
    }

    fn parentOf(self: *Toy, id: i64) i64 {
        for (self.children.keys(), self.children.values()) |parent, own| if (std.mem.findScalar(i64, own.items, id) != null) return parent;
        unreachable;
    }

    fn take(self: *Toy, id: i64) void {
        const own = self.children.getPtr(self.parentOf(id)).?;
        _ = own.orderedRemove(std.mem.findScalar(i64, own.items, id).?);
    }

    fn remove(self: *Toy, id: i64) void {
        self.take(id);
        self.forget(id);
    }

    fn forget(self: *Toy, id: i64) void {
        _ = self.names.swapRemove(id);
        const own = self.children.fetchSwapRemove(id) orelse return;
        for (own.value.items) |child| self.forget(child);
    }

    fn view(self: *Toy, arena: Allocator, max: usize) !View {
        var nodes: std.ArrayList(Node) = .empty;
        try self.list(arena, &nodes, 0);
        const kept = @min(nodes.items.len, max);
        return .{ .document = 1, .url = .{}, .title = .{}, .nodes = nodes.items[0..kept], .cut = nodes.items.len - kept };
    }

    fn placeOf(id: i64) Node.Place {
        return @fromBackingInt(@intCast(@as(u3, @intCast(@mod(id * 5, 6)))));
    }

    /// The nodes that `room` bytes are enough for. Each has a length of its own.
    fn chosen(arena: Allocator, whole: View, room: usize) !View {
        const own = try arena.alloc(usize, whole.nodes.len);
        for (own, whole.nodes) |*cost, node| cost.* = 20 + @as(usize, @intCast(@mod(node.id, 9)));
        const nodes = try budget.choose(arena, arena, whole.nodes, .{ .own = own, .link = 5 }, room);
        return .{ .document = 1, .url = .{}, .title = .{}, .nodes = nodes, .cut = whole.nodes.len - nodes.len, .max_bytes = room };
    }

    fn lengthOf(nodes: []const Node) usize {
        var total: usize = 0;
        for (nodes) |node| {
            total += 20 + @as(usize, @intCast(@mod(node.id, 9)));
            for ([_]?i64{ node.parent, node.after }) |link| if (link) |id| {
                total += 5 + std.fmt.count("{d}", .{id});
            };
        }
        return total;
    }

    fn list(self: *Toy, arena: Allocator, out: *std.ArrayList(Node), parent: i64) Allocator.Error!void {
        const own = self.children.get(parent) orelse return;
        var after: ?i64 = null;
        for (own.items) |id| {
            try out.append(arena, .{ .id = id, .parent = if (parent == 0) null else parent, .after = after, .role = "text", .name = try .of(arena, &.{self.names.get(id).?}), .place = placeOf(id) });
            try self.list(arena, out, id);
            after = id;
        }
    }
};

test "a delta on top of its base is the full view, whatever changed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..40) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var random: std.Random.DefaultPrng = .init(seed);
        var toy: Toy = .{ .random = random.random(), .arena = arena };
        // Some are cut, so that nodes also come and go at the end.
        const max: usize = if (seed % 2 == 0) MAX_NODES else 20;
        var views: std.ArrayList(View) = .empty;
        for (0..30) |_| {
            for (0..random.random().uintLessThan(usize, 12)) |_| try toy.change();
            try views.append(arena, try toy.view(arena, max));
        }
        for (views.items, 0..) |old, index| for (views.items[index..]) |new| {
            const delta = try diff(arena, old, new);
            const got = try apply(arena, old.nodes, delta);
            try testing.expectEqual(new.nodes.len, got.len);
            for (new.nodes, got) |one, other| try testing.expect(one.eql(other));
            for (delta.removed) |id| for (new.nodes) |node| try testing.expect(node.id != id);
        };
    }
}

test "a delta leads from any budget to any other" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..25) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var random: std.Random.DefaultPrng = .init(seed);
        var toy: Toy = .{ .random = random.random(), .arena = arena };
        var views: std.ArrayList(View) = .empty;
        for (0..20) |_| {
            for (0..random.random().uintLessThan(usize, 12)) |_| try toy.change();
            const whole = try toy.view(arena, MAX_NODES);
            const room = random.random().uintLessThan(usize, 1500);
            const view = try Toy.chosen(arena, whole, room);
            try testing.expect(Toy.lengthOf(view.nodes) <= room);
            // The same page gives the same nodes.
            try testing.expect(view.eql(try Toy.chosen(arena, whole, room)));

            var is_kept: std.array_hash_map.Auto(i64, void) = .empty;
            for (view.nodes) |node| try is_kept.put(arena, node.id, {});
            // They are those that matter most, and are in the order of the page.
            var last_kept: u8 = 0;
            var first_out: u8 = 255;
            var at: usize = 0;
            var parents: std.array_hash_map.Auto(i64, ?i64) = .empty;
            for (whole.nodes) |node| {
                try parents.put(arena, node.id, node.parent);
                const place: u8 = @backingInt(node.place);
                if (!is_kept.contains(node.id)) {
                    first_out = @min(first_out, place);
                    continue;
                }
                last_kept = @max(last_kept, place);
                try testing.expectEqual(node.id, view.nodes[at].id);
                // Each belongs to the nearest one above it that is there.
                var above = node.parent;
                while (above) |id| : (above = parents.get(id).?) if (is_kept.contains(id)) break;
                try testing.expectEqual(above, view.nodes[at].parent);
                at += 1;
            }
            try testing.expect(last_kept <= first_out);
            try views.append(arena, view);
            try views.append(arena, whole);
        }
        for (views.items, 0..) |old, index| for (views.items[index..]) |new| {
            const got = try apply(arena, old.nodes, try diff(arena, old, new));
            try testing.expectEqual(new.nodes.len, got.len);
            for (new.nodes, got) |one, other| try testing.expect(one.eql(other));
        };
    }
}

test "a text within some bytes of JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "abc", 3, "abc" },
        .{ "abcd", 3, "abc\u{2026}" },
        .{ "a\"b", 3, "a\"\u{2026}" },
        .{ "a\"b", 4, "a\"b" },
        .{ "a\nb", 6, "a\u{2026}" },
        .{ "a\u{e9}", 2, "a\u{2026}" },
        .{ "a", 0, "\u{2026}" },
        .{ "", 0, "" },
    }) |case| {
        const text: Text = try .within(arena, case[0], case[1]);
        try testing.expectEqualStrings(case[2], text.shown);
        try testing.expect(text.eql(try .of(arena, case[0])));
    }
}

test "the budget of a revision is known for longer than the revision" {
    var history: History = .{ .gpa = testing.allocator };
    defer history.deinit();
    try testing.expectEqual(null, history.budgetOf(1));
    _ = try addWithin(&history, 100);
    for (0..2 * MAX_REVISIONS) |number| _ = try addNamed(&history, null, number);
    try testing.expectEqual(MAX_REVISIONS, history.revisions.items.len);
    try testing.expectEqual(100, history.budgetOf(1));
    for (2..history.last + 1) |number| try testing.expectEqual(null, history.budgetOf(@intCast(number)));
    // Of these nothing is known.
    for ([_]u32{ 0, history.last + 1 }) |number| try testing.expectEqual(100, history.budgetOf(number));
    for (0..MAX_BUDGETS) |number| _ = try addNamed(&history, if (number % 2 == 0) 200 else null, number);
    try testing.expectEqual(MAX_BUDGETS, history.budgets.items.len);
    try testing.expectEqual(200, history.budgetOf(1));
}

test "a view with another budget is another revision" {
    var history: History = .{ .gpa = testing.allocator };
    defer history.deinit();
    for ([_]?usize{ null, 100, 100, 200, null }, [_]u32{ 1, 2, 2, 3, 4 }) |max, number| {
        const revision = try addWithin(&history, max);
        try testing.expectEqual(number, revision.number);
        try testing.expectEqual(max, revision.view.max_bytes);
    }
}

fn addWithin(history: *History, max_bytes: ?usize) !*const History.Revision {
    return addNamed(history, max_bytes, 0);
}

fn addNamed(history: *History, max_bytes: ?usize, number: usize) !*const History.Revision {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const nodes = try arena.allocator().dupe(Node, &.{.{ .id = 5, .role = "button", .name = try .of(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "Go {d}", .{number})) }});
    return history.add(arena, .{ .document = 1, .url = .{}, .title = .{}, .nodes = nodes, .max_bytes = max_bytes });
}

fn testAdd(history: *History, name: []const u8, document: u32) !u32 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const nodes = try arena.allocator().dupe(Node, &.{.{ .id = 5, .role = "button", .name = try .of(arena.allocator(), name) }});
    return (try history.add(arena, .{ .document = document, .url = .{}, .title = .{}, .nodes = nodes })).number;
}

test "a ref is judged by the revision that the caller saw" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var history: History = .{ .gpa = testing.allocator };
    defer history.deinit();
    try testing.expectEqual(1, try testAdd(&history, "Save", 1));
    // Nothing changed.
    try testing.expectEqual(1, try testAdd(&history, "Save", 1));
    try testing.expectEqual(2, try testAdd(&history, "Delete", 1));
    try testing.expectEqual(3, try testAdd(&history, "Delete", 2));

    const ref: Ref = .{ .page = "p", .document = 1, .node = 5 };
    try testing.expectEqualStrings("Save", (try history.judge(arena, ref, 1)).node.name.shown);
    try testing.expectEqualStrings("Delete", (try history.judge(arena, ref, 2)).node.name.shown);
    try testing.expectEqualStrings("it is from another document than the revision", (try history.judge(arena, ref, 3)).stale);
    try testing.expectEqualStrings("there was no revision 4 yet, the last one is 3", (try history.judge(arena, ref, 4)).stale);
    try testing.expectEqualStrings("there was no revision 0 yet, the last one is 3", (try history.judge(arena, ref, 0)).stale);
    try testing.expectEqualStrings("it was not in revision 1", (try history.judge(arena, .{ .page = "p", .document = 1, .node = 6 }, 1)).stale);

    for (0..MAX_REVISIONS) |index| _ = try testAdd(&history, if (index % 2 == 0) "a" else "b", 2);
    try testing.expectEqual(MAX_REVISIONS, history.revisions.items.len);
    try testing.expectEqualStrings("revision 3 is too old, only the last 16 are kept", (try history.judge(arena, ref, 3)).stale);
}
