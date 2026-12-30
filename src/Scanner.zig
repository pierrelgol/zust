const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Io = std.Io;

const Entry = @import("Entry.zig");
const Filter = @import("Filter.zig");
const Line = @import("Line.zig");
const Mounts = @import("Mounts.zig");
const Node = @import("Node.zig");
const Worker = @import("Worker.zig");

const Scanner = @This();

io: Io,
options: Options,
progress: std.Progress.Node,
total: *Node,
workers: []Worker,

mutex: Io.Mutex,
work_available: Io.Condition,
shared: std.ArrayList(Work),
visited: std.AutoHashMapUnmanaged(Identity, *Node),
idle_workers: std.atomic.Value(u32),
is_finished: bool,
hides_empty: std.atomic.Value(bool),

pub const Work = struct {
    directory: *Node,
    records: []align(8) u8,
};

pub const DeviceSet = std.AutoHashMapUnmanaged(u64, void);

pub const Identity = struct {
    device: u64,
    inode: u64,

    pub const Set = std.AutoHashMapUnmanaged(Identity, void);
};

const maximum_label_distance = 10;

const Credits = std.AutoArrayHashMapUnmanaged(*Node, u64);

pub const Options = struct {
    measure: Entry.Measure,
    counts_every_link: bool,
    dereference_links: bool,
    skips_hidden: bool,
    selection: Selection,
    groups_types: bool,
    labels_roots: bool,
    maximum_depth: u32,
    maximum_nodes: usize,
    maybe_minimum_size: ?u64,
    lists_denied: bool,
    maybe_allowed_devices: ?DeviceSet,
    filter: Filter,
    ignored_names: Names,
    ignored_paths: std.StringHashMapUnmanaged(void),
    ignored_roots: Identity.Set,
    collapsed_names: Names,
    firmlink_targets: Identity.Set,
    mounts: Mounts,
};

pub const Selection = enum { everything, directories, files };

pub const Names = std.AutoHashMapUnmanaged(Identity, std.StringHashMapUnmanaged(void));

pub const Problems = struct {
    missing: std.ArrayList([]const u8),
    denied: std.ArrayList([]const u8),
    other: std.ArrayList([]const u8),

    pub const empty: Problems = .{ .missing = .empty, .denied = .empty, .other = .empty };
};

pub const Result = struct {
    root: Line,
    problems: Problems,
};

const Labels = std.AutoHashMapUnmanaged(*const Node, []const u8);

pub fn scan(
    arena: mem.Allocator,
    io: Io,
    progress: std.Progress.Node,
    roots: []const Entry,
    worker_count: usize,
    options: Options,
) !Result {
    assert(worker_count > 0);

    const total = try arena.create(Node);
    total.* = .{
        .maybe_parent = null,
        .jump = total,
        .maybe_first_child = null,
        .maybe_next_sibling = null,
        .name = Line.total_name,
        .inode = 0,
        .size = .init(0),
        .unfinished = .init(1),
        .depth = 0,
        .device = 0,
        .descriptor = std.c.AT.FDCWD,
        .child_count = .init(0),
        .is_directory = true,
        .refers_to = .directory,
        .hides_children = false,
        .is_kept = false,
    };

    var scanner: Scanner = .{
        .io = io,
        .options = options,
        .progress = progress,
        .total = total,
        .workers = try arena.alloc(Worker, worker_count),
        .mutex = .init,
        .work_available = .init,
        .shared = .empty,
        .visited = .empty,
        .idle_workers = .init(0),
        .is_finished = false,
        .hides_empty = .init(false),
    };

    for (scanner.workers) |*worker| {
        worker.* = try .init(&scanner);
    }

    const root_nodes = try arena.alloc(*Node, roots.len);

    for (roots, root_nodes) |root, *root_node| {
        root_node.* = try scanner.workers[0].addRoot(root);
    }

    var group: Io.Group = .init;

    for (scanner.workers, 0..) |*worker, started_count| {
        group.concurrent(io, Worker.run, .{worker}) catch |err| {
            if (started_count == 0) {
                return err;
            }

            scanner.keepStarted(started_count);
            break;
        };
    }

    try group.await(io);

    return scanner.collect(arena, root_nodes);
}

fn keepStarted(scanner: *Scanner, started_count: usize) void {
    scanner.mutex.lockUncancelable(scanner.io);
    defer scanner.mutex.unlock(scanner.io);

    scanner.workers = scanner.workers[0..started_count];

    if (scanner.shared.items.len == 0 and scanner.idle_workers.load(.monotonic) == started_count) {
        scanner.is_finished = true;
        scanner.work_available.broadcast(scanner.io);
    }
}

pub fn waitForShared(scanner: *Scanner) ?Work {
    scanner.mutex.lockUncancelable(scanner.io);
    defer scanner.mutex.unlock(scanner.io);

    while (true) {
        if (scanner.shared.pop()) |work| {
            return work;
        }

        if (scanner.is_finished) {
            return null;
        }

        if (scanner.idle_workers.fetchAdd(1, .monotonic) + 1 == scanner.workers.len) {
            scanner.is_finished = true;
            scanner.work_available.broadcast(scanner.io);
            return null;
        }

        scanner.work_available.waitUncancelable(scanner.io, &scanner.mutex);
        _ = scanner.idle_workers.fetchSub(1, .monotonic);
    }
}

pub fn share(scanner: *Scanner, pending: *std.Deque(*Node), count: usize) !void {
    assert(count <= pending.len);

    scanner.mutex.lockUncancelable(scanner.io);
    defer scanner.mutex.unlock(scanner.io);

    try scanner.shared.ensureUnusedCapacity(std.heap.smp_allocator, count);

    for (0..count) |_| {
        scanner.shared.appendAssumeCapacity(.{ .directory = pending.popFront() orelse unreachable, .records = &.{} });
    }

    scanner.work_available.broadcast(scanner.io);
}

pub fn sharePart(scanner: *Scanner, part: Work) !void {
    scanner.mutex.lockUncancelable(scanner.io);
    defer scanner.mutex.unlock(scanner.io);

    try scanner.shared.append(std.heap.smp_allocator, part);
    scanner.work_available.signal(scanner.io);
}

pub fn isKnownEmpty(scanner: *const Scanner, directory: *const Node) bool {
    const options = &scanner.options;

    if (options.measure != .allocated or options.dereference_links or options.lists_denied) {
        return false;
    }

    if (options.selection == .files or options.groups_types) {
        return false;
    }

    if (!options.mounts.blockless_devices.contains(directory.device)) {
        return false;
    }

    return directory.depth > options.maximum_depth or
        options.maybe_minimum_size != null or
        scanner.hides_empty.load(.monotonic);
}

pub fn tracksVisits(scanner: *const Scanner, device: u64) bool {
    return scanner.options.dereference_links or scanner.options.mounts.isRepeated(device);
}

pub fn recordsDirectories(scanner: *const Scanner) bool {
    return scanner.options.dereference_links or
        scanner.options.mounts.repeats_subvolumes or
        scanner.options.mounts.repeated_devices.count() > 0;
}

pub fn isFirstVisit(scanner: *Scanner, directory: *Node) !bool {
    scanner.mutex.lockUncancelable(scanner.io);
    defer scanner.mutex.unlock(scanner.io);

    const identity: Identity = .{ .device = directory.device, .inode = directory.inode };
    const visit = try scanner.visited.getOrPutValue(std.heap.smp_allocator, identity, directory);
    return visit.value_ptr.* == directory;
}

fn labelRoots(arena: mem.Allocator, roots: []const *Node) !Labels {
    const names = try arena.alloc([]const u8, roots.len);

    for (roots, names) |root, *name| {
        name.* = root.name;
    }

    var distance: usize = 1;

    while (distance <= maximum_label_distance and try haveSharedLabels(arena, names)) {
        for (names) |*name| {
            const ancestor = findAncestorName(name.*, distance) orelse continue;
            name.* = try std.fmt.allocPrint(arena, "{s}({s})", .{ name.*, ancestor });
        }

        distance += 1;
    }

    var labels: Labels = .empty;

    for (roots, names) |root, name| {
        try labels.put(arena, root, name);
    }

    return labels;
}

fn haveSharedLabels(arena: mem.Allocator, names: []const []const u8) !bool {
    var labels: std.StringHashMapUnmanaged(void) = .empty;

    for (names) |name| {
        const label = try labels.getOrPut(arena, std.fs.path.basename(name));

        if (label.found_existing) {
            return true;
        }
    }

    return false;
}

fn findAncestorName(path: []const u8, distance: usize) ?[]const u8 {
    var ancestor = path;

    for (0..distance) |_| {
        ancestor = std.fs.path.dirname(ancestor) orelse return null;
    }

    const name = std.fs.path.basename(ancestor);

    if (name.len == 0) {
        return ancestor;
    }

    return name;
}

fn collect(scanner: *Scanner, arena: mem.Allocator, root_nodes: []const *Node) !Result {
    const options = &scanner.options;
    var displayed: std.ArrayList(*Node) = .empty;
    var links: std.ArrayList(*Node) = .empty;
    var problems: Problems = .empty;

    for (scanner.workers) |*worker| {
        try displayed.appendSlice(arena, worker.largest.items);
        try displayed.appendSlice(arena, worker.empty_matches.items);
        try links.appendSlice(arena, worker.links.items);
        try problems.other.appendSlice(arena, worker.failures.items);
    }

    if (scanner.recordsDirectories()) {
        try scanner.creditDirectories(arena, &links, &displayed);
    }

    for (scanner.workers) |*worker| {
        for (worker.missing.items) |missing| {
            try problems.missing.append(arena, try formatPath(arena, missing.directory, missing.name));
        }

        for (worker.denied.items) |directory| {
            try problems.denied.append(arena, try findPath(arena, directory));
        }
    }

    try scanner.creditLinks(arena, links.items, &displayed);

    if (options.groups_types) {
        const root = try Line.groupTypes(arena, try scanner.collectTypes(arena), options.maximum_nodes, options.measure);
        return .{ .root = root, .problems = problems };
    }

    const root = scanner.pickRoot(root_nodes);
    const largest = try scanner.keepLargest(arena, displayed.items, root);
    var labels: Labels = .empty;

    if (options.labels_roots and root == scanner.total) {
        labels = try labelRoots(arena, root_nodes);
    }

    if (options.selection == .files) {
        const children = try arena.alloc(Line, largest.len);

        for (largest, children) |node, *child| {
            child.* = try buildLine(arena, node, &labels);
        }

        mem.sortUnstable(Line, children, {}, Line.isBefore);
        return .{
            .root = .{ .name = root.name, .size = root.getSize(), .children = children },
            .problems = problems,
        };
    }

    for (largest) |node| {
        const parent = node.maybe_parent orelse unreachable;
        node.maybe_next_sibling = parent.maybe_first_child;
        parent.maybe_first_child = node;
    }

    return .{ .root = try buildLine(arena, root, &labels), .problems = problems };
}

fn keepLargest(scanner: *const Scanner, arena: mem.Allocator, displayed: []*Node, root: *const Node) ![]const *Node {
    const maximum_nodes = scanner.options.maximum_nodes;
    var kept_count: usize = 0;

    for (displayed) |node| {
        if (node.is_kept or node == root or !scanner.isReachable(node, root)) {
            continue;
        }

        node.is_kept = true;
        displayed[kept_count] = node;
        kept_count += 1;
    }

    if (kept_count <= maximum_nodes) {
        return displayed[0..kept_count];
    }

    var largest: std.PriorityQueue(*Node, void, Node.displayOrder) = .empty;

    for (displayed[0..kept_count]) |node| {
        if (largest.items.len == maximum_nodes) {
            const smallest = largest.peek() orelse break;

            if (Node.displayOrder({}, node, smallest) != .gt) {
                continue;
            }

            _ = largest.pop();
        }

        try largest.push(arena, node);
    }

    return largest.items;
}

fn isReachable(scanner: *const Scanner, node: *const Node, root: *const Node) bool {
    const parent = node.maybe_parent orelse unreachable;
    return !scanner.options.filter.hasPatterns() or node.getSize() > 0 or parent == root or parent.getSize() > 0;
}

fn buildLine(arena: mem.Allocator, node: *const Node, labels: *const Labels) !Line {
    var children: std.ArrayList(Line) = .empty;
    var maybe_child = node.maybe_first_child;

    while (maybe_child) |child| : (maybe_child = child.maybe_next_sibling) {
        try children.append(arena, try buildLine(arena, child, labels));
    }

    mem.sortUnstable(Line, children.items, {}, Line.isBefore);

    return .{
        .name = labels.get(node) orelse try findPath(arena, node),
        .size = node.getSize(),
        .children = children.items,
    };
}

fn findPath(arena: mem.Allocator, node: *const Node) ![]const u8 {
    const parent = node.maybe_parent orelse return node.name;
    return formatPath(arena, parent, node.name);
}

fn formatPath(arena: mem.Allocator, directory: *const Node, name: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    return directory.formatPath(arena, &text, name);
}

fn collectTypes(scanner: *const Scanner, arena: mem.Allocator) ![]Line {
    var sizes: std.StringArrayHashMapUnmanaged(u64) = .empty;

    for (scanner.workers) |*worker| {
        var file_types = worker.file_types.iterator();

        while (file_types.next()) |file_type| {
            const size = try sizes.getOrPutValue(arena, file_type.key_ptr.*, 0);
            size.value_ptr.* = scanner.options.measure.combine(size.value_ptr.*, file_type.value_ptr.*);
        }
    }

    const lines = try arena.alloc(Line, sizes.count());

    for (lines, sizes.keys(), sizes.values()) |*line, name, size| {
        line.* = .{ .name = name, .size = size, .children = &.{} };
    }

    return lines;
}

fn creditDirectories(scanner: *Scanner, arena: mem.Allocator, links: *std.ArrayList(*Node), displayed: *std.ArrayList(*Node)) !void {
    var subdirectories: std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Node)) = .empty;

    for (scanner.workers) |*worker| {
        for (worker.directories.items) |directory| {
            const parent = directory.maybe_parent orelse unreachable;
            const siblings = try subdirectories.getOrPutValue(arena, parent, .empty);
            try siblings.value_ptr.append(arena, directory);
        }
    }

    const ordered = try scanner.attachInVisitOrder(arena, &subdirectories);

    for (links.items) |link| {
        link.attach(link.maybe_parent orelse unreachable);
    }

    if (scanner.options.filter.hasPatterns()) {
        try scanner.filterAttached(ordered, links);
    }

    try scanner.offerAttached(arena, ordered, displayed);
}

fn findVisited(scanner: *const Scanner, directory: *Node) *Node {
    return scanner.visited.get(.{ .device = directory.device, .inode = directory.inode }) orelse directory;
}

fn filterAttached(scanner: *Scanner, directories: []const *Node, links: *std.ArrayList(*Node)) !void {
    const worker = &scanner.workers[0];

    for (directories) |directory| {
        const parent = directory.maybe_parent orelse unreachable;

        if (scanner.tracksVisits(directory.device) and !try worker.passesPatterns(parent, directory.name)) {
            directory.size.store(0, .monotonic);
        }
    }

    var kept_count: usize = 0;

    for (links.items) |link| {
        const parent = link.maybe_parent orelse unreachable;

        if (scanner.tracksVisits(link.device) and !try worker.passesPatterns(parent, link.name)) {
            if (link.refers_to == .file) {
                parent.removeChild();
                continue;
            }

            link.size.store(0, .monotonic);
        }

        links.items[kept_count] = link;
        kept_count += 1;
    }

    links.shrinkRetainingCapacity(kept_count);
}

const Listed = struct { directory: *Node, parent: *Node };

fn pushListed(
    arena: mem.Allocator,
    pending: *std.ArrayList(Listed),
    parent: *Node,
    subdirectories: *const std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Node)),
) !void {
    const children = subdirectories.get(parent) orelse return;
    mem.sort(*Node, children.items, {}, Node.isSiblingVisitedBefore);
    var index = children.items.len;

    while (index > 0) {
        index -= 1;
        try pending.append(arena, .{ .directory = children.items[index], .parent = parent });
    }
}

fn attachInVisitOrder(
    scanner: *const Scanner,
    arena: mem.Allocator,
    subdirectories: *const std.AutoHashMapUnmanaged(*Node, std.ArrayList(*Node)),
) ![]const *Node {
    var ordered: std.ArrayList(*Node) = .empty;
    var attached: std.AutoHashMapUnmanaged(*Node, void) = .empty;
    var pending: std.ArrayList(Listed) = .empty;
    try pushListed(arena, &pending, scanner.total, subdirectories);

    while (pending.pop()) |listed| {
        const directory = scanner.findVisited(listed.directory);
        const attachment = try attached.getOrPut(arena, directory);

        if (attachment.found_existing) {
            listed.parent.removeChild();
            continue;
        }

        directory.name = listed.directory.name;
        directory.hides_children = scanner.isCollapsed(listed.parent, directory.name);
        directory.attach(listed.parent);
        try ordered.append(arena, directory);
        try pushListed(arena, &pending, directory, subdirectories);
    }

    return ordered.items;
}

fn offerAttached(scanner: *const Scanner, arena: mem.Allocator, ordered: []const *Node, displayed: *std.ArrayList(*Node)) !void {
    var index = ordered.len;

    while (index > 0) {
        index -= 1;
        const directory = ordered[index];
        const parent = directory.maybe_parent orelse unreachable;
        parent.absorb(directory.getSize(), scanner.options.measure);
    }

    const candidates = try arena.dupe(*Node, displayed.items);
    displayed.clearRetainingCapacity();

    for (candidates) |candidate| {
        candidate.attach(candidate.maybe_parent orelse unreachable);

        if (scanner.isDisplayable(candidate)) {
            try displayed.append(arena, candidate);
        }
    }

    for (ordered) |directory| {
        if (scanner.isDisplayable(directory)) {
            try displayed.append(arena, directory);
        }
    }
}

fn pickRoot(scanner: *const Scanner, root_nodes: []const *Node) *Node {
    if (root_nodes.len == 1) {
        return root_nodes[0];
    }

    return scanner.total;
}

fn creditLinks(scanner: *Scanner, arena: mem.Allocator, links: []*Node, displayed: *std.ArrayList(*Node)) !void {
    mem.sortUnstable(*Node, links, {}, Node.isLinkVisitedBefore);

    const options = &scanner.options;
    var credits_by_depth: std.ArrayList(Credits) = .empty;
    var emptied: std.ArrayList(*Node) = .empty;

    for (links, 0..) |link, index| {
        const parent = link.maybe_parent orelse unreachable;
        const is_repeated = index > 0 and links[index - 1].inode == link.inode and links[index - 1].device == link.device;

        if (is_repeated and !options.counts_every_link) {
            if (options.selection == .files) {
                parent.removeChild();
                try emptied.append(arena, parent);
            }

            continue;
        }

        try scanner.workers[0].countFile(link.name, link.getSize(), link.refers_to);

        if (scanner.isDisplayable(link)) {
            try displayed.append(arena, link);
        }

        while (credits_by_depth.items.len <= parent.depth) {
            try credits_by_depth.append(arena, .empty);
        }

        try scanner.addCredit(arena, &credits_by_depth.items[parent.depth], parent, link.getSize());
    }

    while (credits_by_depth.pop()) |credits| {
        for (credits.keys(), credits.values()) |directory, credit| {
            directory.absorb(credit, options.measure);
            const parent = directory.maybe_parent orelse continue;
            try scanner.addCredit(arena, &credits_by_depth.items[parent.depth], parent, credit);

            if (scanner.isDisplayable(directory)) {
                try displayed.append(arena, directory);
            }
        }
    }

    for (emptied.items) |directory| {
        if (directory != scanner.total and scanner.isDisplayable(directory)) {
            try displayed.append(arena, directory);
        }
    }
}

fn addCredit(scanner: *const Scanner, arena: mem.Allocator, credits: *Credits, directory: *Node, size: u64) !void {
    const credit = try credits.getOrPutValue(arena, directory, 0);
    credit.value_ptr.* = scanner.options.measure.combine(credit.value_ptr.*, size);
}

pub fn isCollapsed(scanner: *const Scanner, directory: *const Node, name: []const u8) bool {
    return isNamed(&scanner.options.collapsed_names, directory, name);
}

pub fn isNamed(names: *const Names, directory: *const Node, name: []const u8) bool {
    if (names.count() == 0) {
        return false;
    }

    const directory_names = names.get(.{ .device = directory.device, .inode = directory.inode }) orelse return false;
    return directory_names.contains(name);
}

pub fn isDisplayable(scanner: *const Scanner, node: *const Node) bool {
    const parent = node.maybe_parent orelse unreachable;
    const options = &scanner.options;

    if (parent.hides_children or node.depth - 1 > options.maximum_depth or options.groups_types) {
        return false;
    }

    const is_selected = switch (options.selection) {
        .everything => true,
        .directories => node.refers_to == .directory or node.depth <= 2,
        .files => !node.hasChildren(),
    };

    if (!is_selected) {
        return false;
    }

    if (options.maybe_minimum_size) |minimum_size| {
        return node.getSize() > minimum_size;
    }

    return !options.filter.hasPatterns() or node.refers_to == .file or node.getSize() > 0;
}

const testing = std.testing;

const test_options: Options = .{
    .measure = .allocated,
    .counts_every_link = false,
    .dereference_links = false,
    .skips_hidden = false,
    .selection = .everything,
    .groups_types = false,
    .labels_roots = true,
    .maximum_depth = std.math.maxInt(u32),
    .maximum_nodes = 100,
    .maybe_minimum_size = null,
    .lists_denied = false,
    .maybe_allowed_devices = null,
    .filter = .empty,
    .ignored_names = .empty,
    .ignored_paths = .empty,
    .ignored_roots = .empty,
    .collapsed_names = .empty,
    .firmlink_targets = .empty,
    .mounts = .empty,
};

fn scanForTest(arena: mem.Allocator, directory: Io.Dir, root_names: []const [:0]const u8, options: Options) !Result {
    const roots = try arena.alloc(Entry, root_names.len);

    for (root_names, roots) |name, *root| {
        const path = try directory.realPathFileAlloc(testing.io, name, arena);
        root.* = try Entry.read(std.c.AT.FDCWD, path, true, .allocated);
    }

    return scan(arena, testing.io, .none, roots, 4, options);
}

test "hard links and symbolic link loops are counted once" {
    var arena_allocator: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();

    const directory = temporary.dir;
    const block: [4096]u8 = @splat(1);
    try directory.createDirPath(io, "tree/first/nested");
    try directory.createDirPath(io, "tree/second");
    try directory.writeFile(io, .{ .sub_path = "tree/first/nested/original", .data = &block });
    try directory.writeFile(io, .{ .sub_path = "tree/second/plain", .data = &block });

    const expected = try scanForTest(arena, directory, &.{"tree"}, test_options);
    try testing.expect(expected.root.size >= 2 * 4096);

    try directory.hardLink("tree/first/nested/original", directory, "tree/second/link", io, .{});
    try directory.symLink(io, "..", "tree/second/loop", .{});

    const tree = try scanForTest(arena, directory, &.{"tree"}, test_options);
    try testing.expectEqual(expected.root.size, tree.root.size);
    try testing.expectEqual(0, tree.problems.denied.items.len);

    var following_options = test_options;
    following_options.dereference_links = true;
    const followed = try scanForTest(arena, directory, &.{"tree"}, following_options);
    try testing.expectEqual(expected.root.size, followed.root.size);

    const linked_roots = try scanForTest(arena, directory, &.{ "tree/first/nested/original", "tree/second/link" }, test_options);
    const single_root = try scanForTest(arena, directory, &.{"tree/second/link"}, test_options);
    try testing.expectEqual(single_root.root.size, linked_roots.root.size);
}

test "ignoring one hard link keeps the other" {
    var arena_allocator: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();

    const directory = temporary.dir;
    const block: [4096]u8 = @splat(1);
    try directory.createDirPath(io, "tree");
    try directory.writeFile(io, .{ .sub_path = "tree/original", .data = &block });
    const expected = try scanForTest(arena, directory, &.{"tree"}, test_options);
    try directory.hardLink("tree/original", directory, "tree/link", io, .{});

    const tree_path = try directory.realPathFileAlloc(io, "tree", arena);
    const tree_entry = try Entry.read(std.c.AT.FDCWD, tree_path, true, .allocated);
    const parent: Identity = .{ .device = tree_entry.device, .inode = tree_entry.inode };
    var ignoring_options = test_options;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    try names.put(arena, "original", {});
    try ignoring_options.ignored_names.put(arena, parent, names);

    const ignoring = try scanForTest(arena, directory, &.{"tree"}, ignoring_options);
    try testing.expectEqual(1, ignoring.root.children.len);
    try testing.expectEqual(expected.root.size, ignoring.root.size);
    try testing.expectEqualStrings("link", std.fs.path.basename(ignoring.root.children[0].name));
}

test "large directories and paths beyond PATH_MAX are counted completely" {
    var arena_allocator: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();

    const file_count = 2000;
    const depth = 24;
    const block: [4096]u8 = @splat(1);
    try temporary.dir.createDirPath(io, "wide");
    try temporary.dir.createDirPath(io, "deep");
    const own = try scanForTest(arena, temporary.dir, &.{"wide"}, test_options);
    const own_size = own.root.size;

    for (0..file_count) |index| {
        const name = try std.fmt.allocPrint(arena, "wide/a_rather_long_file_name_{d}", .{index});
        try temporary.dir.writeFile(io, .{ .sub_path = name, .data = &block });
    }

    const wide = try scanForTest(arena, temporary.dir, &.{"wide"}, test_options);
    const wide_path = try arena.dupeSentinel(u8, wide.root.name, 0);
    const grown = try Entry.read(std.c.AT.FDCWD, wide_path, true, .allocated);
    try testing.expect(grown.size >= own_size);
    try testing.expectEqual(grown.size + file_count * block.len, wide.root.size);

    const long_name: [200]u8 = @splat('x');
    var directory = try temporary.dir.openDir(io, "deep", .{});

    for (0..depth) |_| {
        try directory.createDirPath(io, &long_name);
        const next = try directory.openDir(io, &long_name, .{});
        directory.close(io);
        directory = next;
        try directory.writeFile(io, .{ .sub_path = "file", .data = &block });
    }

    directory.close(io);

    const deep = try scanForTest(arena, temporary.dir, &.{"deep"}, test_options);
    try testing.expectEqual(0, deep.problems.denied.items.len);
    try testing.expect(deep.root.size >= depth * block.len);
}
