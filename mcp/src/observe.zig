//! Reads what Chromium itself says about a page: its accessibility tree, joined with the
//! attributes of the elements by `backendNodeId`. For a page of plain HTML the second is
//! enough, and takes much less time, see `plain.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const loupe = @import("loupe");
const member = loupe.connection.member;
const string = loupe.connection.string;
const integer = loupe.connection.integer;
const Page = loupe.Page;
const plain_html = @import("plain.zig");
const snapshot = @import("snapshot.zig");
const Attribute = snapshot.Attribute;
const Node = snapshot.Node;
const Text = snapshot.Text;

/// Most elements of a page that is read. The browser would need seconds, and hundreds of
/// megabytes, to describe a larger one.
pub const MAX_ELEMENTS: i64 = 30_000;

/// Which document the page shows. Lives in the arena that it was read with.
pub const Frame = struct {
    loader: []const u8,
    url: []const u8,
    /// Whether this is the page of the browser for an address that cannot be loaded.
    is_unreachable: bool,
};

pub fn frame(page: *Page, arena: Allocator) !Frame {
    const tree = try page.call(arena, "Page.getFrameTree", struct {}{});
    const own = member(member(tree, "frameTree"), "frame");
    const url = string(member(own, "url")) orelse return error.UnexpectedReply;
    return .{
        .loader = string(member(own, "loaderId")) orelse return error.UnexpectedReply,
        .url = try std.mem.concat(arena, u8, &.{ url, string(member(own, "urlFragment")) orelse "" }),
        .is_unreachable = member(own, "unreachableUrl") != null,
    };
}

pub const Seen = struct {
    frame: Frame,
    title: []const u8,
    nodes: []const Node,
    cut: usize,
    cut_controls: usize,
    /// Whether it was read without the accessibility tree, which makes no other difference.
    is_plain: bool,
};

pub const Options = struct {
    /// `tree` is for tests, which compare the two ways.
    way: enum { quickest, tree } = .quickest,
    /// Lists all nodes, however many there are, and says of each where it is.
    is_whole: bool = false,
};

/// The nodes that the page shows now, in `arena`.
pub fn all(page: *Page, arena: Allocator) !Seen {
    return allBy(page, arena, .{});
}

pub fn allBy(page: *Page, arena: Allocator, options: Options) !Seen {
    const wait: loupe.locator.Wait = .init(page, .{});
    // Holds what the browser says, which is much more.
    var scratch: std.heap.ArenaAllocator = .init(page.gpa);
    defer scratch.deinit();
    while (true) {
        _ = scratch.reset(.free_all);
        return allOnce(page, arena, scratch.allocator(), wait, options) catch |err| {
            // The old document may go in the middle of it.
            if (err != error.BetweenPages and err != error.BrowserRefused) return err;
            if (wait.isOver()) return if (err == error.BetweenPages) error.Timeout else err;
            try wait.pause();
            continue;
        };
    }
}

fn allOnce(page: *Page, arena: Allocator, scratch: Allocator, wait: loupe.locator.Wait, options: Options) !Seen {
    const before = try frame(page, arena);
    const first = items(try loupe.locator.evaluate(page, scratch, wait, "[document.getElementsByTagName('*').length, " ++ plain_html.sniff ++ "]"));
    if (first.len != 2 or first[1] != .bool) return error.UnexpectedReply;
    const count = integer(first[0]) orelse return error.UnexpectedReply;
    if (count > MAX_ELEMENTS) {
        var buffer: [160]u8 = undefined;
        try page.setProblem(std.mem.print(&buffer, "the page has {d} elements, and only {d} can be listed; use locators or page.eval", .{ count, MAX_ELEMENTS }) catch unreachable);
        return error.PageTooLarge;
    }
    var early: ?Value = null;
    if (options.way == .quickest and !first[1].bool) {
        early = try capture(page, scratch, &plain_html.styles);
        const listed = try listPlain(page, arena, scratch, wait, early.?, options.is_whole);
        const after = try frame(page, arena);
        if (!std.mem.eql(u8, before.loader, after.loader)) return error.BetweenPages;
        if (listed) |own| return .{ .frame = after, .title = own.title, .nodes = own.nodes, .cut = own.cut, .cut_controls = own.cut_controls, .is_plain = true };
    }
    const tree = try page.call(scratch, "Accessibility.getFullAXTree", struct {}{});
    var listed: ?Listed = null;
    if (early) |document| {
        const own = try listNodes(try listFor(arena, scratch, document, options.is_whole), items(member(tree, "nodes")), try Elements.init(scratch, document));
        // Otherwise an element came meanwhile, and nothing is known of it.
        if (!own.has_unknown) listed = own;
    }
    const own = listed orelse own: {
        const document = try capture(page, scratch, &.{});
        break :own try listNodes(try listFor(arena, scratch, document, options.is_whole), items(member(tree, "nodes")), try Elements.init(scratch, document));
    };
    const after = try frame(page, arena);
    if (!std.mem.eql(u8, before.loader, after.loader)) return error.BetweenPages;
    return .{ .frame = after, .title = own.title, .nodes = own.nodes, .cut = own.cut, .cut_controls = own.cut_controls, .is_plain = false };
}

fn capture(page: *Page, scratch: Allocator, styles: []const []const u8) !Value {
    return page.call(scratch, "DOMSnapshot.captureSnapshot", .{ .computedStyles = styles });
}

/// Null if the page needs its tree.
fn listPlain(page: *Page, arena: Allocator, scratch: Allocator, wait: loupe.locator.Wait, document: Value, is_whole: bool) !?Listed {
    var own = try plain_html.Plain.init(scratch, document) orelse return null;
    if (!own.answer(try loupe.locator.evaluate(page, scratch, wait, try own.question()))) return null;
    for (own.silent.items) |id| if (try hasListeners(page, scratch, id)) return null;
    var list = try listFor(arena, scratch, document, is_whole);
    if (!try own.listTo(&list)) return null;
    return .{ .title = try snapshot.clip(arena, own.title, snapshot.MAX_TEXT_BYTES), .nodes = list.nodes.items, .cut = list.cut, .cut_controls = list.cut_controls };
}

fn listFor(arena: Allocator, scratch: Allocator, document: Value, is_whole: bool) !List {
    return .{ .arena = arena, .scratch = scratch, .view = if (is_whole) try .init(scratch, document) else null };
}

fn hasListeners(page: *Page, scratch: Allocator, id: i64) !bool {
    const group = "loupe-mcp-listeners";
    const node = try page.call(scratch, "DOM.resolveNode", .{ .backendNodeId = id, .objectGroup = group });
    defer page.post("Runtime.releaseObjectGroup", .{ .objectGroup = group }) catch {};
    const reply = try page.call(scratch, "DOMDebugger.getEventListeners", .{ .objectId = string(member(member(node, "object"), "objectId")) orelse return error.UnexpectedReply });
    return items(member(reply, "listeners")).len > 0;
}

/// A node with its element, as the page has it now.
pub const Detail = struct {
    /// Without its place.
    node: Node,
    element: Element,

    /// Null for what is neither on nor off.
    pub fn isChecked(self: Detail) ?bool {
        const state = self.node.state("checked");
        return if (std.mem.eql(u8, state, "checked")) true else if (std.mem.eql(u8, state, "checked=false")) false else null;
    }

    /// What decides the meaning of a press and can be asked for inside of its event. For
    /// a mouse that is also what a click turns around.
    pub fn expected(self: Detail, arena: Allocator, is_mouse: bool) Allocator.Error!loupe.locator.Expected {
        const usable = [_][]const u8{ "disabled", "aria-disabled", "aria-label" };
        const turned = usable ++ [_][]const u8{ "aria-checked", "aria-pressed", "aria-expanded" };
        const kind = self.element.attribute("type") orelse "";
        const is_box = self.element.is("input") and (std.ascii.eqlIgnoreCase(kind, "checkbox") or std.ascii.eqlIgnoreCase(kind, "radio"));
        return .{
            .attributes = try self.element.pick(arena, &.{ "href", "type", "role" }),
            .states = try self.element.pick(arena, if (is_mouse) &turned else &usable),
            .checked = if (is_mouse and is_box) self.isChecked() else null,
        };
    }
};

/// Null if the node is not listed any more: it is gone, or not to be seen.
pub fn one(page: *Page, arena: Allocator, id: i64) !?Detail {
    // The attributes first. If they change before the tree is read, then either that has
    // changed as well, or they are not those that `Detail.expected` says.
    const described = page.call(arena, "DOM.describeNode", .{ .backendNodeId = id, .depth = 0 }) catch |err| return if (err == error.BrowserRefused) null else err;
    const own = member(described, "node");
    var attributes: std.ArrayList([2][]const u8) = .empty;
    const flat = items(member(own, "attributes"));
    var index: usize = 0;
    while (index + 1 < flat.len) : (index += 2) try attributes.append(arena, .{ string(flat[index]) orelse "", string(flat[index + 1]) orelse "" });
    const element: Element = .{ .tag = string(member(own, "nodeName")) orelse "", .attributes = attributes.items };
    const tree = page.call(arena, "Accessibility.getPartialAXTree", .{ .backendNodeId = id, .fetchRelatives = false }) catch |err| return if (err == error.BrowserRefused) null else err;
    const node = for (items(member(tree, "nodes"))) |node| {
        if (integer(member(node, "backendDOMNodeId")) == id) break node;
    } else return null;
    if (isIgnored(node)) return null;
    return .{ .node = try describe(arena, node, id, element), .element = element };
}

pub const Element = struct {
    tag: []const u8,
    /// Names and values.
    attributes: []const [2][]const u8,

    pub fn attribute(self: Element, name: []const u8) ?[]const u8 {
        for (self.attributes) |own| if (std.mem.eql(u8, own[0], name)) return own[1];
        return null;
    }

    fn pick(self: Element, arena: Allocator, names: []const []const u8) Allocator.Error![]const loupe.locator.Attribute {
        const out = try arena.alloc(loupe.locator.Attribute, names.len);
        for (out, names) |*own, name| own.* = .{ .name = name, .value = self.attribute(name) };
        return out;
    }

    fn is(self: Element, tag: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.tag, tag);
    }

    /// Also a field that shows its password, as long as it says what it is for.
    fn isPassword(self: Element) bool {
        if (!self.is("input")) return false;
        if (std.ascii.eqlIgnoreCase(self.attribute("type") orelse "", "password")) return true;
        return std.ascii.findIgnoreCase(self.attribute("autocomplete") orelse "", "password") != null;
    }
};

/// The elements of `DOMSnapshot.captureSnapshot`, which gives columns of indexes into a
/// table of strings.
const Elements = struct {
    arena: Allocator,
    strings: []const Value,
    names: []const Value,
    attributes: []const Value,
    /// Rows by `backendNodeId`.
    rows: std.array_hash_map.Auto(i64, usize) = .empty,

    fn init(arena: Allocator, reply: Value) !Elements {
        const documents = items(member(reply, "documents"));
        if (documents.len == 0) return error.UnexpectedReply;
        const nodes = member(documents[0], "nodes");
        var self: Elements = .{
            .arena = arena,
            .strings = items(member(reply, "strings")),
            .names = items(member(nodes, "nodeName")),
            .attributes = items(member(nodes, "attributes")),
        };
        for (items(member(nodes, "backendNodeId")), 0..) |id, row| try self.rows.put(arena, integer(id) orelse return error.UnexpectedReply, row);
        return self;
    }

    fn text(self: Elements, index: Value) []const u8 {
        const at = std.math.cast(usize, integer(index) orelse return "") orelse return "";
        return if (at < self.strings.len) string(self.strings[at]) orelse "" else "";
    }

    fn get(self: Elements, id: i64) Allocator.Error!?Element {
        const row = self.rows.get(id) orelse return null;
        if (row >= self.names.len or row >= self.attributes.len) return null;
        const flat = items(self.attributes[row]);
        const attributes = try self.arena.alloc([2][]const u8, flat.len / 2);
        for (attributes, 0..) |*own, index| own.* = .{ self.text(flat[index * 2]), self.text(flat[index * 2 + 1]) };
        return .{ .tag = self.text(self.names[row]), .attributes = attributes };
    }
};

const Listed = struct {
    title: []const u8,
    nodes: []const Node,
    cut: usize,
    cut_controls: usize = 0,
    /// Whether one is listed without its element.
    has_unknown: bool = false,
};

/// Which nodes have a box in the part of the page that the window shows.
const InView = struct {
    rows: std.array_hash_map.Auto(i64, bool) = .empty,

    fn init(arena: Allocator, reply: Value) !InView {
        var self: InView = .{};
        const documents = items(member(reply, "documents"));
        if (documents.len == 0) return error.UnexpectedReply;
        const ids = items(member(member(documents[0], "nodes"), "backendNodeId"));
        const layout = member(documents[0], "layout");
        const rows = items(member(layout, "nodeIndex"));
        const boxes = items(member(layout, "bounds"));
        if (rows.len != boxes.len) return error.UnexpectedReply;
        try self.rows.ensureTotalCapacity(arena, ids.len);
        for (ids) |id| self.rows.putAssumeCapacity(integer(id) orelse return error.UnexpectedReply, false);
        if (boxes.len == 0) return self;
        // The box of the document is as large as the window, and all are measured from the
        // start of the page.
        const window = try boxOf(boxes[0]);
        const left = number(member(documents[0], "scrollOffsetX")) orelse 0;
        const top = number(member(documents[0], "scrollOffsetY")) orelse 0;
        for (rows, boxes) |row, own| {
            const at = std.math.cast(usize, integer(row) orelse -1) orelse return error.UnexpectedReply;
            if (at >= ids.len) return error.UnexpectedReply;
            const box = try boxOf(own);
            const is_in = box[2] > 0 and box[3] > 0 and box[0] < left + window[2] and box[1] < top + window[3] and box[0] + box[2] > left and box[1] + box[3] > top;
            if (is_in) self.rows.putAssumeCapacity(integer(ids[at]).?, true);
        }
        return self;
    }

    fn boxOf(value: Value) error{UnexpectedReply}![4]f64 {
        const own = items(value);
        if (own.len != 4) return error.UnexpectedReply;
        var box: [4]f64 = undefined;
        for (&box, own) |*to, side| to.* = number(side) orelse return error.UnexpectedReply;
        return box;
    }

    fn number(value: ?Value) ?f64 {
        return switch (value orelse return null) {
            .integer => |own| @floatFromInt(own),
            .float => |own| own,
            .number_string => |own| std.fmt.parseFloat(f64, own) catch null,
            else => null,
        };
    }
};

/// Collects nodes in document order, as many as there may be.
pub const List = struct {
    /// Holds the nodes.
    arena: Allocator,
    scratch: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    /// The last child so far of each node.
    last: std.ArrayList(?i64) = .empty,
    last_top: ?i64 = null,
    bytes: usize = 0,
    cut: usize = 0,
    cut_controls: usize = 0,
    is_full: bool = false,
    /// With it there is room for all, and each is given its place.
    view: ?InView = null,
    /// Whether each node is a modal dialog or in one, only with `view`.
    modal: std.ArrayList(bool) = .empty,

    /// `parent` is an index into `nodes`. Returns that of the node, or `parent` if there
    /// is no room for it.
    pub fn add(self: *List, given: Node, parent: ?usize) Allocator.Error!?usize {
        var node = given;
        node.parent = if (parent) |at| self.nodes.items[at].id else null;
        const before: *?i64 = if (parent) |at| &self.last.items[at] else &self.last_top;
        node.after = before.*;
        if (self.view) |view| {
            const is_modal = (if (parent) |at| self.modal.items[at] else false) or !std.mem.eql(u8, node.state("modal"), "absent");
            const is_front = !std.mem.eql(u8, node.state("focused"), "absent") and parent != null;
            // The page itself is what the window shows, and a node that the browser made up is
            // where the one above it is.
            const is_in_view = if (parent) |at| view.rows.get(node.id) orelse view.rows.get(self.nodes.items[at].id) orelse false else true;
            node.place = if (is_front or (is_modal and (node.isControl() or !std.mem.eql(u8, node.state("modal"), "absent"))))
                .front
            else if (is_modal) .front_rest else if (is_in_view)
                (if (node.isControl()) .control_in_view else .in_view)
            else if (node.isControl()) .control else .rest;
            try self.modal.append(self.scratch, is_modal);
        } else {
            self.is_full = self.is_full or self.nodes.items.len == snapshot.MAX_NODES or self.bytes + node.size() > snapshot.MAX_VIEW_BYTES;
            if (self.is_full) {
                // The rest is only counted, so that nothing is missing in between.
                self.cut += 1;
                if (node.isControl()) self.cut_controls += 1;
                return parent;
            }
        }
        self.bytes += node.size();
        before.* = node.id;
        try self.nodes.append(self.arena, node);
        try self.last.append(self.scratch, null);
        return self.nodes.items.len - 1;
    }
};

/// Walks the tree in document order. What a node that is left out holds belongs to the
/// node above it.
fn listNodes(empty: List, tree: []const Value, elements: Elements) !Listed {
    var list = empty;
    const arena = list.arena;
    const scratch = list.scratch;
    var by_id: std.StringArrayHashMapUnmanaged(usize) = .empty;
    for (tree, 0..) |node, index| try by_id.put(scratch, string(member(node, "nodeId")) orelse return error.UnexpectedReply, index);

    const Step = struct {
        index: usize,
        /// The listed node above it, as an index into the list.
        parent: ?usize,
        /// What the name above it says already, also if that node is cut.
        covered: []const u8,
    };
    var steps: std.ArrayList(Step) = .empty;
    if (tree.len > 0) try steps.append(scratch, .{ .index = 0, .parent = null, .covered = "" });
    const is_visited = try scratch.alloc(bool, tree.len);
    @memset(is_visited, false);
    var is_listed: std.array_hash_map.Auto(i64, void) = .empty;
    var has_unknown = false;

    while (steps.pop()) |step| {
        if (is_visited[step.index]) continue;
        is_visited[step.index] = true;
        const own = tree[step.index];
        var parent = step.parent;
        var covered = step.covered;
        var has_children = true;
        if (try wanted(own, covered)) |id| if (!(try is_listed.getOrPut(scratch, id)).found_existing) {
            const element = try elements.get(id);
            // Its text is its value, and for a password it shows how long that is.
            has_children = if (element) |known| !known.is("input") and !known.is("textarea") else true;
            has_unknown = has_unknown or element == null;
            parent = try list.add(try describe(arena, own, id, element), parent);
            covered = if (hasNameFromContent(string(member(member(own, "role"), "value")).?)) try plain(scratch, member(own, "name")) else "";
        };
        if (!has_children) continue;
        const children = items(member(own, "childIds"));
        var index = children.len;
        while (index > 0) {
            index -= 1;
            const child = by_id.get(string(children[index]) orelse continue) orelse continue;
            try steps.append(scratch, .{ .index = child, .parent = parent, .covered = covered });
        }
    }
    const title = if (tree.len > 0) try snapshot.clip(arena, try plain(scratch, member(tree[0], "name")), snapshot.MAX_TEXT_BYTES) else "";
    return .{ .title = title, .nodes = list.nodes.items, .cut = list.cut, .cut_controls = list.cut_controls, .has_unknown = has_unknown };
}

fn isIgnored(node: Value) bool {
    const ignored = member(node, "ignored") orelse return false;
    return ignored == .bool and ignored.bool;
}

/// The id of a node that says something of its own.
fn wanted(node: Value, covered: []const u8) !?i64 {
    if (isIgnored(node)) return null;
    // What styles add has none, and cannot be acted on.
    const id = integer(member(node, "backendDOMNodeId")) orelse return null;
    const role = string(member(member(node, "role"), "value")) orelse return null;
    const name = string(member(member(node, "name"), "value")) orelse "";
    const Skipped = enum { InlineTextBox, LineBreak, LabelText, MenuListPopup };
    if (std.meta.stringToEnum(Skipped, role) != null) return null;
    if (std.mem.eql(u8, role, "StaticText")) {
        const text = std.mem.trim(u8, name, " \t\r\n");
        return if (text.len == 0 or std.mem.find(u8, covered, text) != null) null else id;
    }
    const is_plain = std.mem.eql(u8, role, "generic") or std.mem.eql(u8, role, "none");
    if (is_plain and name.len == 0 and property(node, "focusable") == null) return null;
    return id;
}

fn hasNameFromContent(role: []const u8) bool {
    const Role = enum { button, cell, checkbox, columnheader, gridcell, heading, link, menuitem, menuitemcheckbox, menuitemradio, option, radio, rowheader, @"switch", tab, treeitem };
    return std.meta.stringToEnum(Role, role) != null;
}

const shown_attributes = [_][]const u8{ "href", "type", "placeholder", "id", "data-testid" };

/// Copies all it keeps, because the replies are gone long before the node.
fn describe(arena: Allocator, node: Value, id: i64, element: ?Element) Allocator.Error!Node {
    const role = try plain(arena, member(node, "role"));
    return nodeOf(arena, id, role, try plain(arena, member(node, "name")), try plain(arena, member(node, "value")), try states(arena, node), element);
}

/// Copies the texts, but not `shown_states`. `role` and `name` are as Chromium has them.
/// `element` is null for one that came after the elements were read. Then it is not known
/// whether it is a password, so that its value is left out.
pub fn nodeOf(arena: Allocator, id: i64, role: []const u8, name: []const u8, value: []const u8, shown_states: []const []const u8, element: ?Element) Allocator.Error!Node {
    var attributes: std.ArrayList(Attribute) = .empty;
    if (element) |own| for (shown_attributes) |shown| {
        if (own.attribute(shown)) |text| if (text.len > 0) try attributes.append(arena, .{ .name = shown, .value = try .of(arena, text) });
    };
    const is_open = if (element) |own| !own.isPassword() else false;
    const is_text = std.mem.eql(u8, role, "StaticText");
    return .{
        .id = id,
        .role = if (is_text) "text" else if (std.mem.eql(u8, role, "RootWebArea")) "document" else try arena.dupe(u8, role),
        .name = try .of(arena, if (is_text) name else try onOneLine(arena, name)),
        .value = if (is_open and value.len > 0) try .of(arena, value) else null,
        .states = shown_states,
        .attributes = attributes.items,
    };
}

/// Some versions of Chromium leave the space around the text of a label in the name, and
/// others do not.
pub fn onOneLine(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, name, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

fn states(arena: Allocator, node: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "disabled", "readonly", "required", "focused", "selected", "modal", "busy" }) |name| {
        const value = try plain(arena, property(node, name));
        if (std.mem.eql(u8, value, "true")) try out.append(arena, name);
    }
    // For these it says something as well that they are off, or a level.
    for ([_][]const u8{ "checked", "pressed", "expanded", "invalid", "level" }) |name| {
        const value = try plain(arena, property(node, name));
        if (value.len == 0 or (std.mem.eql(u8, name, "invalid") and std.mem.eql(u8, value, "false"))) continue;
        try out.append(arena, if (std.mem.eql(u8, value, "true")) name else try std.fmt.allocPrint(arena, "{s}={s}", .{ name, value }));
    }
    return out.items;
}

fn property(node: Value, name: []const u8) ?Value {
    for (items(member(node, "properties"))) |own| {
        if (std.mem.eql(u8, string(member(own, "name")) orelse continue, name)) return member(own, "value");
    }
    return null;
}

/// The text of an `AXValue`, or nothing.
fn plain(arena: Allocator, value: ?Value) Allocator.Error![]const u8 {
    return switch (member(value, "value") orelse return "") {
        .string, .number_string => |text| text,
        .bool => |is| if (is) "true" else "false",
        .integer => |number| std.fmt.allocPrint(arena, "{d}", .{number}),
        .float => |number| std.fmt.allocPrint(arena, "{d}", .{number}),
        else => "",
    };
}

pub fn items(value: ?Value) []const Value {
    const own = value orelse return &.{};
    return if (own == .array) own.array.items else &.{};
}

const testing = std.testing;

const TestPage = struct {
    tree: []const u8,
    document: []const u8 = "{\"documents\":[{\"nodes\":{\"nodeName\":[0,1,2],\"backendNodeId\":[1,3,4],\"attributes\":[[],[3,4],[5,6]]}}],\"strings\":[\"#document\",\"INPUT\",\"A\",\"type\",\"password\",\"href\",\"/x\"]}",

    fn list(self: TestPage, arena: Allocator) !Listed {
        const tree = try std.json.parseFromSliceLeaky(Value, arena, self.tree, .{});
        const document = try std.json.parseFromSliceLeaky(Value, arena, self.document, .{});
        return listNodes(.{ .arena = arena, .scratch = arena }, items(tree), try .init(arena, document));
    }
};

test "nodes are joined with their attributes, and passwords stay hidden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const page: TestPage = .{ .tree =
        \\[{"nodeId":"1","ignored":false,"role":{"value":"RootWebArea"},"name":{"value":"Title"},"backendDOMNodeId":1,"childIds":["2"]},
        \\ {"nodeId":"2","ignored":true,"backendDOMNodeId":2,"childIds":["3","5","6","9"]},
        \\ {"nodeId":"3","ignored":false,"role":{"value":"textbox"},"name":{"value":" Secret\n  "},"value":{"value":"hunter2"},"backendDOMNodeId":3,"childIds":["4"],"properties":[{"name":"required","value":{"value":true}},{"name":"invalid","value":{"value":"false"}}]},
        \\ {"nodeId":"4","ignored":false,"role":{"value":"StaticText"},"name":{"value":"*******"},"backendDOMNodeId":30},
        \\ {"nodeId":"5","ignored":false,"role":{"value":"link"},"name":{"value":"a b"},"backendDOMNodeId":4,"childIds":["7","8"],"properties":[{"name":"expanded","value":{"value":false}}]},
        \\ {"nodeId":"6","ignored":false,"role":{"value":"textbox"},"name":{"value":"New"},"value":{"value":"maybe secret"},"backendDOMNodeId":9},
        \\ {"nodeId":"7","ignored":false,"role":{"value":"StaticText"},"name":{"value":"a "},"backendDOMNodeId":5},
        \\ {"nodeId":"8","ignored":false,"role":{"value":"img"},"name":{"value":"b"},"backendDOMNodeId":6},
        \\ {"nodeId":"9","ignored":false,"role":{"value":"StaticText"},"name":{"value":"free"},"childIds":["1"]}]
    };
    const listed = try page.list(arena_state.allocator());
    try testing.expectEqualStrings("Title", listed.title);
    try testing.expectEqual(5, listed.nodes.len);
    const secret = listed.nodes[1];
    try testing.expectEqualStrings("Secret", secret.name.shown);
    try testing.expectEqual(null, secret.value);
    try testing.expectEqual(1, secret.states.len);
    try testing.expectEqualStrings("password", secret.attributes[0].value.shown);
    try testing.expectEqual(1, secret.parent.?);
    const link = listed.nodes[2];
    try testing.expectEqual(3, link.after.?);
    try testing.expectEqualStrings("expanded=false", link.states[0]);
    try testing.expectEqualStrings("/x", link.attributes[0].value.shown);
    try testing.expectEqual(4, listed.nodes[3].parent.?);
    // Its element is not known.
    try testing.expectEqual(null, listed.nodes[4].value);
}

test "what a press is held to is what the element had, and a click also to what it turns around" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name: Text = try .of(arena, "Wrap");
    const box: Detail = .{
        .node = .{ .id = 3, .role = "checkbox", .name = name, .states = &.{ "disabled", "checked=false" } },
        // The attribute only says how the box began.
        .element = .{ .tag = "INPUT", .attributes = &.{ .{ "type", "CheckBox" }, .{ "checked", "" }, .{ "disabled", "" }, .{ "aria-pressed", "false" } } },
    };
    const click = try box.expected(arena, true);
    try testing.expectEqualStrings(
        \\{"attributes":[{"name":"href","value":null},{"name":"type","value":"CheckBox"},{"name":"role","value":null}],"states":[{"name":"disabled","value":""},{"name":"aria-disabled","value":null},{"name":"aria-label","value":null},{"name":"aria-checked","value":null},{"name":"aria-pressed","value":"false"},{"name":"aria-expanded","value":null}],"checked":false}
    , try std.json.Stringify.valueAlloc(arena, click, .{}));
    const key = try box.expected(arena, false);
    try testing.expectEqual(3, key.states.len);
    try testing.expectEqual(null, key.checked);
    // Only a real box has the state that the page can be asked for.
    const other: Detail = .{ .node = .{ .id = 4, .role = "switch", .name = name, .states = &.{"checked"} }, .element = .{ .tag = "DIV", .attributes = &.{.{ "aria-checked", "true" }} } };
    try testing.expectEqual(true, other.isChecked());
    try testing.expectEqual(null, (try other.expected(arena, true)).checked);
    const mixed: Detail = .{ .node = .{ .id = 5, .role = "checkbox", .name = name, .states = &.{"checked=mixed"} }, .element = box.element };
    try testing.expectEqual(null, (try mixed.expected(arena, true)).checked);
}

test "a page that is too long is cut at its end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree: std.Io.Writer.Allocating = .init(arena);
    try tree.writer.writeAll("[{\"nodeId\":\"1\",\"role\":{\"value\":\"RootWebArea\"},\"backendDOMNodeId\":1,\"childIds\":[");
    const count = snapshot.MAX_NODES + 7;
    for (2..count + 1) |id| try tree.writer.print("{s}\"{d}\"", .{ if (id == 2) "" else ",", id });
    try tree.writer.writeAll("]}");
    for (2..count + 1) |id| try tree.writer.print(",{{\"nodeId\":\"{d}\",\"role\":{{\"value\":\"button\"}},\"name\":{{\"value\":\"Go\"}},\"backendDOMNodeId\":{d},\"childIds\":[\"t{d}\"]}}", .{ id, id, id });
    // They say nothing that is not in the names, so that they do not count.
    for (2..count + 1) |id| try tree.writer.print(",{{\"nodeId\":\"t{d}\",\"role\":{{\"value\":\"StaticText\"}},\"name\":{{\"value\":\"Go\"}},\"backendDOMNodeId\":{d}}}", .{ id, 10 * count + id });
    try tree.writer.writeByte(']');
    const listed = try (TestPage{ .tree = tree.written() }).list(arena);
    try testing.expectEqual(snapshot.MAX_NODES, listed.nodes.len);
    try testing.expectEqual(7, listed.cut);
    try testing.expectEqual(@as(i64, snapshot.MAX_NODES) - 1, listed.nodes[listed.nodes.len - 1].after.?);
}
