const std = @import("std");
const math = std.math;
const mem = std.mem;

const Regex = @This();

instructions: []const Instruction,

pub const Error = error{ InvalidRegex, UnsupportedRegex, RegexTooLarge, OutOfMemory };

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

    if (previous == '\n') {
        return 1;
    }

    return @as(u8, 2) + @intFromBool(isWord(previous));
}

const Instruction = union(enum) {
    class: Class,
    assertion: Assertion,
    split: struct { u32, u32 },
    jump: u32,
    match,
};

const Assertion = enum {
    text_start,
    text_end,
    line_start,
    line_end,
    word_boundary,
    no_word_boundary,
    word_start,
    word_end,
};

const Position = struct {
    maybe_previous: ?u21,
    maybe_next: ?u21,

    fn satisfies(position: Position, assertion: Assertion) bool {
        const is_after_word = isWord(position.maybe_previous);
        const is_before_word = isWord(position.maybe_next);

        return switch (assertion) {
            .text_start => position.maybe_previous == null,
            .text_end => position.maybe_next == null,
            .line_start => position.maybe_previous == null or position.maybe_previous == '\n',
            .line_end => position.maybe_next == null or position.maybe_next == '\n',
            .word_boundary => is_after_word != is_before_word,
            .no_word_boundary => is_after_word == is_before_word,
            .word_start => !is_after_word and is_before_word,
            .word_end => is_after_word and !is_before_word,
        };
    }
};

const Class = struct {
    items: []const Item,
    is_negated: bool,
    ignores_case: bool,

    const Item = union(enum) {
        range: struct { u21, u21 },
        kind: struct { Kind, bool },
        nested: *const Class,
    };

    const Kind = enum { digit, space, word };

    fn contains(class: *const Class, codepoint: u21) bool {
        var is_member = class.containsExactly(codepoint);

        if (class.ignores_case and !is_member) {
            is_member = class.containsExactly(@intCast(towlower(codepoint))) or
                class.containsExactly(@intCast(towupper(codepoint)));
        }

        return is_member != class.is_negated;
    }

    fn containsExactly(class: *const Class, codepoint: u21) bool {
        for (class.items) |item| {
            const is_member = switch (item) {
                .range => |range| codepoint >= range[0] and codepoint <= range[1],
                .kind => |kind| isOfKind(codepoint, kind[0]) != kind[1],
                .nested => |nested| nested.contains(codepoint),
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

    const default: Flags = .{
        .ignores_case = false,
        .is_multiline = false,
        .dot_matches_newline = false,
        .ignores_whitespace = false,
    };
};

const maximum_instruction_count = 200_000;
const maximum_nesting = 200;
const maximum_expression_depth = 1000;

extern "c" fn iswalnum(c_uint) c_int;
extern "c" fn wcwidth(c_int) c_int;
extern "c" fn towlower(c_uint) c_uint;
extern "c" fn towupper(c_uint) c_uint;

pub fn compile(arena: mem.Allocator, pattern: []const u8) Error!Regex {
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        return error.InvalidRegex;
    }

    var parser: Parser = .{ .arena = arena, .pattern = pattern, .index = 0, .flags = .default, .nesting = 0 };
    const expression = try parser.parseAlternatives();

    if (parser.index != pattern.len) {
        return error.InvalidRegex;
    }

    var compiler: Compiler = .{ .arena = arena, .instructions = .empty, .depth = 0 };
    try compiler.emitExpression(expression);
    _ = try compiler.emit(.match);

    return .{ .instructions = compiler.instructions.items };
}

pub fn isMatch(regex: *const Regex, allocator: mem.Allocator, scratch: *Scratch, text: []const u8) !bool {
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

fn isWord(maybe_codepoint: ?u21) bool {
    const codepoint = maybe_codepoint orelse return false;
    return isOfKind(codepoint, .word);
}

fn isOfKind(codepoint: u21, kind: Class.Kind) bool {
    return switch (kind) {
        .digit => codepoint >= '0' and codepoint <= '9',
        .word => codepoint == '_' or iswalnum(codepoint) != 0 or isCombiningMark(codepoint),
        .space => switch (codepoint) {
            ' ', '\t'...'\r', 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
            else => false,
        },
    };
}

fn isCombiningMark(codepoint: u21) bool {
    const is_format_control = codepoint == 0x200B or (codepoint >= 0x200E and codepoint <= 0x206F);
    return codepoint > 127 and !is_format_control and wcwidth(codepoint) == 0;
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

        const length = mem.findScalar(u8, parser.pattern[parser.index..], '}') orelse return error.InvalidRegex;
        const bounds = parser.pattern[parser.index..][0..length];
        parser.index += length + 1;

        const minimum_text, const maximum_text = mem.cutScalar(u8, bounds, ',') orelse {
            const count = try parseCount(bounds);
            return .{ count, count };
        };

        const minimum = try parseCount(minimum_text);

        if (mem.trim(u8, maximum_text, " ").len == 0) {
            return .{ minimum, null };
        }

        const maximum = try parseCount(maximum_text);

        if (maximum < minimum) {
            return error.InvalidRegex;
        }

        return .{ minimum, maximum };
    }

    fn parseCount(text: []const u8) Error!u32 {
        const count = std.fmt.parseInt(u32, mem.trim(u8, text, " "), 10) catch return error.InvalidRegex;

        if (count > maximum_instruction_count) {
            return error.RegexTooLarge;
        }

        return count;
    }

    fn parseAtom(parser: *Parser) Error!Expression {
        const codepoint = parser.take() orelse return error.InvalidRegex;

        return switch (codepoint) {
            '(' => parser.parseGroup(),
            '[' => .{ .class = try parser.parseClass() },
            '\\' => parser.parseEscape(),
            '.' => .{ .class = try parser.dotClass() },
            '^' => .{ .assertion = parser.lineAssertion(.text_start, .line_start) },
            '$' => .{ .assertion = parser.lineAssertion(.text_end, .line_end) },
            '*', '+', '?', '{' => error.InvalidRegex,
            else => .{ .class = try parser.literalClass(codepoint) },
        };
    }

    fn lineAssertion(parser: *const Parser, whole: Assertion, line: Assertion) Assertion {
        if (parser.flags.is_multiline) {
            return line;
        }

        return whole;
    }

    fn dotClass(parser: *const Parser) Error!Class {
        var class = try parser.literalClass('\n');
        class.is_negated = true;
        class.ignores_case = false;

        if (parser.flags.dot_matches_newline) {
            class.items = &.{};
        }

        return class;
    }

    fn literalClass(parser: *const Parser, codepoint: u21) Error!Class {
        const items = try parser.arena.alloc(Class.Item, 1);
        items[0] = .{ .range = .{ codepoint, codepoint } };
        return .{ .items = items, .is_negated = false, .ignores_case = parser.flags.ignores_case };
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
                if (name.len == 0) {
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

    fn takeName(parser: *Parser) ?[]const u8 {
        const remaining = parser.pattern[parser.index..];
        const after_prefix = mem.cutPrefix(u8, remaining, "P<") orelse mem.cutPrefix(u8, remaining, "<") orelse return null;
        const name, const rest = mem.cutScalar(u8, after_prefix, '>') orelse return null;
        parser.index = parser.pattern.len - rest.len;
        return name;
    }

    fn parseFlags(parser: *Parser) Error!void {
        var is_enabled = true;

        while (parser.peek()) |codepoint| {
            switch (codepoint) {
                'i' => parser.flags.ignores_case = is_enabled,
                'm' => parser.flags.is_multiline = is_enabled,
                's' => parser.flags.dot_matches_newline = is_enabled,
                'x' => parser.flags.ignores_whitespace = is_enabled,
                'u', 'U' => {},
                '-' => is_enabled = false,
                ')', ':' => return,
                else => return error.UnsupportedRegex,
            }

            parser.index += 1;
        }

        return error.InvalidRegex;
    }

    fn parseEscape(parser: *Parser) Error!Expression {
        const codepoint = parser.peek() orelse return error.InvalidRegex;

        const maybe_assertion: ?Assertion = switch (codepoint) {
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
            return .{ .assertion = assertion };
        }

        const items = try parser.arena.alloc(Class.Item, 1);
        items[0] = try parser.parseEscapedItem();
        return .{ .class = .{ .items = items, .is_negated = false, .ignores_case = parser.flags.ignores_case } };
    }

    fn parseEscapedItem(parser: *Parser) Error!Class.Item {
        const codepoint = parser.take() orelse return error.InvalidRegex;

        return switch (codepoint) {
            'd' => .{ .kind = .{ .digit, false } },
            'D' => .{ .kind = .{ .digit, true } },
            's' => .{ .kind = .{ .space, false } },
            'S' => .{ .kind = .{ .space, true } },
            'w' => .{ .kind = .{ .word, false } },
            'W' => .{ .kind = .{ .word, true } },
            'n' => literalItem('\n'),
            't' => literalItem('\t'),
            'r' => literalItem('\r'),
            'f' => literalItem(0x0C),
            'v' => literalItem(0x0B),
            'a' => literalItem(0x07),
            'x' => literalItem(try parser.parseHexadecimal(2)),
            'u' => literalItem(try parser.parseHexadecimal(4)),
            'U' => literalItem(try parser.parseHexadecimal(8)),
            'p', 'P' => error.UnsupportedRegex,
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
        const remaining = parser.pattern[parser.index..];

        if (mem.cutPrefix(u8, remaining, "{")) |braced| {
            const digits, const rest = mem.cutScalar(u8, braced, '}') orelse return error.InvalidRegex;
            parser.index = parser.pattern.len - rest.len;
            return parseCodepoint(digits);
        }

        if (remaining.len < digit_count) {
            return error.InvalidRegex;
        }

        parser.index += digit_count;
        return parseCodepoint(remaining[0..digit_count]);
    }

    fn parseCodepoint(digits: []const u8) Error!u21 {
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

        while (parser.takeIf('-')) {
            try items.append(parser.arena, literalItem('-'));
            parser.skipIgnored();
        }

        if (items.items.len == 0 and parser.takeIf(']')) {
            try items.append(parser.arena, literalItem(']'));
        }

        while (true) {
            parser.skipIgnored();
            const remaining = parser.pattern[parser.index..];

            for ([_][]const u8{ "&&", "--", "~~" }) |operator| {
                if (items.items.len > 0 and mem.startsWith(u8, remaining, operator)) {
                    return error.UnsupportedRegex;
                }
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

        return .{ .items = items.items, .is_negated = is_negated, .ignores_case = parser.flags.ignores_case };
    }

    fn classItem(parser: *Parser, codepoint: u21) Error!Class.Item {
        if (codepoint == '\\') {
            return parser.parseEscapedItem();
        }

        return literalItem(codepoint);
    }

    fn parseRange(parser: *Parser, first: Class.Item) Error!Class.Item {
        parser.skipIgnored();
        const remaining = parser.pattern[parser.index..];

        if (first != .range or remaining.len < 2 or remaining[0] != '-' or remaining[1] == ']' or remaining[1] == '-') {
            return first;
        }

        parser.index += 1;
        parser.skipIgnored();
        const last = try parser.classItem(parser.take() orelse return error.InvalidRegex);

        if (last != .range or last.range[0] < first.range[0]) {
            return error.InvalidRegex;
        }

        return .{ .range = .{ first.range[0], last.range[0] } };
    }

    fn parseNestedClass(parser: *Parser) Error!Class.Item {
        const nested = try parser.arena.create(Class);

        if (parser.takeIf(':')) {
            nested.* = try parser.parseNamedClass();
        } else {
            nested.* = try parser.parseClass();
        }

        return .{ .nested = nested };
    }

    fn parseNamedClass(parser: *Parser) Error!Class {
        const is_negated = parser.takeIf('^');
        const name, const rest = mem.cut(u8, parser.pattern[parser.index..], ":]") orelse return error.InvalidRegex;
        parser.index = parser.pattern.len - rest.len;

        const items = named_classes.get(name) orelse return error.InvalidRegex;
        return .{ .items = items, .is_negated = is_negated, .ignores_case = parser.flags.ignores_case };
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
}

test "invalid patterns are rejected" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    for ([_][]const u8{ "(", ")", "[", "[a", "*a", "a{2,1}", "a{x}", "\\q", "[z-a]", "(?P<>a)", "\\" }) |pattern| {
        try std.testing.expectError(error.InvalidRegex, compile(arena, pattern));
    }

    try std.testing.expectError(error.UnsupportedRegex, compile(arena, "\\pL"));
    try std.testing.expectError(error.RegexTooLarge, compile(arena, "a" ++ &@as([20_000]u8, @splat('*'))));
    try std.testing.expectError(error.RegexTooLarge, compile(arena, "((a{999}){999}){999}"));
}
