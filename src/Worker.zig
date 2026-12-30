const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const Entry = @import("Entry.zig");
const Line = @import("Line.zig");
const Node = @import("Node.zig");
const Regex = @import("Regex.zig");
const ScanOptions = @import("ScanOptions.zig");
const Scanner = @import("Scanner.zig");
const paths = @import("paths.zig");

const Worker = @This();

scanner: *Scanner,
arena: std.heap.ArenaAllocator,
buffer: []align(8) u8,
pending: std.Deque(*Node),
largest: std.PriorityQueue(*Node, void, Node.displayOrder),
empty_matches: std.ArrayList(*Node),
links: std.ArrayList(*Node),
directories: std.ArrayList(*Node),
file_types: std.StringHashMapUnmanaged(u64),
missing: std.ArrayList(Missing),
denied: std.ArrayList(*const Node),
failures: std.ArrayList([]const u8),
regex_scratch: Regex.Scratch,
path_text: std.ArrayList(u8),
path_buffer: [std.c.PATH_MAX]u8,
maybe_kept_directory: ?*const Node,
kept_descriptor: std.c.fd_t,

extern "c" fn strerror(c_int) [*:0]const u8;

const Listing = switch (builtin.os.tag) {
    .linux => @import("LinuxListing.zig"),
    .macos => @import("DarwinListing.zig"),
    else => @compileError("zust supports Linux and macOS"),
};

const keeps_parents_open = builtin.os.tag != .linux;
const can_split = @hasDecl(Listing, "takeHalf");
const listing_buffer_size = 128 * 1024;

pub const Missing = struct {
    directory: *const Node,
    name: []const u8,
};

const PartialPath = struct {
    start: usize,
    maybe_remainder: ?*const Node,
};

pub fn init(scanner: *Scanner) !Worker {
    return .{
        .scanner = scanner,
        .arena = .init(std.heap.page_allocator),
        .buffer = try std.heap.page_allocator.alignedAlloc(u8, .@"8", listing_buffer_size),
        .pending = .empty,
        .largest = .empty,
        .empty_matches = .empty,
        .links = .empty,
        .directories = .empty,
        .file_types = .empty,
        .missing = .empty,
        .denied = .empty,
        .failures = .empty,
        .regex_scratch = .empty,
        .path_text = .empty,
        .path_buffer = undefined,
        .maybe_kept_directory = null,
        .kept_descriptor = -1,
    };
}

pub fn addRoot(worker: *Worker, given_root: Entry) !*Node {
    const options = &worker.scanner.options;
    const total = worker.scanner.total;
    var root = given_root;

    if (options.measure.isCount() or !try worker.passesFilter(total, root)) {
        root.size = 0;
    }

    const node = try worker.createNode(total, root, root.kind);

    if (root.kind == .directory) {
        if (try worker.record(node)) {
            _ = total.unfinished.fetchAdd(1, .monotonic);
            try worker.pending.pushBack(std.heap.smp_allocator, node);
        }
    } else if (worker.mayBeListedTwice(root)) {
        try worker.links.append(std.heap.smp_allocator, node);
    } else {
        total.absorb(root.size, options.measure);
        try worker.countFile(root.name, root.size, root.kind);
        try worker.offer(node);
    }

    return node;
}

fn record(worker: *Worker, directory: *Node) !bool {
    if (worker.scanner.recordsDirectories()) {
        try worker.directories.append(std.heap.smp_allocator, directory);
    }

    return !worker.scanner.tracksVisits(directory.device) or try worker.scanner.isFirstVisit(directory);
}

pub fn run(worker: *Worker) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.unshare(std.os.linux.CLONE.FILES);
    }

    worker.drain() catch @panic("out of memory");
    worker.closeKept();
}

fn drain(worker: *Worker) !void {
    while (worker.nextWork()) |work| {
        defer std.heap.smp_allocator.free(work.records);

        try worker.scanDirectory(work);
        try worker.finish(work.directory);
        try worker.shareWithIdle();
    }
}

fn nextWork(worker: *Worker) ?Scanner.Work {
    const directory = worker.pending.popBack() orelse return worker.scanner.waitForShared();
    return .{ .directory = directory, .records = &.{} };
}

fn shareWithIdle(worker: *Worker) !void {
    const half = worker.pending.len / 2;

    if (half == 0 or worker.scanner.idle_workers.load(.monotonic) == 0) {
        return;
    }

    const count = worker.countShareable(half);

    if (count > 0) {
        try worker.scanner.share(&worker.pending, count);
    }
}

fn countShareable(worker: *const Worker, limit: usize) usize {
    for (0..limit) |index| {
        const directory = worker.pending.at(index);
        const parent = directory.maybe_parent orelse unreachable;

        if (directory.device == parent.device and worker.isSerial(directory)) {
            return index;
        }
    }

    return limit;
}

fn isSerial(worker: *const Worker, directory: *const Node) bool {
    return worker.scanner.options.mounts.serial_devices.contains(directory.device);
}

fn splitWithIdle(worker: *Worker, directory: *Node, listing: *Listing) !void {
    if (!can_split or worker.scanner.idle_workers.load(.monotonic) == 0 or worker.isSerial(directory)) {
        return;
    }

    const half = listing.takeHalf();

    if (half.len == 0) {
        return;
    }

    const records = try std.heap.smp_allocator.alignedAlloc(u8, .@"8", half.len);
    @memcpy(records, half);

    _ = directory.unfinished.fetchAdd(1, .monotonic);
    worker.scanner.progress.increaseEstimatedTotalItems(1);
    try worker.scanner.sharePart(.{ .directory = directory, .records = records });
}

fn initListing(worker: *Worker, descriptor: std.c.fd_t, work: Scanner.Work) Listing {
    const options = &worker.scanner.options;

    if (can_split and work.records.len > 0) {
        return .initPart(descriptor, work.directory.device, work.records, options.measure);
    }

    return .init(descriptor, work.directory.device, worker.buffer, options.measure, options.filter.hasTimes());
}

fn openDirectory(worker: *Worker, directory: *const Node) std.c.fd_t {
    const flags: std.c.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = directory.depth > 1 and !worker.scanner.options.dereference_links,
        .CLOEXEC = true,
    };

    if (keeps_parents_open) {
        const parent = directory.maybe_parent orelse unreachable;
        return std.c.openat(parent.descriptor, directory.name, flags);
    }

    if (worker.maybe_kept_directory == directory.maybe_parent) {
        return std.c.openat(worker.kept_descriptor, directory.name, flags);
    }

    const path = worker.prependPath(directory, worker.path_buffer.len);

    if (path.maybe_remainder) |ancestor| {
        return worker.openBelow(ancestor, path.start, flags);
    }

    return worker.openPath(std.c.AT.FDCWD, path.start, flags);
}

fn openBelow(worker: *Worker, ancestor: *const Node, start: usize, flags: std.c.O) std.c.fd_t {
    const lower_path = worker.path_buffer;
    const ancestor_descriptor = worker.openDirectory(ancestor);

    if (ancestor_descriptor < 0) {
        return ancestor_descriptor;
    }

    defer _ = std.c.close(ancestor_descriptor);

    worker.path_buffer = lower_path;
    return worker.openPath(ancestor_descriptor, start, flags);
}

fn openPath(worker: *Worker, base: std.c.fd_t, start: usize, flags: std.c.O) std.c.fd_t {
    const last = worker.path_buffer.len - 1;
    assert(start < last);

    worker.path_buffer[last] = 0;
    return std.c.openat(base, worker.path_buffer[start..last :0], flags);
}

fn scanDirectory(worker: *Worker, work: Scanner.Work) !void {
    const directory = work.directory;

    if (worker.scanner.isKnownEmpty(directory) or worker.isIgnoredRoot(directory)) {
        return;
    }

    const descriptor = worker.openDirectory(directory);

    if (descriptor < 0) {
        return worker.reportUnreadable(directory, std.c._errno().*);
    }

    var listing = worker.initListing(descriptor, work);
    const first_child_index = worker.pending.len;
    const options = &worker.scanner.options;
    var files_size: u64 = 0;

    while (true) {
        const maybe_entry = listing.next() catch {
            try worker.reportUnreadable(directory, std.c._errno().*);
            break;
        };

        const entry = maybe_entry orelse break;
        files_size = options.measure.combine(files_size, try worker.visit(descriptor, directory, entry));
        try worker.splitWithIdle(directory, &listing);
    }

    if (listing.failed_entries > 0) {
        try worker.reportUnreadable(directory, @backingInt(std.c.E.ACCES));
    }

    directory.absorb(files_size, options.measure);

    const child_count = worker.pending.len - first_child_index;
    _ = directory.unfinished.fetchAdd(@intCast(child_count), .monotonic);
    worker.scanner.progress.increaseEstimatedTotalItems(child_count);
    worker.keepOrClose(directory, descriptor, child_count > 0);
}

fn reportUnreadable(worker: *Worker, directory: *const Node, error_code: c_int) !void {
    const arena = worker.arena.allocator();

    switch (@as(std.c.E, @fromBackingInt(@intCast(error_code)))) {
        .MFILE, .NFILE => std.process.fatal("too many open files: raise 'ulimit -n' or lower --threads", .{}),
        .NOENT => {},
        .ACCES, .PERM, .INVAL => try worker.denied.append(arena, directory),
        else => {
            const message = std.mem.span(strerror(error_code));
            const text = try std.fmt.allocPrint(arena, "{s} (os error {d})", .{ message, error_code });
            try worker.failures.append(arena, text);
        },
    }
}

fn reportMissing(worker: *Worker, directory: *const Node, name: []const u8) !void {
    const arena = worker.arena.allocator();
    try worker.missing.append(arena, .{ .directory = directory, .name = try arena.dupe(u8, name) });
}

fn isIgnoredRoot(worker: *const Worker, directory: *const Node) bool {
    const identity: Scanner.Identity = .{ .device = directory.device, .inode = directory.inode };
    return directory.maybe_parent == worker.scanner.total and worker.scanner.options.ignored_roots.contains(identity);
}

fn keepOrClose(worker: *Worker, directory: *Node, descriptor: std.c.fd_t, has_subdirectories: bool) void {
    if (keeps_parents_open) {
        directory.descriptor = descriptor;
        return;
    }

    if (!has_subdirectories) {
        _ = std.c.close(descriptor);
        return;
    }

    worker.closeKept();
    worker.maybe_kept_directory = directory;
    worker.kept_descriptor = descriptor;
}

fn closeKept(worker: *Worker) void {
    if (worker.maybe_kept_directory != null) {
        _ = std.c.close(worker.kept_descriptor);
        worker.maybe_kept_directory = null;
    }
}

fn visit(worker: *Worker, descriptor: std.c.fd_t, directory: *Node, listed_entry: Entry) !u64 {
    const options = &worker.scanner.options;

    if (options.skips_hidden and isHidden(listed_entry.name)) {
        return 0;
    }

    if (try worker.isIgnored(directory, listed_entry)) {
        return 0;
    }

    const follows_link = options.dereference_links and listed_entry.kind == .symbolic_link;
    var entry = resolve(descriptor, listed_entry, options) catch {
        if (follows_link) {
            try worker.reportMissing(directory, listed_entry.name);
        }

        return 0;
    };

    if (options.maybe_allowed_devices) |allowed_devices| {
        if (!allowed_devices.contains(entry.device)) {
            return 0;
        }
    }

    const is_filtered_out = options.filter.isActive() and !try worker.passesFilter(directory, entry);
    const is_hidden_link = is_filtered_out and entry.kind == .symbolic_link and options.filter.hasPatterns();

    if (is_hidden_link and !options.selection.skipsParents()) {
        return 0;
    }

    const refers_to = referredKind(descriptor, entry, options);

    if (is_filtered_out) {
        if (refers_to == .file) {
            return 0;
        }

        entry.size = 0;
    }

    if (entry.kind == .directory) {
        const identity: Scanner.Identity = .{ .device = entry.device, .inode = entry.inode };

        if (listed_entry.is_incomplete or !options.firmlink_targets.contains(identity)) {
            try worker.visitDirectory(directory, entry, refers_to);
        }

        return 0;
    }

    if (follows_link) {
        if (entry.kind != .file) {
            try worker.reportMissing(directory, entry.name);
        }

        if (options.measure.isCount()) {
            entry.size = 0;
        }
    }

    return worker.visitFile(directory, entry, refers_to);
}

fn visitDirectory(worker: *Worker, parent: *Node, entry: Entry, refers_to: Entry.Kind) !void {
    const node = try worker.createNode(parent, entry, refers_to);
    if (worker.repeatsAncestor(node)) {
        return;
    }

    parent.addChild();

    if (try worker.record(node)) {
        try worker.pending.pushBack(std.heap.smp_allocator, node);
    }
}

fn repeatsAncestor(worker: *const Worker, node: *const Node) bool {
    const options = &worker.scanner.options;

    if (!options.dereference_links or !options.counts_every_link) {
        return false;
    }

    var maybe_ancestor = node.maybe_parent;

    while (maybe_ancestor) |ancestor| {
        if (ancestor.inode == node.inode and ancestor.device == node.device) {
            return true;
        }

        maybe_ancestor = ancestor.maybe_parent;
    }

    return false;
}

fn visitFile(worker: *Worker, directory: *Node, entry: Entry, refers_to: Entry.Kind) !u64 {
    if (worker.scanner.options.selection.skipsParents()) {
        directory.addChild();
    }

    if (worker.mayBeListedTwice(entry)) {
        try worker.links.append(std.heap.smp_allocator, try worker.createNode(directory, entry, refers_to));
        return 0;
    }

    try worker.countFile(entry.name, entry.size, refers_to);
    var candidate = initNode(directory, entry, refers_to);

    if (worker.isAmongLargest(&candidate)) {
        try worker.offer(try worker.createNode(directory, entry, refers_to));
    }

    return entry.size;
}

fn isHidden(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".") and std.unicode.utf8ValidateSlice(name);
}

fn passesFilter(worker: *Worker, directory: *const Node, entry: Entry) !bool {
    const filter = &worker.scanner.options.filter;

    if (!filter.allowsTimes(entry.times)) {
        return false;
    }

    if (!filter.hasPatterns() or worker.scanner.tracksVisits(entry.device)) {
        return true;
    }

    return worker.passesPatterns(directory, entry.name);
}

pub fn passesPatterns(worker: *Worker, directory: *const Node, name: []const u8) !bool {
    const arena = worker.arena.allocator();
    const path = try directory.formatPath(arena, &worker.path_text, name);
    return worker.scanner.options.filter.allowsPath(arena, &worker.regex_scratch, path);
}

fn referredKind(descriptor: std.c.fd_t, entry: Entry, options: *const ScanOptions) Entry.Kind {
    const selects_directories = options.selection == .directories or options.selection == .childless_directories;
    const needs_target = selects_directories or options.groups_types or options.filter.isActive();

    if (entry.kind != .symbolic_link or !needs_target) {
        return entry.kind;
    }

    const target = Entry.read(descriptor, entry.name, true, options.measure) catch return .other;
    return target.kind;
}

pub fn countFile(worker: *Worker, name: []const u8, size: u64, refers_to: Entry.Kind) !void {
    const options = &worker.scanner.options;

    if (!options.groups_types or refers_to != .file) {
        return;
    }

    const type_name = Line.typeName(std.fs.path.basename(name));
    const entry = try worker.file_types.getOrPut(std.heap.smp_allocator, type_name);

    if (!entry.found_existing) {
        entry.key_ptr.* = try worker.arena.allocator().dupe(u8, type_name);
        entry.value_ptr.* = 0;
    }

    entry.value_ptr.* = options.measure.combine(entry.value_ptr.*, size);
}

fn isIgnored(worker: *Worker, directory: *const Node, entry: Entry) !bool {
    const options = &worker.scanner.options;

    if (Scanner.isNamed(&options.ignored_names, directory, entry.name)) {
        return true;
    }

    if (options.ignored_paths.count() == 0 or entry.kind != .symbolic_link) {
        return false;
    }

    const path = try directory.formatPath(worker.arena.allocator(), &worker.path_text, entry.name);
    var real_path_buffer: [std.c.PATH_MAX]u8 = undefined;
    const real_path = std.c.realpath(path, &real_path_buffer) orelse return false;
    return paths.isInsideAny(options.ignored_paths, std.mem.sliceTo(real_path, 0));
}

fn prependPath(worker: *Worker, directory: *const Node, end: usize) PartialPath {
    var start = end;
    var node = directory;

    while (node != worker.scanner.total) {
        if (node.name.len + 1 > start) {
            return .{ .start = start, .maybe_remainder = node };
        }

        start -= node.name.len + 1;
        @memcpy(worker.path_buffer[start..][0..node.name.len], node.name);
        worker.path_buffer[start + node.name.len] = '/';
        node = node.maybe_parent orelse unreachable;
    }

    return .{ .start = start, .maybe_remainder = null };
}

fn mayBeListedTwice(worker: *const Worker, file: Entry) bool {
    const options = &worker.scanner.options;
    const shares_inode = file.link_count > 1 or options.mounts.process_devices.contains(file.device);
    return (shares_inode and !options.counts_every_link) or worker.scanner.tracksVisits(file.device);
}

fn resolve(descriptor: std.c.fd_t, entry: Entry, options: *const ScanOptions) Entry.ReadError!Entry {
    const follows_link = options.dereference_links and entry.kind == .symbolic_link;

    if (!entry.is_incomplete and !follows_link) {
        return entry;
    }

    return Entry.read(descriptor, entry.name, follows_link, options.measure);
}

fn finish(worker: *Worker, scanned: *Node) !void {
    worker.scanner.progress.completeOne();
    var node = scanned;

    while (node.unfinished.fetchSub(1, .acq_rel) == 1) {
        const parent = node.maybe_parent orelse return;

        if (node.descriptor >= 0) {
            _ = std.c.close(node.descriptor);
        }

        if (!worker.scanner.recordsDirectories()) {
            try worker.offer(node);
            parent.absorb(node.getSize(), worker.scanner.options.measure);
        }

        node = parent;
    }
}

fn offer(worker: *Worker, node: *Node) !void {
    if (!worker.isAmongLargest(node)) {
        return;
    }

    if (worker.scanner.options.filter.hasPatterns() and node.getSize() == 0) {
        return worker.empty_matches.append(std.heap.smp_allocator, node);
    }

    if (worker.largest.items.len == worker.largestCapacity()) {
        _ = worker.largest.pop();
    }

    try worker.largest.push(std.heap.smp_allocator, node);

    if (worker.largest.items.len == worker.largestCapacity() and !worker.scanner.hides_empty.load(.monotonic)) {
        const smallest = worker.largest.peek() orelse unreachable;

        if (smallest.getSize() > 0) {
            worker.scanner.hides_empty.store(true, .monotonic);
        }
    }
}

fn isAmongLargest(worker: *const Worker, node: *const Node) bool {
    if (!worker.scanner.isDisplayable(node)) {
        return false;
    }

    if (worker.largest.items.len < worker.largestCapacity()) {
        return true;
    }

    const smallest = worker.largest.peek() orelse return false;
    return Node.displayOrder({}, node, smallest) == .gt;
}

fn largestCapacity(worker: *const Worker) usize {
    return worker.scanner.options.maximum_nodes +| 1;
}

fn createNode(worker: *Worker, parent: *Node, entry: Entry, refers_to: Entry.Kind) !*Node {
    const arena = worker.arena.allocator();
    const node = try arena.create(Node);
    node.* = initNode(parent, entry, refers_to);
    node.name = try arena.dupeSentinel(u8, entry.name, 0);
    node.hides_children = parent.hides_children or Scanner.isNamed(&worker.scanner.options.collapsed_names, parent, entry.name);
    return node;
}

fn initNode(parent: *Node, entry: Entry, refers_to: Entry.Kind) Node {
    return .{
        .maybe_parent = parent,
        .jump = parent.jumpForChild(),
        .maybe_first_child = null,
        .maybe_next_sibling = null,
        .name = entry.name,
        .inode = entry.inode,
        .size = .init(entry.size),
        .unfinished = .init(1),
        .depth = parent.depth + 1,
        .device = entry.device,
        .descriptor = -1,
        .child_count = .init(0),
        .refers_to = refers_to,
        .hides_children = parent.hides_children,
        .is_kept = false,
    };
}
