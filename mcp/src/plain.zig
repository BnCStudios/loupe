//! Lists a page of plain HTML from `DOMSnapshot.captureSnapshot` alone. Chromium needs many
//! times longer for its accessibility tree.
//!
//! The nodes have to be exactly those of the tree, because an action compares what was seen
//! with what the tree says of one node. So this knows only a part of HTML, and gives up on
//! a page with anything else in it. All rules here are what Chromium was seen to do, and
//! `tests/plain_test.zig` holds them to it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const loupe = @import("loupe");
const member = loupe.connection.member;
const string = loupe.connection.string;
const integer = loupe.connection.integer;
const observe = @import("observe.zig");
const Element = observe.Element;
const items = observe.items;
const snapshot = @import("snapshot.zig");
const Node = snapshot.Node;

/// `NotPlain` is no failure. The page is only for the accessibility tree.
const Error = error{ NotPlain, OutOfMemory };

/// Chromium looks only at so many nodes for the name of one, about 100.
const MAX_NAME_ROWS: usize = 60;
const MAX_DEPTH: usize = 200;
/// Most elements that `question` asks for.
const MAX_ASKED: usize = 1_000;
/// Most nodes that are asked for listeners, one after the other.
const MAX_LISTENING: usize = 8;

/// The styles to ask for, in the order of `Style`.
pub const styles = [_][]const u8{ "display", "visibility", "white-space-collapse", "float", "position", "content-visibility", "interactivity", "reading-flow", "direction" };
const Style = enum { display, visibility, white_space, float, position, content_visibility, interactivity, reading_flow, direction };

const Tag = enum {
    HTML,
    HEAD,
    BODY,
    TITLE,
    META,
    LINK,
    BASE,
    STYLE,
    SCRIPT,
    NOSCRIPT,
    DIV,
    SPAN,
    P,
    B,
    I,
    U,
    SMALL,
    STRONG,
    EM,
    CODE,
    BR,
    HR,
    H1,
    H2,
    H3,
    H4,
    H5,
    H6,
    SECTION,
    ARTICLE,
    NAV,
    MAIN,
    ASIDE,
    HEADER,
    FOOTER,
    UL,
    OL,
    LI,
    TABLE,
    THEAD,
    TBODY,
    TR,
    TH,
    TD,
    A,
    BUTTON,
    IMG,
    FORM,
    LABEL,
    INPUT,
    TEXTAREA,
    SELECT,
    OPTION,

    /// What is not shown whatever the page is like, unless it wants it to be.
    fn isMeta(self: Tag) bool {
        return switch (self) {
            .HEAD, .TITLE, .META, .LINK, .BASE, .STYLE, .SCRIPT, .NOSCRIPT => true,
            else => false,
        };
    }

    fn isControl(self: Tag) bool {
        return switch (self) {
            .BUTTON, .INPUT, .TEXTAREA, .SELECT => true,
            else => false,
        };
    }

    fn level(self: Tag) ?u8 {
        return switch (self) {
            .H1, .H2, .H3, .H4, .H5, .H6 => @intCast(@backingInt(self) - @backingInt(Tag.H1) + 1),
            else => null,
        };
    }
};

/// A script whose value says whether the page has an element that is not known here. Then
/// nothing has to be tried.
pub const sniff = sniff: {
    @setEvalBranchQuota(20_000);
    var text: []const u8 = "document.querySelector(\":not(";
    for (@typeInfo(Tag).@"enum".field_names, 0..) |name, index| {
        var lower: [name.len]u8 = undefined;
        text = text ++ (if (index == 0) "" else ",") ++ std.ascii.lowerString(&lower, name);
    }
    break :sniff text ++ ")\") !== null";
};

/// How an element takes part in the lines of text around it.
const Flow = enum { @"inline", atom, block };

const Row = struct {
    kind: enum { other, text, element, marker },
    tag: Tag = .HTML,
    id: i64,
    parent: usize,
    /// The row after all that is in this one.
    end: usize,
    /// The place in the layout, if there is one.
    layout: ?usize = null,
    /// For a text what it shows, with its spaces collapsed.
    text: []const u8 = "",
    /// Of a text that is only a space: whether another space came right after it.
    has_more: bool = false,
    attributes: []const [2][]const u8 = &.{},
    /// Which of all elements this is.
    number: u32 = 0,
    /// The one label of a control.
    label: ?usize = null,

    fn element(self: Row) Element {
        return .{ .tag = @tagName(self.tag), .attributes = self.attributes };
    }

    fn attribute(self: Row, name: []const u8) ?[]const u8 {
        return self.element().attribute(name);
    }
};

/// What the snapshot does not say. See `Plain.question`.
pub const State = struct {
    has_focus: bool,
    /// The number of the focused element.
    focused: ?u32,
};

pub const Plain = struct {
    arena: Allocator,
    strings: []const Value,
    rows: []Row,
    title: []const u8,
    layout_styles: []const Value,
    layout_texts: []const Value,
    /// By row.
    values: std.array_hash_map.Auto(usize, []const u8) = .empty,
    checked: std.array_hash_map.Auto(usize, void) = .empty,
    selected: std.array_hash_map.Auto(usize, void) = .empty,
    ids: std.StringArrayHashMapUnmanaged(usize) = .empty,
    element_count: u32 = 0,
    /// Elements that are not in the layout. They can still be in the tree if they only
    /// have no box.
    asked: std.ArrayList(u32) = .empty,
    /// Nodes that say nothing. Chromium leaves them out only if nothing listens to them,
    /// so that is to be asked. Then they are not listed.
    silent: std.ArrayList(i64) = .empty,
    /// The last string that was fine for each of the styles that have to be as usual.
    usual: [std.enums.values(Style).len]i64 = @splat(-1),
    state: State = .{ .has_focus = false, .focused = null },
    list: *observe.List = undefined,

    /// Null if the page is not plain. All is in `arena`, and points into `reply`.
    pub fn init(arena: Allocator, reply: Value) Allocator.Error!?Plain {
        return read(arena, reply) catch |err| switch (err) {
            error.NotPlain => null,
            error.OutOfMemory => |e| e,
        };
    }

    fn read(arena: Allocator, reply: Value) Error!Plain {
        const documents = items(member(reply, "documents"));
        if (documents.len != 1) return error.NotPlain;
        const nodes = member(documents[0], "nodes");
        const layout = member(documents[0], "layout");
        for ([_][]const u8{ "shadowRootType", "contentDocumentIndex" }) |name| if (items(member(member(nodes, name), "index")).len > 0) return error.NotPlain;
        const parents = items(member(nodes, "parentIndex"));
        const types = items(member(nodes, "nodeType"));
        const names = items(member(nodes, "nodeName"));
        const texts = items(member(nodes, "nodeValue"));
        const ids = items(member(nodes, "backendNodeId"));
        const attributes = items(member(nodes, "attributes"));
        for ([_]usize{ types.len, names.len, texts.len, ids.len, attributes.len }) |len| if (len != parents.len or len == 0) return error.NotPlain;
        var self: Plain = .{
            .arena = arena,
            .strings = items(member(reply, "strings")),
            .rows = try arena.alloc(Row, parents.len),
            .title = "",
            .layout_styles = items(member(layout, "styles")),
            .layout_texts = items(member(layout, "text")),
        };
        self.title = self.textAt(member(documents[0], "title") orelse return error.NotPlain);
        for (self.rows, 0..) |*row, index| {
            const parent = if (index == 0) 0 else std.math.cast(usize, integer(parents[index]) orelse -1) orelse return error.NotPlain;
            if (index > 0 and parent >= index) return error.NotPlain;
            row.* = .{ .kind = .other, .id = integer(ids[index]) orelse return error.NotPlain, .parent = parent, .end = index + 1 };
            switch (integer(types[index]) orelse 0) {
                3 => {
                    row.kind = .text;
                    row.text = self.textAt(texts[index]);
                },
                1 => row.kind = .element,
                // Comments, the doctype, and the document.
                8, 10 => {},
                9 => if (index != 0) return error.NotPlain,
                else => return error.NotPlain,
            }
        }
        var index = self.rows.len;
        while (index > 1) {
            index -= 1;
            const parent = &self.rows[self.rows[index].parent];
            parent.end = @max(parent.end, self.rows[index].end);
        }
        const pseudos = items(member(member(nodes, "pseudoType"), "index"));
        const kinds = items(member(member(nodes, "pseudoType"), "value"));
        if (pseudos.len != kinds.len) return error.NotPlain;
        for (pseudos, kinds) |row, kind| {
            const at = try self.rowAt(row);
            if (!std.mem.eql(u8, self.textAt(kind), "marker")) return error.NotPlain;
            self.rows[at].kind = .marker;
        }
        for (self.rows, 0..) |*row, at| if (row.kind == .element) {
            row.tag = std.meta.stringToEnum(Tag, self.textAt(names[at])) orelse return error.NotPlain;
            row.number = self.element_count;
            self.element_count += 1;
            row.attributes = try self.attributesOf(attributes[at]);
        };
        try self.readLayout(items(member(layout, "nodeIndex")));
        for ([_][]const u8{ "inputValue", "textValue" }) |name| {
            const column = member(nodes, name);
            const own = items(member(column, "value"));
            const at = items(member(column, "index"));
            if (at.len != own.len) return error.NotPlain;
            for (at, own) |row, text| try self.values.put(arena, try self.rowAt(row), self.textAt(text));
        }
        for (items(member(member(nodes, "inputChecked"), "index"))) |row| try self.checked.put(arena, try self.rowAt(row), {});
        for (items(member(member(nodes, "optionSelected"), "index"))) |row| try self.selected.put(arena, try self.rowAt(row), {});
        try self.readElements();
        // The document is not in a line.
        var line: Line = .{};
        try self.flow(0, &line, 0);
        return self;
    }

    fn textAt(self: Plain, index: Value) []const u8 {
        const at = std.math.cast(usize, integer(index) orelse return "") orelse return "";
        return if (at < self.strings.len) string(self.strings[at]) orelse "" else "";
    }

    fn rowAt(self: Plain, index: Value) Error!usize {
        const at = std.math.cast(usize, integer(index) orelse -1) orelse return error.NotPlain;
        return if (at < self.rows.len) at else error.NotPlain;
    }

    fn attributesOf(self: Plain, own: Value) Allocator.Error![]const [2][]const u8 {
        const flat = items(own);
        if (flat.len < 2) return &.{};
        const out = try self.arena.alloc([2][]const u8, flat.len / 2);
        for (out, 0..) |*to, index| to.* = .{ self.textAt(flat[index * 2]), self.textAt(flat[index * 2 + 1]) };
        return out;
    }

    fn readLayout(self: *Plain, own: []const Value) Error!void {
        if (own.len != self.layout_styles.len or own.len != self.layout_texts.len) return error.NotPlain;
        for (own, 0..) |index, at| {
            const row = &self.rows[try self.rowAt(index)];
            if (row.kind == .marker) {
                // First its box, then its text. One with a picture has another form.
                if (row.layout == null) row.layout = at else if (row.text.len == 0) row.text = self.textAt(self.layout_texts[at]) else return error.NotPlain;
                continue;
            }
            // The first letter of a text can be apart from it.
            if (row.layout != null) return error.NotPlain;
            row.layout = at;
            if (row.kind == .text) row.text = self.textAt(self.layout_texts[at]);
            if (row.kind == .other) continue;
            if (self.rows[row.parent].layout == null and row.parent != 0) return error.NotPlain;
            const given = items(self.layout_styles[at]);
            if (given.len != styles.len) return error.NotPlain;
            inline for (.{ .{ Style.content_visibility, "visible" }, .{ Style.interactivity, "auto" }, .{ Style.reading_flow, "normal" }, .{ Style.direction, "ltr" } }) |usual| {
                const column = @backingInt(usual[0]);
                const value = integer(given[column]) orelse return error.NotPlain;
                if (value != self.usual[column]) {
                    const text = self.textAt(given[column]);
                    // Empty is what an older Chromium says of a style that it does not have.
                    if (!std.mem.eql(u8, text, usual[1]) and text.len > 0) return error.NotPlain;
                    self.usual[column] = value;
                }
            }
        }
    }

    fn style(self: Plain, row: Row, name: Style) []const u8 {
        return self.textAt(items(self.layout_styles[row.layout.?])[@backingInt(name)]);
    }

    fn isVisible(self: Plain, row: Row) bool {
        return std.mem.eql(u8, self.style(row, .visibility), "visible");
    }

    /// Finds ids and labels, and checks that nothing is there that is not known.
    fn readElements(self: *Plain) Error!void {
        var index: usize = 1;
        var skipped_to: usize = 0;
        while (index < self.rows.len) : (index += 1) {
            const row = &self.rows[index];
            if (row.kind == .text and row.layout == null and index >= skipped_to and !isBlank(row.text) and self.rows[row.parent].tag != .TEXTAREA) return error.NotPlain;
            if (row.kind != .element) continue;
            if (row.attribute("id")) |id| {
                const own = try self.ids.getOrPut(self.arena, id);
                if (!own.found_existing) own.value_ptr.* = index;
            }
            // What is not shown can still take others in.
            if (row.attribute("aria-owns") != null) return error.NotPlain;
            if (index < skipped_to) continue;
            if (row.layout == null) {
                skipped_to = row.end;
                if (!row.tag.isMeta() and row.tag != .OPTION) {
                    if (self.asked.items.len == MAX_ASKED) return error.NotPlain;
                    try self.asked.append(self.arena, row.number);
                }
                // Those of a select are read with it.
                if (row.tag == .OPTION and self.rows[row.parent].tag != .SELECT) return error.NotPlain;
                continue;
            }
            for (row.attributes) |own| if (!isKnown(row.tag, own[0], own[1])) return error.NotPlain;
            if (row.tag.isMeta()) return error.NotPlain;
            if (row.tag == .TBODY or (row.tag == .P and !self.hasLayoutInside(index))) {
                // One with an id is always listed, and others if something listens to them.
                if (row.attribute("id")) |id| {
                    if (id.len == 0) return error.NotPlain;
                } else {
                    if (self.silent.items.len == MAX_LISTENING) return error.NotPlain;
                    try self.silent.append(self.arena, row.id);
                }
            }
            if (!self.isVisible(row.*)) for (self.rows[index + 1 .. row.end]) |inner| {
                if (inner.layout != null and inner.kind != .marker and self.isVisible(inner)) return error.NotPlain;
            };
        }
        for (self.rows, 0..) |row, at| if (row.kind == .element and row.tag == .LABEL) try self.joinLabel(at);
    }

    fn joinLabel(self: *Plain, at: usize) Error!void {
        const row = self.rows[at];
        const own = for (self.rows[at + 1 .. row.end], at + 1..) |inner, index| {
            if (inner.kind == .element and inner.tag.isControl()) break index;
        } else null;
        const target = if (row.attribute("for")) |id| self.ids.get(id) orelse return if (own != null) error.NotPlain else {} else own orelse return;
        if (own != null and own != target) return error.NotPlain;
        const control = &self.rows[target];
        // A label that is not shown can still be a name.
        if (control.layout == null) return if (row.layout == null) {} else error.NotPlain;
        if (row.layout == null or !self.isVisible(row) or !self.isVisible(control.*)) return error.NotPlain;
        if (control.label != null or control.kind != .element) return error.NotPlain;
        switch (control.tag) {
            .INPUT, .TEXTAREA, .SELECT => {},
            else => return error.NotPlain,
        }
        control.label = at;
    }

    const Line = struct {
        /// Whether a space here would not be seen.
        is_after_space: bool = true,
        /// The text whose last space goes if the line ends here.
        last: ?usize = null,
    };

    fn flowOf(self: Plain, row: Row) Error!Flow {
        const Display = enum { @"inline", @"inline-block", @"inline-flex", @"inline-grid", block, flex, grid, @"flow-root", @"list-item", table, @"table-row-group", @"table-header-group", @"table-row", @"table-cell" };
        const display = std.meta.stringToEnum(Display, self.style(row, .display)) orelse return error.NotPlain;
        const is_table = switch (row.tag) {
            .TABLE => display == .table,
            .THEAD => display == .@"table-header-group",
            .TBODY => display == .@"table-row-group",
            .TR => display == .@"table-row",
            .TH, .TD => display == .@"table-cell",
            else => switch (display) {
                .table, .@"table-row-group", .@"table-header-group", .@"table-row", .@"table-cell" => return error.NotPlain,
                else => true,
            },
        };
        if (!is_table) return error.NotPlain;
        return switch (display) {
            .@"inline" => if (row.tag == .IMG) .atom else .@"inline",
            .@"inline-block", .@"inline-flex", .@"inline-grid" => .atom,
            else => .block,
        };
    }

    /// Collapses the spaces of what is in `at`, as the lines of the page show them.
    fn flow(self: *Plain, at: usize, line: *Line, depth: usize) Error!void {
        if (depth > MAX_DEPTH) return error.NotPlain;
        // There each text between two elements has a box of its own.
        const has_items = self.rows[at].kind == .element and switch (std.meta.stringToEnum(enum { flex, grid, @"inline-flex", @"inline-grid", other }, self.style(self.rows[at], .display)) orelse .other) {
            .flex, .grid, .@"inline-flex", .@"inline-grid" => true,
            .other => false,
        };
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const row = &self.rows[index];
            if (row.layout == null) continue;
            switch (row.kind) {
                .other, .marker => continue,
                .text => {
                    try self.collapse(index, line);
                    continue;
                },
                .element => {},
            }
            if (row.tag == .BR) {
                if (!std.mem.eql(u8, self.style(row.*, .white_space), "collapse")) return error.NotPlain;
                self.endLine(line);
                continue;
            }
            const own_flow = try self.flowOf(row.*);
            const is_apart = !std.mem.eql(u8, self.style(row.*, .float), "none") or switch (std.meta.stringToEnum(enum { static, relative, sticky, absolute, fixed }, self.style(row.*, .position)) orelse return error.NotPlain) {
                .static, .relative, .sticky => false,
                .absolute, .fixed => true,
            };
            if (own_flow == .@"inline" and !is_apart) {
                try self.flow(index, line, depth + 1);
                continue;
            }
            var inner: Line = .{};
            if ((own_flow == .block and !is_apart) or has_items) self.endLine(line);
            switch (row.tag) {
                .INPUT, .TEXTAREA, .SELECT, .IMG => {},
                else => try self.flow(index, &inner, depth + 1),
            }
            self.endLine(&inner);
            if (own_flow == .atom and !is_apart) line.* = .{ .is_after_space = false };
        }
    }

    fn endLine(self: *Plain, line: *Line) void {
        if (line.last) |last| {
            const text = &self.rows[last].text;
            text.* = text.*[0 .. text.len - 1];
        }
        line.* = .{};
    }

    fn collapse(self: *Plain, at: usize, line: *Line) Error!void {
        const row = &self.rows[at];
        const text = row.text;
        if (text.len == 0) return;
        var is_clean = !isSpace(text[0]) and !isSpace(text[text.len - 1]);
        var has_break = false;
        for (text, 0..) |byte, index| {
            if (byte < ' ' and byte != '\n' and byte != '\t') return error.NotPlain;
            if (byte == '\n') has_break = true;
            if (byte < ' ' or (byte == ' ' and index + 1 < text.len and isSpace(text[index + 1]))) is_clean = false;
        }
        if (is_clean) {
            line.* = .{ .is_after_space = false };
            return;
        }
        if (!std.mem.eql(u8, self.style(row.*, .white_space), "collapse")) return error.NotPlain;
        // A break next to a space without width goes away.
        if (has_break and std.mem.find(u8, text, "\u{200b}") != null) return error.NotPlain;
        var out: std.ArrayList(u8) = try .initCapacity(self.arena, text.len);
        for (text) |byte| {
            if (!isSpace(byte)) {
                out.appendAssumeCapacity(byte);
            } else if (if (out.items.len == 0) !line.is_after_space else out.items[out.items.len - 1] != ' ') {
                out.appendAssumeCapacity(' ');
            }
        }
        row.text = out.items;
        if (line.last) |last| if (isSpace(text[0]) and isBlank(self.rows[last].text)) {
            self.rows[last].has_more = true;
        };
        if (out.items.len == 0) return;
        const has_space = out.items[out.items.len - 1] == ' ';
        line.* = .{ .is_after_space = has_space, .last = if (has_space) at else null };
    }

    /// A script that says what the snapshot does not. Its value is for `answer`.
    pub fn question(self: Plain) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena,
            \\((asked) => {{
            \\  const all = document.getElementsByTagName("*"), active = document.activeElement;
            \\  const isShown = active !== null && active !== document.body && active !== document.documentElement;
            \\  const isWrong = (own) => !own.validity.valueMissing || own.validity.customError || own.value !== "" || ["checkbox", "radio", "select-one"].includes(own.type);
            \\  const isOdd = document.designMode !== "off" || document.fullscreenElement !== null
            \\    || document.querySelector("input[type=checkbox i]:indeterminate") !== null
            \\    || [...document.querySelectorAll("input:invalid, textarea:invalid, select:invalid")].some(isWrong)
            \\    || [...document.querySelectorAll("select, option")].some((own) => {{
            \\      const style = getComputedStyle(own);
            \\      return style.appearance === "base-select" || style.textTransform !== "none" || (own.localName === "option" && (style.display === "none" || style.visibility !== "visible"));
            \\    }})
            \\    || asked.some((index) => all[index] === undefined || getComputedStyle(all[index]).display !== "none");
            \\  return [isOdd, all.length, document.hasFocus(), isShown ? Array.prototype.indexOf.call(all, active) : -1];
            \\}})({f})
        , .{std.json.fmt(self.asked.items, .{})});
    }

    /// Takes the value of `question`. Returns false if the page is not plain, or is not the
    /// one of the snapshot any more.
    pub fn answer(self: *Plain, reply: Value) bool {
        const own = items(reply);
        if (own.len != 4 or own[0] != .bool or own[0].bool or own[2] != .bool) return false;
        if (integer(own[1]) != self.element_count) return false;
        const focused = integer(own[3]) orelse return false;
        self.state = .{ .has_focus = own[2].bool, .focused = if (focused < 0) null else std.math.cast(u32, focused) orelse return false };
        return true;
    }

    /// Puts the nodes into `list`. Returns false if the page is not plain, and then there
    /// can be some already.
    pub fn listTo(self: *Plain, list: *observe.List) Allocator.Error!bool {
        self.list = list;
        self.visitAll() catch |err| switch (err) {
            error.NotPlain => return false,
            error.OutOfMemory => |e| return e,
        };
        return true;
    }

    fn visitAll(self: *Plain) Error!void {
        if (self.state.focused) |number| {
            const row = for (self.rows) |row| {
                if (row.kind == .element and row.number == number) break row;
            } else return error.NotPlain;
            switch (row.tag) {
                .A, .BUTTON, .INPUT, .TEXTAREA => {},
                // An open list of options is in the tree as well.
                else => return error.NotPlain,
            }
            if (row.layout == null or !self.isVisible(row) or row.attribute("disabled") != null) return error.NotPlain;
        }
        const top = try self.add(0, null, .{ .role = "RootWebArea", .name = self.title, .states = if (self.state.has_focus) &.{"focused"} else &.{} });
        try self.visitChildren(0, .{ .parent = top });
    }

    const Place = struct {
        /// The listed node above, as an index into the list.
        parent: ?usize,
        /// What the name above says already.
        covered: []const u8 = "",
        lists: u32 = 0,
        is_in_control: bool = false,
    };

    const Shown = struct {
        role: []const u8,
        name: []const u8 = "",
        value: []const u8 = "",
        states: []const []const u8 = &.{},
    };

    fn add(self: *Plain, at: usize, parent: ?usize, shown: Shown) Error!?usize {
        const row = self.rows[at];
        const list = self.list;
        if (list.is_full) {
            // Without its texts, which nobody sees.
            const counted: Node = .{ .id = row.id, .role = shown.role, .name = .{ .shown = "", .digest = undefined } };
            list.cut += 1;
            if (counted.isControl()) list.cut_controls += 1;
            return parent;
        }
        const states = try list.arena.alloc([]const u8, shown.states.len);
        for (states, shown.states) |*to, own| to.* = try list.arena.dupe(u8, own);
        const element: Element = if (row.kind == .element) row.element() else .{ .tag = "", .attributes = &.{} };
        return try list.add(try observe.nodeOf(list.arena, row.id, shown.role, shown.name, shown.value, states, element), parent);
    }

    fn visitChildren(self: *Plain, at: usize, place: Place) Error!void {
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const row = self.rows[index];
            if (row.layout == null) continue;
            switch (row.kind) {
                .other => {},
                .text => if (self.isVisible(row)) {
                    const text = std.mem.trim(u8, row.text, " \t\r\n");
                    if (text.len > 0 and std.mem.find(u8, place.covered, text) == null) _ = try self.add(index, place.parent, .{ .role = "StaticText", .name = row.text });
                },
                // That of a list item is listed with it.
                .marker => if (self.rows[at].tag != .LI) return error.NotPlain,
                .element => if (self.isVisible(row)) try self.visit(index, place),
            }
        }
    }

    fn visit(self: *Plain, at: usize, place: Place) Error!void {
        const row = self.rows[at];
        var inner = place;
        const label = row.attribute("aria-label");
        if (label) |text| if (isBlank(text)) return error.NotPlain;
        switch (row.tag) {
            .HTML => if (row.parent != 0) return error.NotPlain,
            .BODY => if (self.rows[row.parent].tag != .HTML) return error.NotPlain,
            .DIV, .SPAN, .P => {
                const role = row.attribute("role");
                if (role) |name| {
                    // Of which that is the name, in some way.
                    if (row.attribute("title") != null) return error.NotPlain;
                    inner = .{ .parent = try self.add(at, place.parent, .{ .role = name }) };
                    inner.lists = place.lists;
                } else if (row.tag == .P and !self.hasLayoutInside(at) and row.attribute("id") == null) {
                    // It is left out, but not with a title or a role.
                    for (row.attributes) |own| {
                        if (std.meta.stringToEnum(enum { class, style }, own[0]) == null and !std.mem.startsWith(u8, own[0], "data-")) return error.NotPlain;
                    }
                } else if (row.tag == .P) {
                    // It is also left out if it has more than lines in it, which only a
                    // script can bring about.
                    if (!std.mem.eql(u8, self.style(row, .display), "block")) return error.NotPlain;
                    for (self.rows[at + 1 .. row.end]) |own| {
                        if (own.kind == .element and own.layout != null and own.tag != .BR and try self.flowOf(own) == .block) return error.NotPlain;
                    }
                    inner.parent = try self.add(at, place.parent, .{ .role = "paragraph" });
                    inner.covered = "";
                }
            },
            .B, .I, .U, .SMALL, .LABEL => {},
            .STRONG => inner = try self.group(at, place, "strong"),
            .EM => inner = try self.group(at, place, "emphasis"),
            .CODE => inner = try self.group(at, place, "code"),
            .BR => return,
            .HR => {
                if (row.end != at + 1) return error.NotPlain;
                _ = try self.add(at, place.parent, .{ .role = "separator" });
            },
            .H1, .H2, .H3, .H4, .H5, .H6 => {
                const name = try self.nameFromContent(at);
                if (row.attribute("title") != null and isBlank(name)) return error.NotPlain;
                inner.parent = try self.add(at, place.parent, .{ .role = "heading", .name = name, .states = &.{try std.fmt.allocPrint(self.arena, "level={d}", .{row.tag.level().?})} });
                inner.covered = name;
            },
            .SECTION => if (label) |name| {
                inner.parent = try self.add(at, place.parent, .{ .role = "region", .name = name });
                inner.covered = "";
            },
            .ARTICLE => inner = try self.group(at, place, "article"),
            .NAV => inner = try self.group(at, place, "navigation"),
            .MAIN => inner = try self.group(at, place, "main"),
            .FORM => inner = try self.group(at, place, "form"),
            .ASIDE, .HEADER, .FOOTER => {
                // They are something else in a part of the page.
                var above = row.parent;
                while (above != 0) : (above = self.rows[above].parent) switch (self.rows[above].tag) {
                    .HTML, .BODY, .DIV => {},
                    else => return error.NotPlain,
                };
                inner = try self.group(at, place, switch (row.tag) {
                    .ASIDE => "complementary",
                    .HEADER => "banner",
                    else => "contentinfo",
                });
            },
            .UL, .OL => {
                try self.expectOnly(at, &.{.LI});
                inner = try self.group(at, place, "list");
                inner.lists += 1;
            },
            .LI => return self.visitItem(at, place),
            .TABLE => return self.visitTable(at, place),
            .THEAD, .TBODY, .TR, .TH, .TD, .OPTION => return error.NotPlain,
            .A, .BUTTON => {
                if (place.is_in_control or row.label != null) return error.NotPlain;
                if (row.tag == .A and row.attribute("href") == null) return error.NotPlain;
                const name = label orelse try self.nameFromContent(at);
                if (row.attribute("title") != null and isBlank(name)) return error.NotPlain;
                inner.parent = try self.add(at, place.parent, .{ .role = if (row.tag == .A) "link" else "button", .name = name, .states = try self.statesOf(at) });
                inner.covered = name;
                inner.is_in_control = true;
            },
            .IMG => {
                const text = row.attribute("alt") orelse return error.NotPlain;
                if (isBlank(text)) return error.NotPlain;
                _ = try self.add(at, place.parent, .{ .role = "image", .name = text });
                return;
            },
            .INPUT, .TEXTAREA => return self.visitField(at, place),
            .SELECT => return self.visitSelect(at, place),
            .HEAD, .TITLE, .META, .LINK, .BASE, .STYLE, .SCRIPT, .NOSCRIPT => return error.NotPlain,
        }
        return self.visitChildren(at, inner);
    }

    /// Lists a node that has a name only if it is given one.
    fn group(self: *Plain, at: usize, place: Place, role: []const u8) Error!Place {
        var inner = place;
        inner.parent = try self.add(at, place.parent, .{ .role = role, .name = self.rows[at].attribute("aria-label") orelse "" });
        inner.covered = "";
        return inner;
    }

    fn hasLayoutInside(self: Plain, at: usize) bool {
        for (self.rows[at + 1 .. self.rows[at].end]) |row| if (row.layout != null) return true;
        return false;
    }

    /// Fails if another element is right in `at`, or a text to be seen.
    fn expectOnly(self: Plain, at: usize, tags: []const Tag) Error!void {
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const row = self.rows[index];
            if (row.layout == null or row.kind == .other) continue;
            if (row.kind == .text and isBlank(row.text)) continue;
            if (row.kind != .element or std.mem.findScalar(Tag, tags, row.tag) == null) return error.NotPlain;
        }
    }

    fn visitItem(self: *Plain, at: usize, place: Place) Error!void {
        switch (self.rows[self.rows[at].parent].tag) {
            .UL, .OL => {},
            else => return error.NotPlain,
        }
        const row = self.rows[at];
        var inner = place;
        inner.covered = "";
        inner.parent = try self.add(at, place.parent, .{ .role = "listitem", .states = &.{try std.fmt.allocPrint(self.arena, "level={d}", .{place.lists})} });
        var index = at + 1;
        while (index < row.end) : (index = self.rows[index].end) {
            const marker = self.rows[index];
            if (marker.kind != .marker) continue;
            if (marker.layout == null or marker.text.len == 0 or !self.isVisible(marker)) return error.NotPlain;
            _ = try self.add(index, inner.parent, .{ .role = "ListMarker", .name = marker.text });
            // It comes before all else.
            if (index != at + 1) return error.NotPlain;
        }
        return self.visitChildren(at, inner);
    }

    /// Chromium takes some tables for a means of layout. One with headers never is.
    fn visitTable(self: *Plain, at: usize, place: Place) Error!void {
        try self.expectOnly(at, &.{ .THEAD, .TBODY });
        const inner = try self.group(at, place, "table");
        var cells: usize = 0;
        var parts: usize = 0;
        var has_head = false;
        var has_header = false;
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const part = self.rows[index];
            if (part.layout == null or part.kind != .element) continue;
            if (!self.isVisible(part)) return error.NotPlain;
            if (part.tag == .THEAD) {
                if (parts > 0) return error.NotPlain;
                has_head = true;
                has_header = true;
            } else if (parts > @intFromBool(has_head)) return error.NotPlain;
            parts += 1;
            try self.expectOnly(index, &.{.TR});
            var own = inner;
            if (part.tag == .THEAD or part.attribute("id") != null) own = try self.group(index, inner, "rowgroup");
            var at_row = index + 1;
            while (at_row < part.end) : (at_row = self.rows[at_row].end) {
                const row = self.rows[at_row];
                if (row.layout == null or row.kind != .element) continue;
                if (!self.isVisible(row)) return error.NotPlain;
                const has_own = try self.visitTableRow(at_row, own, &cells);
                // The header has to be in the first row.
                if (cells > 0) has_header = has_header or has_own;
                if (!has_header) return error.NotPlain;
            }
        }
        if (cells < 2) return error.NotPlain;
    }

    /// Returns whether it has a header.
    fn visitTableRow(self: *Plain, at: usize, place: Place, count: *usize) Error!bool {
        try self.expectOnly(at, &.{ .TH, .TD });
        const inner = try self.group(at, place, "row");
        var cells: std.ArrayList(usize) = .empty;
        var headers: usize = 0;
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const cell = self.rows[index];
            if (cell.kind != .element) continue;
            // Next to a hidden one a header may be another kind.
            if (cell.layout == null or !self.isVisible(cell)) return error.NotPlain;
            if (cell.tag == .TH) headers += 1;
            try cells.append(self.arena, index);
        }
        // Either all are headers, or the first one is that of the row.
        if (headers > 0 and headers < cells.items.len) {
            if (headers > 1 or self.rows[cells.items[0]].tag != .TH or !self.hasLayoutInside(cells.items[1])) return error.NotPlain;
        }
        count.* += cells.items.len;
        for (cells.items) |cell| {
            const row = self.rows[cell];
            const scope = row.attribute("scope");
            const role = if (row.tag == .TD)
                "cell"
            else if (scope) |own|
                (if (std.mem.eql(u8, own, "col")) "columnheader" else "rowheader")
            else if (headers == cells.items.len) "columnheader" else "rowheader";
            const name = try self.nameFromContent(cell);
            var own = inner;
            own.parent = try self.add(cell, inner.parent, .{ .role = role, .name = name });
            own.covered = name;
            try self.visitChildren(cell, own);
        }
        return headers > 0;
    }

    fn statesOf(self: *Plain, at: usize) Error![]const []const u8 {
        const row = self.rows[at];
        var out: std.ArrayList([]const u8) = .empty;
        if (row.attribute("disabled") != null) try out.append(self.arena, "disabled");
        const is_text = row.tag == .TEXTAREA or (row.tag == .INPUT and self.kindOf(row) == .text);
        if (row.attribute("readonly") != null) try out.append(self.arena, if (is_text) "readonly" else return error.NotPlain);
        // Chromium does not say it of a search field.
        if (row.attribute("required") != null) try out.append(self.arena, if (is_text and !std.mem.eql(u8, row.attribute("type") orelse "", "search")) "required" else return error.NotPlain);
        if (self.state.focused == row.number) try out.append(self.arena, "focused");
        if (row.tag == .INPUT and self.kindOf(row) == .box) try out.append(self.arena, if (self.checked.contains(at)) "checked" else "checked=false");
        for ([_][]const u8{ "aria-pressed", "aria-expanded" }) |name| if (row.attribute(name)) |value| {
            try out.append(self.arena, if (std.mem.eql(u8, value, "true")) name["aria-".len..] else try std.fmt.allocPrint(self.arena, "{s}=false", .{name["aria-".len..]}));
        };
        return out.items;
    }

    fn kindOf(_: Plain, row: Row) enum { text, box, button, other } {
        const Type = enum { text, search, tel, url, email, password, checkbox, radio, submit, button, reset };
        return switch (std.meta.stringToEnum(Type, row.attribute("type") orelse "text") orelse return .other) {
            .text, .search, .tel, .url, .email, .password => .text,
            .checkbox, .radio => .box,
            .submit, .button, .reset => .button,
        };
    }

    fn visitField(self: *Plain, at: usize, place: Place) Error!void {
        if (place.is_in_control) return error.NotPlain;
        const row = self.rows[at];
        const kind = if (row.tag == .TEXTAREA) .text else self.kindOf(row);
        const value = self.values.get(at) orelse "";
        const role = switch (kind) {
            .text => if (row.tag == .INPUT and std.mem.eql(u8, row.attribute("type") orelse "", "search")) "searchbox" else "textbox",
            .box => row.attribute("type").?,
            .button => "button",
            .other => return error.NotPlain,
        };
        if (kind == .button) {
            const text = row.attribute("value") orelse "";
            if (row.label != null or isBlank(text)) return error.NotPlain;
            _ = try self.add(at, place.parent, .{ .role = role, .name = row.attribute("aria-label") orelse text, .states = try self.statesOf(at) });
            return;
        }
        // In a value it would become something else.
        if (std.mem.findScalar(u8, value, '\r') != null) return error.NotPlain;
        const hint = if (kind == .text) row.attribute("placeholder") orelse "" else "";
        if (hint.len > 0 and isBlank(hint)) return error.NotPlain;
        const name = try self.fieldName(at) orelse hint;
        _ = try self.add(at, place.parent, .{ .role = role, .name = name, .value = if (kind == .text) value else "", .states = try self.statesOf(at) });
    }

    fn fieldName(self: *Plain, at: usize) Error!?[]const u8 {
        const row = self.rows[at];
        if (row.attribute("aria-label")) |text| return if (isBlank(text)) error.NotPlain else text;
        const label = row.label orelse return null;
        // Chromium leaves out some of those of boxes, which depends on what listens to them.
        if (row.tag == .INPUT and self.kindOf(row) == .box) return error.NotPlain;
        const name = try self.nameFromContentWithout(label, at);
        return if (isBlank(name)) error.NotPlain else name;
    }

    fn visitSelect(self: *Plain, at: usize, place: Place) Error!void {
        if (place.is_in_control) return error.NotPlain;
        const row = self.rows[at];
        const name = try self.fieldName(at) orelse "";
        var options: std.ArrayList(struct { row: usize, name: []const u8 }) = .empty;
        var chosen: ?[]const u8 = null;
        var index = at + 1;
        while (index < row.end) : (index = self.rows[index].end) {
            const option = self.rows[index];
            if (option.kind == .text and isBlank(option.text)) continue;
            if (option.kind != .element or option.tag != .OPTION or option.end > index + 2) return error.NotPlain;
            for (option.attributes) |own| if (!isKnown(.OPTION, own[0], own[1])) return error.NotPlain;
            if (option.end == index + 2 and self.rows[index + 1].kind != .text) return error.NotPlain;
            const text = if (option.end == index + 2) self.rows[index + 1].text else "";
            for (text) |byte| if (byte < ' ' and !isSpace(byte)) return error.NotPlain;
            const own = try observe.onOneLine(self.arena, text);
            if (own.len == 0) return error.NotPlain;
            if (self.selected.contains(index)) {
                if (chosen != null) return error.NotPlain;
                chosen = own;
            }
            try options.append(self.arena, .{ .row = index, .name = own });
        }
        const parent = try self.add(at, place.parent, .{ .role = "combobox", .name = name, .value = chosen orelse return error.NotPlain, .states = &.{"expanded=false"} });
        for (options.items) |option| {
            _ = try self.add(option.row, parent, .{ .role = "option", .name = option.name, .states = if (self.selected.contains(option.row)) &.{"selected"} else &.{} });
        }
    }

    /// The text of what is in a node, as Chromium puts it together.
    const Name = struct {
        out: std.ArrayList(u8) = .empty,
        rows: usize = 0,
        root: usize,
    };

    fn nameFromContent(self: *Plain, at: usize) Error![]const u8 {
        return self.nameFromContentWithout(at, null);
    }

    fn nameFromContentWithout(self: *Plain, at: usize, control: ?usize) Error![]const u8 {
        // Most have one text.
        if (self.rows[at].end == at + 2 and self.rows[at + 1].kind == .text) {
            const text = self.rows[at + 1];
            return if (text.layout != null and self.isVisible(text)) text.text else "";
        }
        var name: Name = .{ .root = at };
        try self.appendName(at, control, &name);
        return name.out.items;
    }

    fn appendName(self: *Plain, at: usize, control: ?usize, name: *Name) Error!void {
        const start = name.out.items.len;
        // What is in another box than the text before it does not touch it. That holds only
        // for siblings.
        var is_apart = false;
        // Whether there is an element without text since then, which may count or not.
        var has_empty = false;
        var index = at + 1;
        while (index < self.rows[at].end) : (index = self.rows[index].end) {
            const row = self.rows[index];
            name.rows += 1;
            if (name.rows > MAX_NAME_ROWS) return error.NotPlain;
            if (row.layout == null or (row.kind != .text and row.kind != .element) or !self.isVisible(row)) continue;
            var own: ?[]const u8 = null;
            var is_box = false;
            if (row.kind == .text) {
                if (row.text.len > 0 and isBlank(row.text) and !self.isSureBlank(at, index)) return error.NotPlain;
                own = row.text;
            } else if (row.tag == .BR) {
                own = " ";
            } else if (index == control) {
                is_box = true;
                own = "";
            } else {
                if (row.attribute("title") != null or row.attribute("role") != null) return error.NotPlain;
                const own_flow = try self.flowOf(row);
                is_box = own_flow != .@"inline";
                // A block breaks a line in two, and then it is not only for siblings.
                if (own_flow == .block and at != name.root and try self.flowOf(self.rows[at]) == .@"inline") return error.NotPlain;
                switch (row.tag) {
                    .DIV, .SPAN, .P, .B, .I, .U, .SMALL, .STRONG, .EM, .CODE, .H1, .H2, .H3, .H4, .H5, .H6, .UL, .OL, .LI => {},
                    .A, .BUTTON, .IMG, .INPUT => {
                        if (row.tag == .INPUT and (self.kindOf(row) != .box or row.label != null)) return error.NotPlain;
                        own = row.attribute(if (row.tag == .IMG) "alt" else "aria-label");
                        if (row.tag == .INPUT and own == null) own = "";
                        if (own != null) is_box = true;
                    },
                    else => return error.NotPlain,
                }
            }
            is_apart = is_apart or is_box;
            const end = name.out.items.len;
            if (own) |text| try name.out.appendSlice(self.arena, text) else try self.appendName(index, control, name);
            const out = name.out.items;
            if (out.len > end) {
                if (is_apart and end > start and !isSpace(out[end - 1]) and !isSpace(out[end])) {
                    if (has_empty) return error.NotPlain;
                    try name.out.insert(self.arena, end, ' ');
                }
                is_apart = false;
                has_empty = false;
            } else if (own == null) has_empty = true;
            is_apart = is_apart or is_box;
        }
    }

    /// Chromium passes over some texts that are only a space, by what is next to them.
    fn isSureBlank(self: Plain, parent: usize, at: usize) bool {
        if (at == parent + 1 or self.rows[at].end == self.rows[parent].end or self.rows[at].has_more) return false;
        const next = self.rows[self.rows[at].end];
        var before = at - 1;
        while (self.rows[before].parent != parent) before = self.rows[before].parent;
        for ([_]Row{ self.rows[before], next }) |row| {
            if (row.layout == null or row.kind == .other or !self.isVisible(row)) return false;
            if (row.kind == .text and isBlank(row.text)) return false;
            if (row.kind == .element and row.tag == .BR) return false;
        }
        return true;
    }
};

/// Whether it is known what the attribute does to the tree, which mostly is nothing.
fn isKnown(tag: Tag, name: []const u8, value: []const u8) bool {
    if (std.mem.startsWith(u8, name, "data-") or std.mem.startsWith(u8, name, "on")) return true;
    const Name = enum { id, class, style, lang, dir, name, hidden, nonce, title, role, @"aria-label", @"aria-expanded", @"aria-pressed", href, target, rel, type, value, disabled, readonly, required, checked, selected, placeholder, autocomplete, autofocus, maxlength, minlength, pattern, size, @"for", action, method, novalidate, alt, src, width, height, start, scope, colspan, rowspan, border, cellpadding, cellspacing, rows, cols };
    return switch (std.meta.stringToEnum(Name, name) orelse return false) {
        .id, .class, .style, .lang, .dir, .name, .hidden, .nonce => true,
        .title => switch (tag) {
            .DIV, .SPAN, .P, .A, .BUTTON => true,
            else => tag.level() != null,
        },
        .role => switch (tag) {
            .DIV, .SPAN, .P => std.mem.eql(u8, value, "status") or std.mem.eql(u8, value, "alert"),
            else => false,
        },
        .@"aria-label" => switch (tag) {
            .A, .BUTTON, .INPUT, .TEXTAREA, .SELECT, .NAV, .SECTION, .TABLE => true,
            else => false,
        },
        .@"aria-expanded", .@"aria-pressed" => (tag == .BUTTON or (tag == .A and name.len == "aria-expanded".len)) and (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")),
        .href, .target, .rel => tag == .A,
        .type => tag == .INPUT or tag == .BUTTON,
        .value => tag == .INPUT or tag == .BUTTON or tag == .OPTION,
        .disabled => tag == .INPUT or tag == .BUTTON or tag == .TEXTAREA,
        .readonly, .required, .placeholder, .maxlength, .minlength => tag == .INPUT or tag == .TEXTAREA,
        .autocomplete => tag == .INPUT or tag == .TEXTAREA or tag == .FORM or tag == .SELECT,
        .autofocus => tag.isControl(),
        .checked, .pattern, .size => tag == .INPUT,
        .selected => tag == .OPTION,
        .@"for" => tag == .LABEL,
        .action, .method, .novalidate => tag == .FORM,
        .alt, .src => tag == .IMG,
        .width, .height => tag == .IMG or tag == .TABLE or tag == .TD or tag == .TH,
        .start => tag == .OL,
        .scope => tag == .TH and (std.mem.eql(u8, value, "col") or std.mem.eql(u8, value, "row")),
        .colspan, .rowspan => tag == .TH or tag == .TD,
        .border, .cellpadding, .cellspacing => tag == .TABLE,
        .rows, .cols => tag == .TEXTAREA,
    };
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\n' or byte == '\t' or byte == '\r' or byte == 0x0c;
}

fn isBlank(text: []const u8) bool {
    for (text) |byte| if (!isSpace(byte)) return false;
    return true;
}
