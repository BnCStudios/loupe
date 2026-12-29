//! Tells expressions that only read a page from those that may act in it.

const std = @import("std");
const isAlphabetic = std.ascii.isAlphabetic;
const isAlphanumeric = std.ascii.isAlphanumeric;

/// What is done with the value of an expression.
pub const Use = enum {
    value,
    /// It is called if it is a function.
    wait,
};

/// Methods that change nothing, and whose value is no function.
const reading = [_][]const u8{
    "closest",        "contains",               "endsWith",             "getAttribute",  "getBoundingClientRect",
    "getElementById", "getElementsByClassName", "getElementsByTagName", "hasAttribute",  "includes",
    "indexOf",        "join",                   "matches",              "querySelector", "querySelectorAll",
    "slice",          "split",                  "startsWith",           "toLowerCase",   "toUpperCase",
    "trim",
};
/// Those that call what they are given, which has to be a function written right there.
const calling = [_][]const u8{ "every", "filter", "find", "findIndex", "flatMap", "map", "some" };
const converting = [_][]const u8{ "Boolean", "Number", "String" };
/// Words that run something without a `(`, or put it off.
const acting = [_][]const u8{ "async", "await", "delete", "new", "yield" };
/// The longest ones first.
const operators = [_][]const u8{
    "===", "!==", "...", "==", "!=", "<=", ">=", "=>", "&&", "||", "??", "?.",
    "<",   ">",   "+",   "-",  "*",  "%",  "&",  "|",  "^",  "~",  "!",  "?",
    ":",   ",",   ".",   "(",  ")",  "[",  "]",  "{",  "}",
};
const comparing = [_][]const u8{ "===", "!==", "==", "!=", "<=", ">=", "<", ">" };

/// Whether the expression plainly does nothing but read. That is only said of few forms, and all
/// others may do something. Getters of the page are its own doing.
pub fn isReadOnly(text: []const u8, use: Use) bool {
    var before: []const u8 = ""; // The token before this one, and the one before that.
    var earlier: []const u8 = "";
    var depth: usize = 0;
    // Outside of all brackets: whether what comes since the last `&&` or `||` is no function.
    var is_plain = false;
    var is_called = false;
    const is_arrow = startsWithArrow(text);
    var index: usize = 0;
    while (true) {
        while (index < text.len and std.ascii.isWhitespace(text[index])) index += 1;
        if (index == text.len) break;
        const rest = text[index..];
        const token = rest[0 .. lengthOf(rest) orelse return false];
        index += token.len;
        if (isOneOf(token, &acting) and !isMember(before)) return false;
        if (isOneOf(token, &.{ "+", "-" }) and rest.len > 1 and rest[1] == rest[0]) return false;
        // A shift, perhaps with an assignment.
        if (isOneOf(before, &.{ "<", ">" }) and token[0] == before[0]) return false;
        if (std.mem.eql(u8, token, "(")) {
            switch (callOf(before, earlier)) {
                .none => {},
                .reading => if (depth == 0) {
                    is_called = true;
                },
                .calling => if (!startsWithArrow(text[index..])) return false,
                .other => return false,
            }
        }
        if (depth == 0) {
            if (isOneOf(token, &.{ "&&", "||" })) {
                if (use == .wait and !is_arrow and !is_plain) return false;
                is_plain = false;
            } else if (use == .wait and (std.mem.eql(u8, token, ",") or (!is_arrow and isOneOf(token, &.{ "?", "??", ":" })))) {
                return false;
            } else if (isOneOf(token, &comparing) or (std.mem.eql(u8, token, "!") and isOneOf(before, &.{ "", "&&", "||" }))) {
                is_plain = true;
            }
        }
        if (isOneOf(token, &.{ "(", "[", "{" })) depth += 1;
        if (isOneOf(token, &.{ ")", "]", "}" })) {
            if (depth == 0) return false;
            depth -= 1;
        }
        // What follows a call or a length can be a function again.
        if (depth == 0 and !is_plain) {
            const is_end = index == text.len or endsOperand(text[index..]);
            if (is_end and ((std.mem.eql(u8, token, ")") and is_called) or (std.mem.eql(u8, token, "length") and isMember(before)))) is_plain = true;
        }
        if (depth == 0 and std.mem.eql(u8, token, ")")) is_called = false;
        earlier = before;
        before = token;
    }
    return depth == 0 and before.len > 0 and (use == .value or is_arrow or is_plain);
}

/// Of the first token, or null if there is none that is known.
fn lengthOf(text: []const u8) ?usize {
    const first = text[0];
    if (isAlphabetic(first) or first == '_' or first == '$') return wordLength(text);
    if (std.ascii.isDigit(first)) return for (text, 0..) |char, index| {
        if (!isAlphanumeric(char) and char != '.') break index;
    } else text.len;
    if (first == '"' or first == '\'') {
        var index: usize = 1;
        while (index < text.len) : (index += 1) switch (text[index]) {
            '\\' => index += 1,
            '\n', '\r' => return null,
            else => |char| if (char == first) return index + 1,
        };
        return null;
    }
    return for (operators) |operator| {
        if (std.mem.startsWith(u8, text, operator)) break operator.len;
    } else null;
}

fn wordLength(text: []const u8) usize {
    return for (text, 0..) |char, index| {
        if (!isAlphanumeric(char) and char != '_' and char != '$') break index;
    } else text.len;
}

/// What a `(` after these two tokens calls.
fn callOf(before: []const u8, earlier: []const u8) enum { none, reading, calling, other } {
    if (before.len == 0) return .none;
    if (isMember(earlier)) {
        if (isOneOf(before, &reading)) return .reading;
        return if (isOneOf(before, &calling)) .calling else .other;
    }
    if (isOneOf(before, &converting)) return .reading;
    if (isOneOf(before, &.{ "typeof", "return", "in", "instanceof" })) return .none;
    if (isOneOf(before, &.{ ")", "]", "}", "?.", "." })) return .other;
    return if (isOneOf(before, &operators)) .none else .other;
}

fn isMember(before: []const u8) bool {
    return isOneOf(before, &.{ ".", "?." });
}

fn endsOperand(text: []const u8) bool {
    const rest = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    return rest.len == 0 or std.mem.startsWith(u8, rest, "&&") or std.mem.startsWith(u8, rest, "||");
}

/// Whether a function begins here, as `x => ` or `(x, y) => `.
fn startsWithArrow(text: []const u8) bool {
    var rest = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    if (rest.len == 0) return false;
    if (rest[0] == '(') {
        const end = std.mem.findScalar(u8, rest, ')') orelse return false;
        for (rest[1..end]) |char| if (!isAlphanumeric(char) and std.mem.findScalar(u8, "_$, \t\r\n", char) == null) return false;
        rest = rest[end + 1 ..];
    } else rest = rest[wordLength(rest)..];
    return std.mem.startsWith(u8, std.mem.trimStart(u8, rest, &std.ascii.whitespace), "=>");
}

fn isOneOf(token: []const u8, all: []const []const u8) bool {
    return for (all) |own| {
        if (std.mem.eql(u8, own, token)) break true;
    } else false;
}

test "an expression that only reads is told from one that may do something" {
    const Kind = enum { reads, may_be_called, acts };
    for ([_]struct { Kind, []const u8 }{
        .{ .reads, "document.title === 'second' && document.readyState === \"complete\"" },
        .{ .reads, "document.querySelectorAll('a[href=\"x\"]').length" },
        .{ .reads, "document.body.innerText.includes('it\\'s; done = (1)')" },
        .{ .reads, "[...document.querySelectorAll('a')].map((a) => a.href).length" },
        .{ .reads, "() => document.title" },
        .{ .reads, "a.includes(b.toLowerCase())" },
        .{ .reads, "!window.busy && scrollY>=100" },
        .{ .reads, "a.length > 0 || Boolean(window.ready)" },
        .{ .reads, "document.querySelector('p')?.matches('.new')" },
        .{ .may_be_called, "document.title" },
        .{ .may_be_called, "goNext" },
        .{ .may_be_called, "a === b && goNext" },
        .{ .may_be_called, "!a, goNext" },
        .{ .may_be_called, "() => 1, goNext" },
        .{ .may_be_called, "a.includes('b') ? c : goNext" },
        .{ .may_be_called, "document.querySelector('a').onclick" },
        .{ .may_be_called, "x.length && x.y" },
        .{ .may_be_called, "({ a: document.title, b: [...document.links].map(a => a.href) })" },
        .{ .may_be_called, "[...document.querySelectorAll('li')].filter(own => own.id !== '').map((own, n) => ({ n, text: own.textContent.trim() }))" },
        .{ .acts, "" },
        .{ .acts, "location.href = '/second.html'" },
        .{ .acts, "location.href='/second.html'; 0" },
        .{ .acts, "a.b ||= 1" },
        .{ .acts, "a >>= 1" },
        .{ .acts, "a += 1" },
        .{ .acts, "a++" },
        .{ .acts, "--a" },
        .{ .acts, "delete a.b" },
        .{ .acts, "new Leaver" },
        .{ .acts, "location.reload()" },
        .{ .acts, "document.querySelector('a').click()" },
        .{ .acts, "document.querySelector('a')['click']()" },
        .{ .acts, "a.click?.()" },
        .{ .acts, "(() => goNext())()" },
        .{ .acts, "(goNext)()" },
        .{ .acts, "[1].map(goNext)" },
        .{ .acts, "[1].map((goNext))" },
        .{ .acts, "matches('a')" },
        .{ .acts, "fetch('/x')" },
        .{ .acts, "goNext`1`" },
        .{ .acts, "`${goNext()}`" },
        .{ .acts, "a /* ' */ .click() // '" },
        .{ .acts, "async () => { await 0 }" },
        .{ .acts, "import('x')" },
        .{ .acts, "\\u0061()" },
        .{ .acts, "'a" },
        .{ .acts, "(a" },
        .{ .acts, "a)" },
    }) |case| {
        const kind, const text = case;
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectEqual(kind != .acts, isReadOnly(text, .value));
        try std.testing.expectEqual(kind == .reads, isReadOnly(text, .wait));
    }
}
