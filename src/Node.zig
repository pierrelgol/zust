const std = @import("std");
const math = std.math;
const mem = std.mem;

const Entry = @import("Entry.zig");
const paths = @import("paths.zig");

const Node = @This();

maybe_parent: ?*Node,
jump: *const Node,
maybe_first_child: ?*Node,
maybe_next_sibling: ?*Node,
name: [:0]const u8,
inode: u64,
size: std.atomic.Value(u64),
unfinished: std.atomic.Value(u32),
depth: u32,
device: u64,
descriptor: std.c.fd_t,
child_count: std.atomic.Value(u32),
is_directory: bool,
refers_to: Entry.Kind,
hides_children: bool,

pub fn jumpForChild(parent: *const Node) *const Node {
    const jump = parent.jump;

    if (parent.depth - jump.depth == jump.depth - jump.jump.depth) {
        return jump.jump;
    }

    return parent;
}

pub fn isSiblingVisitedBefore(_: void, left: *const Node, right: *const Node) bool {
    if (left.inode != right.inode) {
        return left.inode < right.inode;
    }

    if (left.device != right.device) {
        return left.device < right.device;
    }

    return paths.order(left.name, right.name) == .lt;
}

pub fn attach(node: *Node, parent: *Node) void {
    node.maybe_parent = parent;
    node.jump = parent.jumpForChild();
    node.depth = parent.depth + 1;
    node.hides_children = node.hides_children or parent.hides_children;
}

pub fn absorb(node: *Node, size: u64, measure: Entry.Measure) void {
    if (measure.isTime()) {
        _ = node.size.fetchMax(size, .monotonic);
    } else {
        _ = node.size.fetchAdd(size, .monotonic);
    }
}

pub fn addChild(node: *Node) void {
    _ = node.child_count.fetchAdd(1, .monotonic);
}

pub fn removeChild(node: *Node) void {
    _ = node.child_count.fetchSub(1, .monotonic);
}

pub fn hasChildren(node: *const Node) bool {
    return node.child_count.load(.monotonic) > 0;
}

pub fn formatPath(directory: *const Node, arena: mem.Allocator, text: *std.ArrayList(u8), name: []const u8) ![:0]const u8 {
    var length = name.len + 1;
    var maybe_ancestor: ?*const Node = directory;

    while (maybe_ancestor) |ancestor| : (maybe_ancestor = ancestor.maybe_parent) {
        if (ancestor.maybe_parent != null) {
            length += ancestor.name.len + 1;
        }
    }

    try text.resize(arena, length);
    var start = length - 1;
    text.items[start] = 0;
    start -= name.len;
    @memcpy(text.items[start..][0..name.len], name);
    maybe_ancestor = directory;

    while (maybe_ancestor) |ancestor| : (maybe_ancestor = ancestor.maybe_parent) {
        if (ancestor.maybe_parent == null) {
            break;
        }

        if (start + 1 < length and !mem.endsWith(u8, ancestor.name, "/")) {
            start -= 1;
            text.items[start] = '/';
        }

        start -= ancestor.name.len;
        @memcpy(text.items[start..][0..ancestor.name.len], ancestor.name);
    }

    return text.items[start .. length - 1 :0];
}

pub fn getSize(node: *const Node) u64 {
    return node.size.load(.monotonic);
}

pub fn displayOrder(_: void, left: *const Node, right: *const Node) math.Order {
    const by_size = math.order(left.getSize(), right.getSize());

    if (by_size != .eq) {
        return by_size;
    }

    const left_branch, const right_branch = divergingBranches(left, right);

    if (left_branch == right_branch) {
        return math.order(right.depth, left.depth);
    }

    return paths.order(left_branch.name, right_branch.name);
}

pub fn isDisplayedBefore(_: void, left: *const Node, right: *const Node) bool {
    return displayOrder({}, left, right) == .gt;
}

pub fn isLinkVisitedBefore(_: void, left: *const Node, right: *const Node) bool {
    if (left.device != right.device) {
        return left.device < right.device;
    }

    if (left.inode != right.inode) {
        return left.inode < right.inode;
    }

    const left_branch, const right_branch = divergingBranches(left, right);

    return isSiblingVisitedBefore({}, left_branch, right_branch);
}

fn divergingBranches(left: *const Node, right: *const Node) struct { *const Node, *const Node } {
    const shared_depth = @min(left.depth, right.depth);
    var left_branch = ancestorAt(left, shared_depth);
    var right_branch = ancestorAt(right, shared_depth);

    while (left_branch.maybe_parent != right_branch.maybe_parent) {
        if (left_branch.jump != right_branch.jump) {
            left_branch = left_branch.jump;
            right_branch = right_branch.jump;
        } else {
            left_branch = left_branch.maybe_parent orelse unreachable;
            right_branch = right_branch.maybe_parent orelse unreachable;
        }
    }

    return .{ left_branch, right_branch };
}

fn ancestorAt(node: *const Node, depth: u32) *const Node {
    var ancestor = node;

    while (ancestor.depth > depth) {
        if (ancestor.jump.depth >= depth) {
            ancestor = ancestor.jump;
        } else {
            ancestor = ancestor.maybe_parent orelse unreachable;
        }
    }

    return ancestor;
}

fn divergingBranchesForTest(left: *const Node, right: *const Node) struct { *const Node, *const Node } {
    var left_branch = left;
    var right_branch = right;

    while (left_branch.maybe_parent != right_branch.maybe_parent) {
        const left_depth = left_branch.depth;
        const right_depth = right_branch.depth;

        if (left_depth >= right_depth) {
            left_branch = left_branch.maybe_parent orelse unreachable;
        }

        if (right_depth >= left_depth) {
            right_branch = right_branch.maybe_parent orelse unreachable;
        }
    }

    return .{ left_branch, right_branch };
}

test "jumping finds the same branches as walking up" {
    var nodes: [400]Node = undefined;
    var generator: std.Random.DefaultPrng = .init(1);
    const random = generator.random();

    for (&nodes, 0..) |*node, index| {
        node.maybe_parent = null;
        node.jump = node;
        node.depth = 0;

        if (index > 0) {
            const parent = &nodes[index - 1 - random.uintLessThan(usize, @min(index, 4))];
            node.maybe_parent = parent;
            node.jump = parent.jumpForChild();
            node.depth = parent.depth + 1;
        }
    }

    for (nodes[1..]) |*left| {
        for (nodes[1..]) |*right| {
            try std.testing.expectEqual(divergingBranchesForTest(left, right), divergingBranches(left, right));
        }
    }
}
