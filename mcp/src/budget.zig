//! Chooses which nodes are shown when an answer may have only so many bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const snapshot = @import("snapshot.zig");
const Node = snapshot.Node;

/// How many bytes of JSON count as a token. It is an estimate: a real count depends on the
/// model. Names and text have more bytes in a token, but refs, which are in each node up to
/// three times, have about two.
pub const TOKEN_BYTES: usize = 2;

/// What a list of nodes costs.
pub const Costs = struct {
    /// Bytes of each node without its links, that is with `null` for both, and with the
    /// comma after it.
    own: []const usize,
    /// Bytes of a ref besides the digits of its node, less those of `null`.
    link: usize,

    fn linkTo(self: Costs, node: ?Node) usize {
        const own = node orelse return 0;
        var digits: usize = 1;
        var rest = own.id;
        while (rest > 9) : (rest = @divTrunc(rest, 10)) digits += 1;
        return self.link + digits;
    }
};

/// The nodes that fit into `room` bytes, linked to each other, in document order. Those that
/// matter most come first, and the first one without room ends it. So the same page always
/// gives the same nodes. `room` is without the list around them.
pub fn choose(arena: Allocator, scratch: Allocator, nodes: []const Node, costs: Costs, room: usize) Allocator.Error![]const Node {
    std.debug.assert(nodes.len == costs.own.len);
    const parents = try scratch.alloc(?u32, nodes.len);
    var self: Chooser = .{
        .nodes = nodes,
        .costs = costs,
        .parents = parents,
        .ranks = try scratch.alloc(u32, nodes.len),
        .above = try scratch.alloc(?u32, nodes.len),
        .last = try scratch.alloc(?u32, nodes.len),
    };
    var places: std.array_hash_map.Auto(i64, u32) = .empty;
    try places.ensureTotalCapacity(scratch, nodes.len);
    for (nodes, 0..) |node, index| {
        parents[index] = if (node.parent) |id| places.get(id).? else null;
        places.putAssumeCapacityNoClobber(node.id, @intCast(index));
    }
    // Each one's place in the order in which they are taken.
    var rank: u32 = 0;
    for (std.enums.values(Node.Place)) |place| for (nodes, self.ranks) |node, *own| if (node.place == place) {
        own.* = rank;
        rank += 1;
    };
    var fits: usize = 0;
    var fails: usize = @min(nodes.len, snapshot.MAX_NODES) + 1;
    while (fails - fits > 1) {
        const count = fits + (fails - fits) / 2;
        const total = self.link(count, null);
        if (total.bytes <= room and total.text <= snapshot.MAX_VIEW_BYTES) fits = count else fails = count;
    }
    const out = try arena.alloc(Node, fits);
    _ = self.link(fits, out);
    return out;
}

const Chooser = struct {
    nodes: []const Node,
    costs: Costs,
    parents: []const ?u32,
    ranks: []u32,
    /// The nearest kept node, from the node itself upwards.
    above: []?u32,
    /// The last child so far of each kept node.
    last: []?u32,

    /// Links the first `count` nodes by rank, and says how much they take. A node whose
    /// parent is left out belongs to the nearest kept one above it.
    fn link(self: *Chooser, count: usize, out: ?[]Node) struct { bytes: usize, text: usize } {
        var bytes: usize = 0;
        var text: usize = 0;
        var kept: usize = 0;
        var last_top: ?u32 = null;
        for (self.nodes, 0..) |node, index| {
            const parent = if (self.parents[index]) |at| self.above[at] else null;
            if (self.ranks[index] >= count) {
                self.above[index] = parent;
                continue;
            }
            self.above[index] = @intCast(index);
            self.last[index] = null;
            const before = if (parent) |at| &self.last[at] else &last_top;
            const links = [_]?Node{ if (parent) |at| self.nodes[at] else null, if (before.*) |at| self.nodes[at] else null };
            bytes += self.costs.own[index] + self.costs.linkTo(links[0]) + self.costs.linkTo(links[1]);
            text += node.size();
            if (out) |nodes| {
                nodes[kept] = node;
                nodes[kept].parent = if (links[0]) |own| own.id else null;
                nodes[kept].after = if (links[1]) |own| own.id else null;
            }
            kept += 1;
            before.* = @intCast(index);
        }
        std.debug.assert(kept == @min(count, self.nodes.len));
        return .{ .bytes = bytes, .text = text };
    }
};
