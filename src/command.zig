//! The commands typed after `:`, as in zathura, and their Tab completion.
//!
//! A line is a command name and at most one argument, separated by
//! spaces. A bare number goes to that page, as in vim.
const std = @import("std");
const assert = std.debug.assert;

pub const Command = union(enum) {
    quit,
    /// 1-based, as typed. Not checked against the page count.
    goto_page: u32,
    /// `:bmark name`: bookmarks the top of the screen.
    bookmark_set: []const u8,
    /// `:bdelete name`.
    bookmark_delete: []const u8,
    /// `:bjump name`.
    bookmark_jump: []const u8,
    /// `:blist`: opens the bookmark list.
    bookmark_list,
};

pub const ParseError = error{ UnknownCommand, MissingArgument, TooManyArguments, InvalidPage };

const Argument = enum { none, bookmark };

const Spec = struct {
    name: []const u8,
    kind: std.meta.Tag(Command),
    argument: Argument,
};

/// Sorted by name, so completion offers them in order. `:q` is an alias
/// that `find` resolves, not a spec: offering it to Tab would stop `q`
/// from completing to `quit`.
const specs = [_]Spec{
    .{ .name = "bdelete", .kind = .bookmark_delete, .argument = .bookmark },
    .{ .name = "bjump", .kind = .bookmark_jump, .argument = .bookmark },
    .{ .name = "blist", .kind = .bookmark_list, .argument = .none },
    .{ .name = "bmark", .kind = .bookmark_set, .argument = .bookmark },
    .{ .name = "quit", .kind = .quit, .argument = .none },
};

/// What Tab completes the command name from.
pub const names = blk: {
    var result: [specs.len][]const u8 = undefined;
    for (specs, &result) |spec, *name| name.* = spec.name;
    const final = result;
    break :blk &final;
};

comptime {
    for (specs[0 .. specs.len - 1], specs[1..]) |spec, next| {
        assert(std.mem.order(u8, spec.name, next.name) == .lt);
    }
}

/// The command on `line`, or null if the line is blank. Arguments point
/// into `line`.
pub fn parse(line: []const u8) ParseError!?Command {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    const name = words.next() orelse return null;
    const argument = words.next();
    if (words.next() != null) return error.TooManyArguments;

    if (isDigits(name)) {
        if (argument != null) return error.TooManyArguments;
        // Only overflow can fail here.
        return .{ .goto_page = std.fmt.parseInt(u32, name, 10) catch return error.InvalidPage };
    }
    const spec = find(name) orelse return error.UnknownCommand;
    switch (spec.argument) {
        .none => if (argument != null) return error.TooManyArguments,
        .bookmark => if (argument == null) return error.MissingArgument,
    }
    return switch (spec.kind) {
        .quit => .quit,
        .bookmark_list => .bookmark_list,
        .bookmark_set => .{ .bookmark_set = argument.? },
        .bookmark_delete => .{ .bookmark_delete = argument.? },
        .bookmark_jump => .{ .bookmark_jump = argument.? },
        .goto_page => unreachable, // Numbers are handled above.
    };
}

pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.UnknownCommand => "unknown command",
        error.MissingArgument => "this command needs a bookmark name",
        error.TooManyArguments => "too many arguments",
        error.InvalidPage => "no such page",
    };
}

fn find(name: []const u8) ?Spec {
    if (std.mem.eql(u8, name, "q")) return find("quit");
    for (specs) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

fn isDigits(word: []const u8) bool {
    assert(word.len > 0);
    for (word) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// The word Tab completes, from byte `start` to the end of the line.
pub const Target = struct {
    start: usize,
    kind: Kind,

    pub const Kind = enum { command, bookmark };
};

/// The command name while it is the only word, or the bookmark name after
/// a command that takes one. Null when the cursor is past either.
pub fn completionTarget(line: []const u8) ?Target {
    const name_start = std.mem.indexOfNone(u8, line, " ") orelse return .{ .start = line.len, .kind = .command };
    const name_end = std.mem.indexOfScalarPos(u8, line, name_start, ' ') orelse
        return .{ .start = name_start, .kind = .command };
    const spec = find(line[name_start..name_end]) orelse return null;
    if (spec.argument != .bookmark) return null;
    const argument_start = std.mem.indexOfNonePos(u8, line, name_end, " ") orelse line.len;
    if (std.mem.indexOfScalarPos(u8, line, argument_start, ' ') != null) return null;
    return .{ .start = argument_start, .kind = .bookmark };
}

pub const Completion = struct {
    /// What the word becomes: the longest start shared by every candidate
    /// that begins with the word, cut to a whole UTF-8 character.
    text: []const u8,
    /// Exactly one candidate matched, so `text` is all of it.
    unique: bool,
};

/// Null when no candidate begins with `word`.
pub fn complete(word: []const u8, candidates: []const []const u8) ?Completion {
    var first: ?[]const u8 = null;
    var common_len: usize = 0;
    var matches: usize = 0;
    for (candidates) |candidate| {
        if (!std.mem.startsWith(u8, candidate, word)) continue;
        matches += 1;
        if (first) |shared| {
            common_len = @min(common_len, std.mem.indexOfDiff(u8, shared, candidate) orelse shared.len);
        } else {
            first = candidate;
            common_len = candidate.len;
        }
    }
    const shared = first orelse return null;
    // Candidates differing inside a character share its first bytes.
    while (common_len < shared.len and shared[common_len] & 0xc0 == 0x80) common_len -= 1;
    assert(common_len >= word.len);
    return .{ .text = shared[0..common_len], .unique = matches == 1 };
}

const testing = std.testing;

test "parse reads commands and their arguments" {
    try testing.expectEqual(Command.quit, (try parse("q")).?);
    try testing.expectEqual(Command.quit, (try parse("  quit  ")).?);
    try testing.expectEqual(Command.bookmark_list, (try parse("blist")).?);
    try testing.expectEqualStrings("intro", (try parse("bmark intro")).?.bookmark_set);
    try testing.expectEqualStrings("x", (try parse("bjump   x ")).?.bookmark_jump);
    try testing.expectEqualStrings("\u{e9}t\u{e9}", (try parse("bdelete \u{e9}t\u{e9}")).?.bookmark_delete);
    try testing.expectEqual(Command{ .goto_page = 12 }, (try parse("12")).?);
    try testing.expectEqual(Command{ .goto_page = 0 }, (try parse("0")).?);
    try testing.expectEqual(null, try parse(""));
    try testing.expectEqual(null, try parse("   "));
}

test "parse rejects malformed lines" {
    try testing.expectError(error.UnknownCommand, parse("bookmark x"));
    try testing.expectError(error.UnknownCommand, parse("Q"));
    try testing.expectError(error.UnknownCommand, parse("12a"));
    try testing.expectError(error.MissingArgument, parse("bmark"));
    try testing.expectError(error.MissingArgument, parse("bjump  "));
    try testing.expectError(error.TooManyArguments, parse("bmark a b"));
    try testing.expectError(error.TooManyArguments, parse("blist x"));
    try testing.expectError(error.TooManyArguments, parse("q now"));
    try testing.expectError(error.TooManyArguments, parse("12 3"));
    try testing.expectError(error.InvalidPage, parse("99999999999"));
}

test completionTarget {
    try testing.expectEqual(Target{ .start = 0, .kind = .command }, completionTarget(""));
    try testing.expectEqual(Target{ .start = 0, .kind = .command }, completionTarget("bj"));
    try testing.expectEqual(Target{ .start = 2, .kind = .command }, completionTarget("  bj"));
    try testing.expectEqual(Target{ .start = 6, .kind = .bookmark }, completionTarget("bjump "));
    try testing.expectEqual(Target{ .start = 7, .kind = .bookmark }, completionTarget("bjump  in"));
    try testing.expectEqual(Target{ .start = 6, .kind = .bookmark }, completionTarget("bmark x"));
    try testing.expectEqual(null, completionTarget("bjump intro "));
    try testing.expectEqual(null, completionTarget("blist "));
    try testing.expectEqual(null, completionTarget("nope x"));
    // `q` is an alias of `quit`, which takes no argument.
    try testing.expectEqual(null, completionTarget("q x"));
}

test "complete finds the longest shared start" {
    try testing.expectEqual(null, complete("x", names));
    const all = complete("", names).?;
    try testing.expectEqualStrings("", all.text);
    try testing.expect(!all.unique);
    try testing.expectEqualStrings("b", complete("b", names).?.text);
    const jump = complete("bj", names).?;
    try testing.expectEqualStrings("bjump", jump.text);
    try testing.expect(jump.unique);
    try testing.expectEqualStrings("quit", complete("q", names).?.text);
    try testing.expect(complete("bjump", names).?.unique);
}

test "complete never splits a UTF-8 character" {
    const candidates = [_][]const u8{ "caf\u{e9}", "caf\u{e8}" };
    const result = complete("c", &candidates).?;
    try testing.expectEqualStrings("caf", result.text);
    try testing.expect(!result.unique);
}
