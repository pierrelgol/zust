const std = @import("std");
const math = std.math;
const mem = std.mem;

const UnicodeTables = @import("UnicodeTables.zig");

const Regex = @This();

instructions: []const Instruction,
suffix: []const Class,
required_bytes: []const u8,

pub const Error = error{ InvalidRegex, RegexTooLarge, OutOfMemory };

pub const Scratch = struct {
    current: std.ArrayList(u32),
    following: std.ArrayList(u32),
    pending: std.ArrayList(u32),
    visited_steps: std.ArrayList(u64),
    step: u64,
    state_key: std.ArrayList(u8),
    states_arena: std.heap.ArenaAllocator,
    states: std.ArrayList(State),
    state_indexes: std.StringHashMapUnmanaged(u32),

    pub const empty: Scratch = .{
        .current = .empty,
        .following = .empty,
        .pending = .empty,
        .visited_steps = .empty,
        .step = 0,
        .state_key = .empty,
        .states_arena = .init(std.heap.page_allocator),
        .states = .empty,
        .state_indexes = .empty,
    };

    fn prepare(scratch: *Scratch, allocator: mem.Allocator, instruction_count: usize) !void {
        const previous_count = scratch.visited_steps.items.len;

        if (previous_count < instruction_count) {
            try scratch.visited_steps.resize(allocator, instruction_count);
            @memset(scratch.visited_steps.items[previous_count..], 0);
        }

        if (scratch.states_arena.queryCapacity() > maximum_states_size) {
            scratch.states = .empty;
            scratch.state_indexes = .empty;
            _ = scratch.states_arena.reset(.{ .retain_with_limit = maximum_states_size / 2 });
        }

        scratch.pending.clearRetainingCapacity();
    }

    fn findState(scratch: *Scratch, allocator: mem.Allocator, regex: *const Regex, maybe_previous: ?u21) !u32 {
        const following = scratch.following.items;
        mem.sortUnstable(u32, following, {}, std.sort.asc(u32));

        scratch.state_key.clearRetainingCapacity();
        try scratch.state_key.appendSlice(allocator, mem.asBytes(&regex));
        try scratch.state_key.append(allocator, previousKind(maybe_previous));
        try scratch.state_key.appendSlice(allocator, mem.sliceAsBytes(following));

        const arena = scratch.states_arena.allocator();
        const index = try scratch.state_indexes.getOrPut(arena, scratch.state_key.items);

        if (!index.found_existing) {
            index.key_ptr.* = try arena.dupe(u8, scratch.state_key.items);
            index.value_ptr.* = @intCast(scratch.states.items.len);
            try scratch.states.append(arena, .{
                .maybe_previous = maybe_previous,
                .following = try arena.dupe(u32, following),
                .targets = @splat(.unknown),
            });
        }

        return index.value_ptr.*;
    }
};

const State = struct {
    maybe_previous: ?u21,
    following: []const u32,
    targets: [ascii_count + 1]Target,
};

const Target = enum(u32) { unknown = math.maxInt(u32), match = math.maxInt(u32) - 1, _ };

const ascii_count = 128;
const maximum_states_size = 4 * 1024 * 1024;

fn previousKind(maybe_previous: ?u21) u8 {
    const previous = maybe_previous orelse return 0;

    return switch (previous) {
        '\n' => 1,
        '\r' => 2,
        else => @as(u8, 3) + @intFromBool(isWord(previous, true)) + @intFromBool(isWord(previous, false)),
    };
}

const Instruction = union(enum) {
    class: Class,
    assertion: Assertion,
    split: struct { u32, u32 },
    jump: u32,
    match,
};

const Assertion = struct {
    kind: Kind,
    is_unicode: bool,

    const Kind = enum {
        text_start,
        text_end,
        line_start,
        line_end,
        carriage_line_start,
        carriage_line_end,
        word_boundary,
        no_word_boundary,
        word_start,
        word_end,
        not_after_word,
        not_before_word,
    };
};

const Position = struct {
    maybe_previous: ?u21,
    maybe_next: ?u21,

    fn satisfies(position: Position, assertion: Assertion) bool {
        const maybe_previous = position.maybe_previous;
        const maybe_next = position.maybe_next;
        const is_after_word = isWord(maybe_previous, assertion.is_unicode);
        const is_before_word = isWord(maybe_next, assertion.is_unicode);

        return switch (assertion.kind) {
            .text_start => maybe_previous == null,
            .text_end => maybe_next == null,
            .line_start => maybe_previous == null or maybe_previous == '\n',
            .line_end => maybe_next == null or maybe_next == '\n',
            .carriage_line_start => maybe_previous == null or maybe_previous == '\n' or
                (maybe_previous == '\r' and maybe_next != '\n'),
            .carriage_line_end => maybe_next == null or maybe_next == '\r' or
                (maybe_next == '\n' and maybe_previous != '\r'),
            .word_boundary => is_after_word != is_before_word,
            .no_word_boundary => is_after_word == is_before_word,
            .word_start => !is_after_word and is_before_word,
            .word_end => is_after_word and !is_before_word,
            .not_after_word => !is_after_word,
            .not_before_word => !is_before_word,
        };
    }
};

const Class = struct {
    items: []const Item,
    is_negated: bool,
    folding: Folding,

    const Folding = enum { none, ascii, unicode };

    const Item = union(enum) {
        range: struct { u21, u21 },
        kind: struct { Kind, bool },
        table: []const UnicodeTables.Range,
        nested: *const Class,
        combination: Combination,
    };

    const Combination = struct {
        operator: Operator,
        left: *const Class,
        right: *const Class,

        fn contains(combination: Combination, codepoint: u21) bool {
            const is_left = combination.left.contains(codepoint);
            const is_right = combination.right.contains(codepoint);

            return switch (combination.operator) {
                .intersection => is_left and is_right,
                .difference => is_left and !is_right,
                .symmetric_difference => is_left != is_right,
            };
        }
    };

    const Operator = enum { intersection, difference, symmetric_difference };

    const Kind = enum { digit, space, word };

    fn onlyByte(class: *const Class) ?u8 {
        if (class.items.len != 1 or class.is_negated or class.folding != .none or class.items[0] != .range) {
            return null;
        }

        const first, const last = class.items[0].range;

        if (first != last or first >= ascii_count) {
            return null;
        }

        return @intCast(first);
    }

    fn contains(class: *const Class, codepoint: u21) bool {
        const is_member = class.containsExactly(codepoint) or class.containsOtherCase(codepoint);
        return is_member != class.is_negated;
    }

    fn containsOtherCase(class: *const Class, codepoint: u21) bool {
        if (class.folding == .none or (class.folding == .ascii and codepoint >= ascii_count)) {
            return false;
        }

        for (UnicodeTables.findCasePairs(codepoint)) |pair| {
            const is_allowed = class.folding == .unicode or pair[1] < ascii_count;

            if (is_allowed and class.containsExactly(pair[1])) {
                return true;
            }
        }

        return false;
    }

    fn containsExactly(class: *const Class, codepoint: u21) bool {
        for (class.items) |item| {
            const is_member = switch (item) {
                .range => |range| codepoint >= range[0] and codepoint <= range[1],
                .kind => |kind| isOfKind(codepoint, kind[0]) != kind[1],
                .table => |table| UnicodeTables.contains(table, codepoint),
                .nested => |nested| nested.contains(codepoint),
                .combination => |combination| combination.contains(codepoint),
            };

            if (is_member) {
                return true;
            }
        }

        return false;
    }
};

const Expression = union(enum) {
    empty,
    class: Class,
    assertion: Assertion,
    sequence: []const Expression,
    alternatives: []const Expression,
    repetition: Repetition,
};

const Repetition = struct {
    expression: *const Expression,
    minimum: u32,
    maybe_maximum: ?u32,
};

const Flags = struct {
    ignores_case: bool,
    is_multiline: bool,
    dot_matches_newline: bool,
    ignores_whitespace: bool,
    is_unicode: bool,
    allows_carriage_return: bool,

    const default: Flags = .{
        .ignores_case = false,
        .is_multiline = false,
        .dot_matches_newline = false,
        .ignores_whitespace = false,
        .is_unicode = true,
        .allows_carriage_return = false,
    };
};

const maximum_instruction_count = 200_000;
const maximum_nesting = 200;
const maximum_expression_depth = 1000;

pub fn compile(arena: mem.Allocator, pattern: []const u8) Error!Regex {
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        return error.InvalidRegex;
    }

    var parser: Parser = .{ .arena = arena, .pattern = pattern, .index = 0, .flags = .default, .nesting = 0, .names = .empty };
    const parsed_expression = try parser.parseAlternatives();

    if (parser.index != pattern.len) {
        return error.InvalidRegex;
    }

    _ = try compileExpression(arena, parsed_expression);
    const expression = try trimOptionalEnds(arena, parsed_expression);

    return .{
        .instructions = try compileExpression(arena, expression),
        .suffix = try findSuffix(arena, expression),
        .required_bytes = try findRequiredBytes(arena, expression),
    };
}

fn compileExpression(arena: mem.Allocator, expression: Expression) Error![]const Instruction {
    var compiler: Compiler = .{ .arena = arena, .instructions = .empty, .depth = 0 };
    try compiler.emitExpression(expression);
    _ = try compiler.emit(.match);
    return compiler.instructions.items;
}

fn trimOptionalEnds(arena: mem.Allocator, expression: Expression) Error!Expression {
    if (expression != .sequence) {
        return expression;
    }

    var parts = try arena.dupe(Expression, expression.sequence);

    while (parts.len > 0 and isOptional(parts[0])) {
        parts = parts[1..];
    }

    while (parts.len > 0 and isOptional(parts[parts.len - 1])) {
        parts = parts[0 .. parts.len - 1];
    }

    if (parts.len > 0) {
        limitToMinimum(&parts[0]);
        limitToMinimum(&parts[parts.len - 1]);
    }

    return .{ .sequence = parts };
}

fn isOptional(expression: Expression) bool {
    return expression == .repetition and expression.repetition.minimum == 0;
}

fn limitToMinimum(expression: *Expression) void {
    if (expression.* == .repetition) {
        expression.repetition.maybe_maximum = expression.repetition.minimum;
    }
}

fn findSuffix(arena: mem.Allocator, expression: Expression) Error![]const Class {
    if (expression != .sequence or expression.sequence.len == 0) {
        return &.{};
    }

    const parts = expression.sequence;
    const last = parts[parts.len - 1];

    if (last != .assertion or last.assertion.kind != .text_end) {
        return &.{};
    }

    var suffix: std.ArrayList(Class) = .empty;
    var remaining = mem.reverseIterator(parts[0 .. parts.len - 1]);

    while (remaining.next()) |part| {
        if (part != .class) {
            break;
        }

        try suffix.append(arena, part.class);
    }

    return suffix.items;
}

fn findRequiredBytes(arena: mem.Allocator, expression: Expression) Error![]const u8 {
    var required_bytes: std.ArrayList(u8) = .empty;

    if (expression != .sequence) {
        return required_bytes.items;
    }

    for (expression.sequence) |part| {
        if (part != .class) {
            continue;
        }

        const byte = part.class.onlyByte() orelse continue;

        if (mem.findScalar(u8, required_bytes.items, byte) == null) {
            try required_bytes.append(arena, byte);
        }
    }

    return required_bytes.items;
}

fn hasRequiredBytes(regex: *const Regex, text: []const u8) bool {
    for (regex.required_bytes) |byte| {
        if (mem.findScalar(u8, text, byte) == null) {
            return false;
        }
    }

    return true;
}

fn hasSuffix(regex: *const Regex, text: []const u8) bool {
    var end = text.len;

    for (regex.suffix) |*class| {
        if (end == 0) {
            return false;
        }

        var start = end - 1;

        while (start > 0 and text[start] & 0xC0 == 0x80) {
            start -= 1;
        }

        var character = text[start..end];

        if (!class.contains(takeCodepoint(&character))) {
            return false;
        }

        end = start;
    }

    return true;
}

pub fn isMatch(regex: *const Regex, allocator: mem.Allocator, scratch: *Scratch, text: []const u8) !bool {
    if (!regex.hasSuffix(text) or !regex.hasRequiredBytes(text)) {
        return false;
    }

    try scratch.prepare(allocator, regex.instructions.len);
    scratch.following.clearRetainingCapacity();

    var state_index = try scratch.findState(allocator, regex, null);
    var remaining = text;

    while (true) {
        var maybe_next: ?u21 = null;

        if (remaining.len > 0) {
            maybe_next = takeCodepoint(&remaining);
        }

        const symbol = maybe_next orelse ascii_count;
        var target: Target = .unknown;

        if (symbol < ascii_count or maybe_next == null) {
            target = scratch.states.items[state_index].targets[symbol];
        }

        if (target == .unknown) {
            target = try regex.step(allocator, scratch, state_index, maybe_next);

            if (symbol < ascii_count or maybe_next == null) {
                scratch.states.items[state_index].targets[symbol] = target;
            }
        }

        if (target == .match) {
            return true;
        }

        if (maybe_next == null) {
            return false;
        }

        state_index = @backingInt(target);
    }
}

fn step(regex: *const Regex, allocator: mem.Allocator, scratch: *Scratch, state_index: u32, maybe_next: ?u21) !Target {
    const state = scratch.states.items[state_index];
    const position: Position = .{ .maybe_previous = state.maybe_previous, .maybe_next = maybe_next };
    scratch.step += 1;
    scratch.current.clearRetainingCapacity();

    for (state.following) |instruction_index| {
        if (try regex.follow(allocator, scratch, instruction_index, position)) {
            return .match;
        }
    }

    if (try regex.follow(allocator, scratch, 0, position)) {
        return .match;
    }

    const codepoint = maybe_next orelse return @fromBackingInt(state_index);
    scratch.following.clearRetainingCapacity();

    for (scratch.current.items) |instruction_index| {
        if (regex.instructions[instruction_index].class.contains(codepoint)) {
            try scratch.following.append(allocator, instruction_index + 1);
        }
    }

    return @fromBackingInt(try scratch.findState(allocator, regex, codepoint));
}

fn follow(regex: *const Regex, allocator: mem.Allocator, scratch: *Scratch, start: u32, position: Position) !bool {
    try scratch.pending.append(allocator, start);

    while (scratch.pending.pop()) |index| {
        if (scratch.visited_steps.items[index] == scratch.step) {
            continue;
        }

        scratch.visited_steps.items[index] = scratch.step;

        switch (regex.instructions[index]) {
            .match => return true,
            .class => try scratch.current.append(allocator, index),
            .jump => |target| try scratch.pending.append(allocator, target),
            .split => |targets| try scratch.pending.appendSlice(allocator, &.{ targets[1], targets[0] }),
            .assertion => |assertion| {
                if (position.satisfies(assertion)) {
                    try scratch.pending.append(allocator, index + 1);
                }
            },
        }
    }

    return false;
}

fn isWord(maybe_codepoint: ?u21, is_unicode: bool) bool {
    const codepoint = maybe_codepoint orelse return false;
    return (is_unicode or codepoint < ascii_count) and isOfKind(codepoint, .word);
}

fn isOfKind(codepoint: u21, kind: Class.Kind) bool {
    if (codepoint < ascii_count) {
        const byte: u8 = @intCast(codepoint);

        return switch (kind) {
            .digit => std.ascii.isDigit(byte),
            .word => byte == '_' or std.ascii.isAlphanumeric(byte),
            .space => std.ascii.isWhitespace(byte),
        };
    }

    return switch (kind) {
        .digit => UnicodeTables.contains(&UnicodeTables.decimal_ranges, codepoint),
        .word => UnicodeTables.contains(&UnicodeTables.word_ranges, codepoint),
        .space => switch (codepoint) {
            0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
            else => false,
        },
    };
}

fn takeCodepoint(remaining: *[]const u8) u21 {
    const text = remaining.*;

    if (text[0] < ascii_count) {
        remaining.* = text[1..];
        return text[0];
    }

    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;

    if (length <= text.len) {
        if (std.unicode.utf8Decode(text[0..length])) |codepoint| {
            remaining.* = text[length..];
            return codepoint;
        } else |_| {}
    }

    remaining.* = text[1..];
    return std.unicode.replacement_character;
}

const Compiler = struct {
    arena: mem.Allocator,
    instructions: std.ArrayList(Instruction),
    depth: usize,

    fn emit(compiler: *Compiler, instruction: Instruction) Error!u32 {
        if (compiler.instructions.items.len == maximum_instruction_count) {
            return error.RegexTooLarge;
        }

        const index: u32 = @intCast(compiler.instructions.items.len);
        try compiler.instructions.append(compiler.arena, instruction);
        return index;
    }

    fn nextIndex(compiler: *const Compiler) u32 {
        return @intCast(compiler.instructions.items.len);
    }

    fn emitExpression(compiler: *Compiler, expression: Expression) Error!void {
        compiler.depth += 1;
        defer compiler.depth -= 1;

        if (compiler.depth > maximum_expression_depth) {
            return error.RegexTooLarge;
        }

        switch (expression) {
            .empty => {},
            .class => |class| _ = try compiler.emit(.{ .class = class }),
            .assertion => |assertion| _ = try compiler.emit(.{ .assertion = assertion }),
            .sequence => |parts| {
                for (parts) |part| {
                    try compiler.emitExpression(part);
                }
            },
            .alternatives => |alternatives| try compiler.emitAlternatives(alternatives),
            .repetition => |repetition| try compiler.emitRepetition(repetition),
        }
    }

    fn emitAlternatives(compiler: *Compiler, alternatives: []const Expression) Error!void {
        var jumps: std.ArrayList(u32) = .empty;

        for (alternatives[0 .. alternatives.len - 1]) |alternative| {
            const split = try compiler.emit(.match);
            try compiler.emitExpression(alternative);
            try jumps.append(compiler.arena, try compiler.emit(.match));
            compiler.instructions.items[split] = .{ .split = .{ split + 1, compiler.nextIndex() } };
        }

        try compiler.emitExpression(alternatives[alternatives.len - 1]);

        for (jumps.items) |jump| {
            compiler.instructions.items[jump] = .{ .jump = compiler.nextIndex() };
        }
    }

    fn emitRepetition(compiler: *Compiler, repetition: Repetition) Error!void {
        const start = compiler.nextIndex();

        for (0..repetition.minimum) |_| {
            try compiler.emitExpression(repetition.expression.*);

            if (compiler.nextIndex() == start) {
                return;
            }
        }

        const maximum = repetition.maybe_maximum orelse {
            const split = try compiler.emit(.match);
            try compiler.emitExpression(repetition.expression.*);
            _ = try compiler.emit(.{ .jump = split });
            compiler.instructions.items[split] = .{ .split = .{ split + 1, compiler.nextIndex() } };
            return;
        };

        var splits: std.ArrayList(u32) = .empty;

        for (repetition.minimum..maximum) |_| {
            try splits.append(compiler.arena, try compiler.emit(.match));
            try compiler.emitExpression(repetition.expression.*);
        }

        for (splits.items) |split| {
            compiler.instructions.items[split] = .{ .split = .{ split + 1, compiler.nextIndex() } };
        }
    }
};

const Parser = struct {
    arena: mem.Allocator,
    pattern: []const u8,
    index: usize,
    flags: Flags,
    nesting: usize,
    names: std.StringHashMapUnmanaged(void),

    fn parseAlternatives(parser: *Parser) Error!Expression {
        const outer_flags = parser.flags;
        defer parser.flags = outer_flags;

        var alternatives: std.ArrayList(Expression) = .empty;
        try alternatives.append(parser.arena, try parser.parseSequence());

        while (parser.takeIf('|')) {
            try alternatives.append(parser.arena, try parser.parseSequence());
        }

        if (alternatives.items.len == 1) {
            return alternatives.items[0];
        }

        return .{ .alternatives = alternatives.items };
    }

    fn parseSequence(parser: *Parser) Error!Expression {
        var parts: std.ArrayList(Expression) = .empty;

        while (true) {
            parser.skipIgnored();
            const codepoint = parser.peek() orelse break;

            if (codepoint == '|' or codepoint == ')') {
                break;
            }

            const start = parser.index;
            const expression = try parser.parseAtom();
            const is_flag_group = expression == .empty and mem.startsWith(u8, parser.pattern[start..], "(?") and
                mem.findScalar(u8, parser.pattern[start..parser.index], ':') == null;

            if (is_flag_group) {
                continue;
            }

            try parts.append(parser.arena, try parser.parseRepetitions(expression));
        }

        return .{ .sequence = parts.items };
    }

    fn parseRepetitions(parser: *Parser, repeated: Expression) Error!Expression {
        var expression = repeated;

        while (true) {
            parser.skipIgnored();
            const minimum, const maybe_maximum = try parser.parseBounds() orelse return expression;
            _ = parser.takeIf('?');

            const inner = try parser.arena.create(Expression);
            inner.* = expression;
            expression = .{ .repetition = .{
                .expression = inner,
                .minimum = minimum,
                .maybe_maximum = maybe_maximum,
            } };
        }
    }

    fn parseBounds(parser: *Parser) Error!?struct { u32, ?u32 } {
        const codepoint = parser.peek() orelse return null;

        switch (codepoint) {
            '*', '+', '?', '{' => parser.index += 1,
            else => return null,
        }

        switch (codepoint) {
            '*' => return .{ 0, null },
            '+' => return .{ 1, null },
            '?' => return .{ 0, 1 },
            else => {},
        }

        const bounds = try parser.takeBraced();

        const minimum_text, const maximum_text = mem.cutScalar(u8, bounds, ',') orelse {
            const count = try parseCount(bounds);
            return .{ count, count };
        };

        const minimum = try parseCount(minimum_text);

        if (maximum_text.len == 0) {
            return .{ minimum, null };
        }

        const maximum = try parseCount(maximum_text);

        if (maximum < minimum) {
            return error.InvalidRegex;
        }

        return .{ minimum, maximum };
    }

    fn parseCount(text: []const u8) Error!u32 {
        const digits = mem.trim(u8, text, " ");

        if (mem.findAny(u8, digits, "+-_") != null) {
            return error.InvalidRegex;
        }

        const count = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidRegex;

        if (count > maximum_instruction_count) {
            return error.RegexTooLarge;
        }

        return count;
    }

    fn parseAtom(parser: *Parser) Error!Expression {
        const codepoint = parser.take() orelse return error.InvalidRegex;

        return switch (codepoint) {
            '(' => parser.parseGroup(),
            '[' => .{ .class = try parser.checkClass(try parser.parseClass()) },
            '\\' => parser.parseEscape(),
            '.' => .{ .class = try parser.checkClass(try parser.dotClass()) },
            '^' => parser.lineAssertion(.text_start, .line_start, .carriage_line_start),
            '$' => parser.lineAssertion(.text_end, .line_end, .carriage_line_end),
            '*', '+', '?', '{' => error.InvalidRegex,
            else => .{ .class = try parser.literalClass(codepoint) },
        };
    }

    fn assertionOf(parser: *const Parser, kind: Assertion.Kind) Expression {
        return .{ .assertion = .{ .kind = kind, .is_unicode = parser.flags.is_unicode } };
    }

    fn lineAssertion(parser: *const Parser, whole: Assertion.Kind, line: Assertion.Kind, carriage_line: Assertion.Kind) Expression {
        if (!parser.flags.is_multiline) {
            return parser.assertionOf(whole);
        }

        if (parser.flags.allows_carriage_return) {
            return parser.assertionOf(carriage_line);
        }

        return parser.assertionOf(line);
    }

    fn folding(parser: *const Parser) Class.Folding {
        if (!parser.flags.ignores_case) {
            return .none;
        }

        if (parser.flags.is_unicode) {
            return .unicode;
        }

        return .ascii;
    }

    fn checkClass(parser: *const Parser, class: Class) Error!Class {
        if (!parser.flags.is_unicode and class.contains(ascii_count)) {
            return error.InvalidRegex;
        }

        return class;
    }

    fn dotClass(parser: *const Parser) Error!Class {
        var items: std.ArrayList(Class.Item) = .empty;

        if (!parser.flags.dot_matches_newline) {
            try items.append(parser.arena, literalItem('\n'));

            if (parser.flags.allows_carriage_return) {
                try items.append(parser.arena, literalItem('\r'));
            }
        }

        return .{ .items = items.items, .is_negated = true, .folding = .none };
    }

    fn literalClass(parser: *const Parser, codepoint: u21) Error!Class {
        const items = try parser.arena.alloc(Class.Item, 1);
        items[0] = .{ .range = .{ codepoint, codepoint } };
        return .{ .items = items, .is_negated = false, .folding = parser.folding() };
    }

    fn parseGroup(parser: *Parser) Error!Expression {
        parser.nesting += 1;
        defer parser.nesting -= 1;

        if (parser.nesting > maximum_nesting) {
            return error.RegexTooLarge;
        }

        const outer_flags = parser.flags;

        if (parser.takeIf('?')) {
            if (parser.takeName()) |name| {
                const addition = try parser.names.getOrPut(parser.arena, name);

                if (addition.found_existing or !try parser.isGroupName(name)) {
                    return error.InvalidRegex;
                }
            } else {
                try parser.parseFlags();

                if (parser.takeIf(')')) {
                    return .empty;
                }

                if (!parser.takeIf(':')) {
                    return error.InvalidRegex;
                }
            }
        }

        const expression = try parser.parseAlternatives();
        parser.flags = outer_flags;

        if (!parser.takeIf(')')) {
            return error.InvalidRegex;
        }

        return expression;
    }

    fn isGroupName(parser: *const Parser, name: []const u8) Error!bool {
        const alphabetic = try UnicodeTables.findProperty(parser.arena, "alphabetic") orelse unreachable;
        const numeric = try UnicodeTables.findProperty(parser.arena, "n") orelse unreachable;
        var remaining = name;

        while (remaining.len > 0) {
            const is_first = remaining.len == name.len;
            const codepoint = takeCodepoint(&remaining);
            const is_bracket_or_dot = codepoint == '.' or codepoint == '[' or codepoint == ']';
            const is_later_symbol = !is_first and (is_bracket_or_dot or UnicodeTables.contains(numeric, codepoint));

            if (codepoint != '_' and !is_later_symbol and !UnicodeTables.contains(alphabetic, codepoint)) {
                return false;
            }
        }

        return name.len > 0;
    }

    fn takeName(parser: *Parser) ?[]const u8 {
        const remaining = parser.pattern[parser.index..];
        const after_prefix = mem.cutPrefix(u8, remaining, "P<") orelse mem.cutPrefix(u8, remaining, "<") orelse return null;
        const name, const rest = mem.cutScalar(u8, after_prefix, '>') orelse return null;
        parser.index = parser.pattern.len - rest.len;
        return name;
    }

    fn parseFlags(parser: *Parser) Error!void {
        const start = parser.index;
        var is_enabled = true;

        while (parser.peek()) |codepoint| {
            const given = parser.pattern[start..parser.index];

            if (codepoint == ')' or codepoint == ':') {
                if (mem.endsWith(u8, given, "-") or (given.len == 0 and codepoint == ')')) {
                    return error.InvalidRegex;
                }

                return;
            }

            if (codepoint < ascii_count and mem.findScalar(u8, given, @intCast(codepoint)) != null) {
                return error.InvalidRegex;
            }

            switch (codepoint) {
                'i' => parser.flags.ignores_case = is_enabled,
                'm' => parser.flags.is_multiline = is_enabled,
                's' => parser.flags.dot_matches_newline = is_enabled,
                'x' => parser.flags.ignores_whitespace = is_enabled,
                'u' => parser.flags.is_unicode = is_enabled,
                'R' => parser.flags.allows_carriage_return = is_enabled,
                'U' => {},
                '-' => is_enabled = false,
                else => return error.InvalidRegex,
            }

            parser.index += 1;
        }

        return error.InvalidRegex;
    }

    fn parseEscape(parser: *Parser) Error!Expression {
        const codepoint = parser.peek() orelse return error.InvalidRegex;

        const maybe_assertion: ?Assertion.Kind = switch (codepoint) {
            'A' => .text_start,
            'z' => .text_end,
            'b' => .word_boundary,
            'B' => .no_word_boundary,
            '<' => .word_start,
            '>' => .word_end,
            else => null,
        };

        if (maybe_assertion) |assertion| {
            parser.index += 1;

            if (assertion == .word_boundary) {
                return parser.assertionOf(parser.takeWordEdge() orelse assertion);
            }

            return parser.assertionOf(assertion);
        }

        const is_byte = mem.startsWith(u8, parser.pattern[parser.index..], "x") and !mem.startsWith(u8, parser.pattern[parser.index..], "x{");
        const items = try parser.arena.alloc(Class.Item, 1);
        items[0] = try parser.parseEscapedItem();
        const class: Class = .{ .items = items, .is_negated = false, .folding = parser.folding() };

        if (is_byte and !parser.flags.is_unicode and items[0].range[0] >= ascii_count) {
            return error.InvalidRegex;
        }

        return .{ .class = class };
    }

    fn takeWordEdge(parser: *Parser) ?Assertion.Kind {
        const edges: std.StaticStringMap(Assertion.Kind) = .initComptime(.{
            .{ "start", .word_start },
            .{ "end", .word_end },
            .{ "start-half", .not_after_word },
            .{ "end-half", .not_before_word },
        });

        const start = parser.index;

        if (parser.takeIf('{')) {
            const name = parser.takeBraced() catch "";

            if (edges.get(name)) |edge| {
                return edge;
            }
        }

        parser.index = start;
        return null;
    }

    fn takeBraced(parser: *Parser) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;

        while (true) {
            parser.skipIgnored();
            const start = parser.index;
            const codepoint = parser.take() orelse return error.InvalidRegex;

            if (codepoint == '}') {
                return text.items;
            }

            try text.appendSlice(parser.arena, parser.pattern[start..parser.index]);
        }
    }

    fn kindItem(parser: *const Parser, kind: Class.Kind, is_negated: bool) Error!Class.Item {
        if (parser.flags.is_unicode) {
            return .{ .kind = .{ kind, is_negated } };
        }

        if (is_negated) {
            return error.InvalidRegex;
        }

        const nested = try parser.arena.create(Class);
        nested.* = .{ .items = named_classes.get(@tagName(kind)) orelse unreachable, .is_negated = false, .folding = .none };
        return .{ .nested = nested };
    }

    fn parseProperty(parser: *Parser, is_uppercase: bool) Error!Class.Item {
        if (!parser.flags.is_unicode) {
            return error.InvalidRegex;
        }

        parser.skipIgnored();
        const start = parser.index;
        const codepoint = parser.take() orelse return error.InvalidRegex;
        var text = parser.pattern[start..parser.index];

        if (codepoint == '{') {
            text = try parser.takeBraced();
        }

        const is_unequal = mem.find(u8, text, "!=") != null;
        const name = try parser.findPropertyName(text);
        const table = try UnicodeTables.findProperty(parser.arena, name) orelse return error.InvalidRegex;
        const items = try parser.arena.dupe(Class.Item, &.{.{ .table = table }});
        const nested = try parser.arena.create(Class);
        nested.* = .{ .items = items, .is_negated = is_uppercase != is_unequal, .folding = parser.folding() };
        return .{ .nested = nested };
    }

    fn findPropertyName(parser: *const Parser, text: []const u8) Error![]const u8 {
        const kinds: std.StaticStringMap([]const u8) = .initComptime(.{
            .{ "age", "age" },
            .{ "gc", "gc" },
            .{ "generalcategory", "gc" },
            .{ "gcb", "gcb" },
            .{ "graphemeclusterbreak", "gcb" },
            .{ "sb", "sb" },
            .{ "sentencebreak", "sb" },
            .{ "sc", "sc" },
            .{ "script", "sc" },
            .{ "scx", "scx" },
            .{ "scriptextensions", "scx" },
            .{ "wb", "wb" },
            .{ "wordbreak", "wb" },
        });

        const kind_text, const value = mem.cut(u8, text, "!=") orelse
            mem.cutScalar(u8, text, ':') orelse
            mem.cutScalar(u8, text, '=') orelse
            return parser.normalizeProperty(text);

        const kind = kinds.get(try parser.normalizeProperty(kind_text)) orelse return error.InvalidRegex;
        return mem.concat(parser.arena, u8, &.{ kind, "=", try parser.normalizeProperty(value) });
    }

    fn normalizeProperty(parser: *const Parser, text: []const u8) Error![]const u8 {
        const has_prefix = std.ascii.startsWithIgnoreCase(text, "is");
        var normalized: std.ArrayList(u8) = .empty;

        for (text[2 * @as(usize, @intFromBool(has_prefix)) ..]) |byte| {
            switch (byte) {
                ' ', '_', '-', ascii_count...255 => {},
                else => try normalized.append(parser.arena, std.ascii.toLower(byte)),
            }
        }

        if (has_prefix and mem.eql(u8, normalized.items, "c")) {
            return "isc";
        }

        return normalized.items;
    }

    fn parseEscapedItem(parser: *Parser) Error!Class.Item {
        const codepoint = parser.take() orelse return error.InvalidRegex;

        return switch (codepoint) {
            'd' => parser.kindItem(.digit, false),
            'D' => parser.kindItem(.digit, true),
            's' => parser.kindItem(.space, false),
            'S' => parser.kindItem(.space, true),
            'w' => parser.kindItem(.word, false),
            'W' => parser.kindItem(.word, true),
            'n' => literalItem('\n'),
            't' => literalItem('\t'),
            'r' => literalItem('\r'),
            'f' => literalItem(0x0C),
            'v' => literalItem(0x0B),
            'a' => literalItem(0x07),
            'x' => literalItem(try parser.parseHexadecimal(2)),
            'u' => literalItem(try parser.parseHexadecimal(4)),
            'U' => literalItem(try parser.parseHexadecimal(8)),
            'p' => parser.parseProperty(false),
            'P' => parser.parseProperty(true),
            else => {
                if (codepoint > 127 or std.ascii.isAlphanumeric(@intCast(codepoint))) {
                    return error.InvalidRegex;
                }

                return literalItem(codepoint);
            },
        };
    }

    fn literalItem(codepoint: u21) Class.Item {
        return .{ .range = .{ codepoint, codepoint } };
    }

    fn parseHexadecimal(parser: *Parser, digit_count: usize) Error!u21 {
        parser.skipIgnored();

        if (parser.takeIf('{')) {
            return parseCodepoint(try parser.takeBraced());
        }

        var digits: [8]u8 = undefined;

        for (digits[0..digit_count]) |*digit| {
            parser.skipIgnored();
            const codepoint = parser.take() orelse return error.InvalidRegex;
            digit.* = math.cast(u8, codepoint) orelse return error.InvalidRegex;
        }

        return parseCodepoint(digits[0..digit_count]);
    }

    fn parseCodepoint(digits: []const u8) Error!u21 {
        if (mem.findAny(u8, digits, "+-_") != null) {
            return error.InvalidRegex;
        }

        const codepoint = std.fmt.parseInt(u21, digits, 16) catch return error.InvalidRegex;

        if (!std.unicode.utf8ValidCodepoint(codepoint)) {
            return error.InvalidRegex;
        }

        return codepoint;
    }

    fn parseClass(parser: *Parser) Error!Class {
        parser.nesting += 1;
        defer parser.nesting -= 1;

        if (parser.nesting > maximum_nesting) {
            return error.RegexTooLarge;
        }

        parser.skipIgnored();
        const is_negated = parser.takeIf('^');
        parser.skipIgnored();
        var items: std.ArrayList(Class.Item) = .empty;
        var maybe_pending: ?PendingOperation = null;
        var operator_count: usize = 0;

        while (parser.takeIf('-')) {
            try items.append(parser.arena, literalItem('-'));
            parser.skipIgnored();
        }

        if (items.items.len == 0 and parser.takeIf(']')) {
            try items.append(parser.arena, literalItem(']'));
        }

        while (true) {
            parser.skipIgnored();

            if (parser.takeOperator()) |operator| {
                operator_count += 1;

                if (operator_count > maximum_nesting) {
                    return error.RegexTooLarge;
                }

                const left = try parser.finishOperand(maybe_pending, items.items);
                maybe_pending = .{ .operator = operator, .left = left };
                items = .empty;
                continue;
            }

            const codepoint = parser.take() orelse return error.InvalidRegex;

            if (codepoint == ']') {
                break;
            }

            if (codepoint == '[') {
                try items.append(parser.arena, try parser.parseNestedClass());
                continue;
            }

            const first = try parser.classItem(codepoint);
            try items.append(parser.arena, try parser.parseRange(first));
        }

        var class = try parser.finishOperand(maybe_pending, items.items);
        class.is_negated = is_negated;
        return class;
    }

    const PendingOperation = struct {
        operator: Class.Operator,
        left: Class,
    };

    fn finishOperand(parser: *Parser, maybe_pending: ?PendingOperation, items: []const Class.Item) Error!Class {
        const operand: Class = .{ .items = items, .is_negated = false, .folding = parser.folding() };
        const pending = maybe_pending orelse return operand;
        const sides = try parser.arena.dupe(Class, &.{ pending.left, operand });
        const combined = try parser.arena.dupe(Class.Item, &.{.{ .combination = .{
            .operator = pending.operator,
            .left = &sides[0],
            .right = &sides[1],
        } }});
        return .{ .items = combined, .is_negated = false, .folding = .none };
    }

    fn takeOperator(parser: *Parser) ?Class.Operator {
        const operators = [_]struct { []const u8, Class.Operator }{
            .{ "&&", .intersection },
            .{ "--", .difference },
            .{ "~~", .symmetric_difference },
        };

        for (operators) |operator| {
            if (mem.startsWith(u8, parser.pattern[parser.index..], operator[0])) {
                parser.index += operator[0].len;
                return operator[1];
            }
        }

        return null;
    }

    fn classItem(parser: *Parser, codepoint: u21) Error!Class.Item {
        if (codepoint == '\\') {
            const item = try parser.parseEscapedItem();
            const byte = parser.pattern[parser.index - 1];

            if (byte == '<' or byte == '>') {
                return error.InvalidRegex;
            }

            return item;
        }

        if (!parser.flags.is_unicode and codepoint >= ascii_count) {
            return error.InvalidRegex;
        }

        return literalItem(codepoint);
    }

    fn parseRange(parser: *Parser, first: Class.Item) Error!Class.Item {
        parser.skipIgnored();
        const start = parser.index;

        if (!parser.takeIf('-')) {
            return first;
        }

        parser.skipIgnored();
        const following = parser.peek() orelse return error.InvalidRegex;

        if (following == ']' or following == '-') {
            parser.index = start;
            return first;
        }

        if (first != .range) {
            return error.InvalidRegex;
        }

        const last = try parser.classItem(parser.take() orelse return error.InvalidRegex);

        if (last != .range or last.range[0] < first.range[0]) {
            return error.InvalidRegex;
        }

        return .{ .range = .{ first.range[0], last.range[0] } };
    }

    fn parseNestedClass(parser: *Parser) Error!Class.Item {
        const nested = try parser.arena.create(Class);

        nested.* = try parser.checkClass(parser.takeNamedClass() orelse try parser.parseClass());
        return .{ .nested = nested };
    }

    fn takeNamedClass(parser: *Parser) ?Class {
        const after_colon = mem.cutPrefix(u8, parser.pattern[parser.index..], ":") orelse return null;
        const is_negated = mem.startsWith(u8, after_colon, "^");
        const name, const rest = mem.cut(u8, mem.cutPrefix(u8, after_colon, "^") orelse after_colon, ":]") orelse return null;
        const items = named_classes.get(name) orelse return null;
        parser.index = parser.pattern.len - rest.len;
        return .{ .items = items, .is_negated = is_negated, .folding = parser.folding() };
    }

    fn skipIgnored(parser: *Parser) void {
        if (!parser.flags.ignores_whitespace) {
            return;
        }

        while (parser.peek()) |codepoint| {
            if (codepoint == '#') {
                const length = mem.findScalar(u8, parser.pattern[parser.index..], '\n') orelse parser.pattern.len - parser.index;
                parser.index += length;
            } else if (isOfKind(codepoint, .space)) {
                _ = parser.take();
            } else {
                return;
            }
        }
    }

    fn peek(parser: *const Parser) ?u21 {
        if (parser.index == parser.pattern.len) {
            return null;
        }

        var remaining = parser.pattern[parser.index..];
        return takeCodepoint(&remaining);
    }

    fn take(parser: *Parser) ?u21 {
        if (parser.index == parser.pattern.len) {
            return null;
        }

        var remaining = parser.pattern[parser.index..];
        const codepoint = takeCodepoint(&remaining);
        parser.index = parser.pattern.len - remaining.len;
        return codepoint;
    }

    fn takeIf(parser: *Parser, expected: u21) bool {
        if (parser.peek() != expected) {
            return false;
        }

        _ = parser.take();
        return true;
    }
};

const named_classes: std.StaticStringMap([]const Class.Item) = .initComptime(.{
    .{ "alnum", &[_]Class.Item{ span('0', '9'), span('A', 'Z'), span('a', 'z') } },
    .{ "alpha", &[_]Class.Item{ span('A', 'Z'), span('a', 'z') } },
    .{ "ascii", &[_]Class.Item{span(0, 127)} },
    .{ "blank", &[_]Class.Item{ span(' ', ' '), span('\t', '\t') } },
    .{ "cntrl", &[_]Class.Item{ span(0, 31), span(127, 127) } },
    .{ "digit", &[_]Class.Item{span('0', '9')} },
    .{ "graph", &[_]Class.Item{span('!', '~')} },
    .{ "lower", &[_]Class.Item{span('a', 'z')} },
    .{ "print", &[_]Class.Item{span(' ', '~')} },
    .{ "punct", &[_]Class.Item{ span('!', '/'), span(':', '@'), span('[', '`'), span('{', '~') } },
    .{ "space", &[_]Class.Item{ span('\t', '\r'), span(' ', ' ') } },
    .{ "upper", &[_]Class.Item{span('A', 'Z')} },
    .{ "word", &[_]Class.Item{ span('0', '9'), span('A', 'Z'), span('a', 'z'), span('_', '_') } },
    .{ "xdigit", &[_]Class.Item{ span('0', '9'), span('A', 'F'), span('a', 'f') } },
});

fn span(first: u21, last: u21) Class.Item {
    return .{ .range = .{ first, last } };
}

fn expectMatch(expected: bool, pattern: []const u8, text: []const u8) !void {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const regex = try compile(arena, pattern);
    var scratch: Scratch = .empty;
    errdefer std.debug.print("{s} on {s}\n", .{ pattern, text });
    try std.testing.expectEqual(expected, try regex.isMatch(arena, &scratch, text));
}

test "patterns match like the regex crate" {
    try expectMatch(true, "", "anything");
    try expectMatch(true, "\\.zig$", "src/main.zig");
    try expectMatch(false, "\\.zig$", "src/main.zig.zon");
    try expectMatch(true, "^src/", "src/main.zig");
    try expectMatch(false, "^main", "src/main.zig");
    try expectMatch(true, "(foo|ba[rz])+\\d{2,3}$", "xbazfoo123");
    try expectMatch(false, "^(foo|ba[rz])+\\d{2,3}$", "foo1");
    try expectMatch(true, "(?i)README", "docs/readme.md");
    try expectMatch(true, "a(?i:B)c", "abc");
    try expectMatch(false, "a(?i:B)c", "abC");
    try expectMatch(false, "a.c", "a\nc");
    try expectMatch(true, "(?s)a.c", "a\nc");
    try expectMatch(true, "\\bcat\\b", "a cat sat");
    try expectMatch(false, "\\bcat\\b", "concatenate");
    try expectMatch(true, "[^/]+/[[:upper:]]\\w*$", "src/Args");
    try expectMatch(true, "x{0}y", "y");
    try expectMatch(true, "((((x{0}){9999}){9999}){9999}){9999}y", "y");
    try expectMatch(true, "(a*)*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaab");
    try expectMatch(false, "(a*)*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try expectMatch(true, "[]a]", "]");
    try expectMatch(true, "[a-]", "-");
    try expectMatch(false, "[--A-Z]", ".");
    try expectMatch(false, "(?x)[ a - c ]", " ");
    try expectMatch(true, "(?x)[ a - c ]", "b");
    try expectMatch(true, "[]-]", "-");
    try expectMatch(true, "\\<cat\\>", "a cat sat");
    try expectMatch(false, "\\<cat\\>", "concatenate");
    try expectMatch(true, "é{2}", "éé");
    try expectMatch(true, "\\x{e9}", "é");
    try expectMatch(true, "(?P<name>a)(?<other>b)", "ab");
    try expectMatch(true, "[a-z&&[^b]]", "a");
    try expectMatch(false, "[a-z&&[^b]]", "b");
    try expectMatch(false, "[a-c--b]", "b");
    try expectMatch(true, "[a-c~~b-d]", "d");
    try expectMatch(false, "[a-c~~b-d]", "b");
    try expectMatch(true, "\\b{start}cat\\b{end}", "a cat");
    try expectMatch(true, "\\d", "٣");
    try expectMatch(true, "a*b+c{2,}", "bcc");
    try expectMatch(false, "a*b+c{2,}", "abc");
    try expectMatch(false, "a*^b", "ab");
    try expectMatch(true, "é.\\.py$", "aéb.py");
    try expectMatch(false, "é.\\.py$", "é.py");
    try expectMatch(true, "^\\p{Greek}+$", "αβγ");
    try expectMatch(false, "^\\p{Greek}+$", "abc");
    try expectMatch(true, "^\\pL\\P{L}$", "é1");
    try expectMatch(true, "^\\p{gc!=Lu}[^\\p{Script: Latin}]$", "aя");
    try expectMatch(true, "(?i)^\\p{Lu}k$", "a\u{212A}");
    try expectMatch(false, "(?i-u)^k$", "\u{212A}");
    try expectMatch(false, "(?-u)^\\w$", "é");
    try expectMatch(true, "(?Rm)^b$", "a\r\nb\r\nc");
    try expectMatch(true, "(?x)\\x 6 1 \\p{ L u }", "aB");
}

test "invalid patterns are rejected" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    const patterns = [_][]const u8{
        "(",
        ")",
        "[",
        "[a",
        "*a",
        "a{2,1}",
        "a{x}",
        "\\q",
        "[z-a]",
        "(?P<>a)",
        "\\",
        "(?)",
        "(?ii)",
        "(?i-)",
        "a{+1}",
        "(?P<n>a)(?P<n>b)",
        "\\p{Klingon}",
        "\\p{L",
        "(?-u).",
        "(?-u)\\W",
    };

    for (patterns) |pattern| {
        try std.testing.expectError(error.InvalidRegex, compile(arena, pattern));
    }

    try std.testing.expectError(error.RegexTooLarge, compile(arena, "a" ++ &@as([20_000]u8, @splat('*'))));
    try std.testing.expectError(error.RegexTooLarge, compile(arena, "((a{999}){999}){999}"));
}
