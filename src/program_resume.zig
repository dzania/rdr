//! Tells the terminal how to start rdr again on the same page, with the
//! Program Resume Protocol (OSC 7577, revision 0.6). A terminal that
//! implements it, such as Rex, runs the reported command after it restarts.
//!
//! The terminal puts a random token in `OSC7577_TOKEN`. Every report ends
//! in a SHA-256 over its own text and that token, so output that merely
//! passes through the terminal, like a file shown with `cat`, cannot plant
//! a command. The terminal gives no reply, so a refused report goes
//! unnoticed.
//!
//! rdr starts no other programs. If that changes, `OSC7577_TOKEN` must be
//! removed from their environment: a child holding the token can report a
//! command of its own.
const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const token_variable = "OSC7577_TOKEN";

/// The longest sequence every terminal accepts, from `ESC ]` through the
/// terminator. A longer one may be dropped, so none is sent.
pub const sequence_len_max = 2048;
/// The most arguments every terminal accepts.
pub const argv_len_max = 64;

const prefix = "\x1b]7577;";
const terminator = "\x1b\\";
const mac_key = ":mac=";
const mac_len = Sha256.digest_length * 2;

const encoder = std.base64.standard.Encoder;
/// Bytes encoded per chunk. A multiple of 3, so chunks need no padding
/// until the last one.
const chunk_len = 3 * 64;

pub const Error = error{
    /// The sequence would pass `sequence_len_max` or `argv_len_max`.
    TooLong,
    /// An argument is not UTF-8 or holds a control character, or the
    /// program is neither a bare name nor an absolute path.
    Unreportable,
};

/// The terminal's secret for this pane.
pub const Token = struct {
    text: []const u8,

    const len_min = 22;
    const len_max = 64;

    /// Null unless `text` has the form the protocol gives a token.
    pub fn parse(text: []const u8) ?Token {
        if (text.len < len_min) return null;
        if (text.len > len_max) return null;
        for (text) |byte| switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
            else => return null,
        };
        return .{ .text = text };
    }

    /// The token the terminal put in the environment. Null on a terminal
    /// without the protocol.
    pub fn fromEnvironment() ?Token {
        const value = std.c.getenv(token_variable) orelse return null;
        return parse(std.mem.span(value));
    }
};

/// Who sends a report, and when.
pub const Stamp = struct {
    pid: u32,
    /// Unix time. The terminal drops a report that is about a minute off
    /// its own clock, or older than the last one it took from `pid`.
    time_s: u64,
};

/// Writes the sequence that makes `argv` the command to resume with.
/// `argv[0]` is the program: a bare name, found on PATH when resuming, or
/// an absolute path.
pub fn report(buffer: *[sequence_len_max]u8, token: Token, stamp: Stamp, argv: []const []const u8) Error![]const u8 {
    assert(argv.len >= 1);
    if (argv.len > argv_len_max) return error.TooLong;
    try checkProgram(argv[0]);
    for (argv[1..]) |argument| try checkText(argument);

    var out: Writer = .fixed(buffer);
    writeHead(&out, stamp) catch return error.TooLong;
    out.writeAll(":argv=") catch return error.TooLong;
    for (argv, 0..) |argument, argument_index| {
        if (argument_index > 0) out.writeByte(',') catch return error.TooLong;
        writeBase64(&out, argument) catch return error.TooLong;
    }
    return finish(&out, token) catch error.TooLong;
}

/// Writes the sequence that withdraws this process's command. For when the
/// user ends rdr, never for a signal or a lost terminal: the terminal going
/// down is exactly when the command is needed.
pub fn clear(buffer: *[sequence_len_max]u8, token: Token, stamp: Stamp) []const u8 {
    var out: Writer = .fixed(buffer);
    // The longest clear is far below `sequence_len_max`.
    writeHead(&out, stamp) catch unreachable;
    out.writeAll(":clear=1") catch unreachable;
    return finish(&out, token) catch unreachable;
}

fn writeHead(out: *Writer, stamp: Stamp) Writer.Error!void {
    // The protocol's numbers have no leading zero, so zero is not one.
    assert(stamp.pid > 0);
    assert(stamp.time_s > 0);
    try out.print(prefix ++ "pid={d}:time={d}", .{ stamp.pid, stamp.time_s });
}

/// Appends the MAC and the terminator. The MAC covers everything after the
/// prefix so far, a colon, and the token.
fn finish(out: *Writer, token: Token) Writer.Error![]const u8 {
    var hash: Sha256 = .init(.{});
    hash.update(out.buffered()[prefix.len..]);
    hash.update(":");
    hash.update(token.text);
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    const mac: [mac_len]u8 = std.fmt.bytesToHex(digest, .lower);
    try out.writeAll(mac_key);
    try out.writeAll(&mac);
    try out.writeAll(terminator);
    const sequence = out.buffered();
    assert(sequence.len <= sequence_len_max);
    return sequence;
}

fn writeBase64(out: *Writer, text: []const u8) Writer.Error!void {
    var encoded: [encoder.calcSize(chunk_len)]u8 = undefined;
    var rest = text;
    while (rest.len > 0) {
        const chunk = rest[0..@min(chunk_len, rest.len)];
        try out.writeAll(encoder.encode(&encoded, chunk));
        rest = rest[chunk.len..];
    }
}

fn checkProgram(program: []const u8) error{Unreportable}!void {
    try checkText(program);
    if (program.len == 0) return error.Unreportable;
    if (program[0] == '/') return;
    // A bare name. A relative path would depend on the directory, and a
    // leading dash would read as an option.
    if (program[0] == '-') return error.Unreportable;
    if (std.mem.indexOfScalar(u8, program, '/') != null) return error.Unreportable;
}

/// The protocol takes UTF-8 without C0 or C1 control characters.
fn checkText(text: []const u8) error{Unreportable}!void {
    const view = std.unicode.Utf8View.init(text) catch return error.Unreportable;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |codepoint| {
        if (codepoint <= 0x1f) return error.Unreportable;
        if (codepoint >= 0x7f and codepoint <= 0x9f) return error.Unreportable;
    }
}

/// Keeps the terminal's record at the page being read.
pub const Session = struct {
    token: Token,
    /// `argv[0]` of the command to resume with.
    program: []const u8,
    /// The document, as an absolute path: the terminal may resume from
    /// another directory.
    path: []const u8,
    /// The page index last reported. Null before the first report.
    page_reported: ?u32 = null,
    /// The time of the last report, which the next must not precede.
    time_s_last: u64 = 0,

    /// Null if the command cannot be reported, so nothing is ever sent.
    pub fn init(token: Token, program: []const u8, path: []const u8) ?Session {
        assert(path.len > 0 and path[0] == '/');
        const session: Session = .{ .token = token, .program = program, .path = path };
        var buffer: [sequence_len_max]u8 = undefined;
        // The longest page number, so a later report cannot be too long.
        _ = session.encode(&buffer, .{ .pid = 1, .time_s = 1 }, std.math.maxInt(u32) - 1) catch return null;
        return session;
    }

    /// Reports `page`, a page index, unless the terminal already has it.
    pub fn update(self: *Session, out: *Writer, page: u32) Writer.Error!void {
        if (self.page_reported == page) return;
        var buffer: [sequence_len_max]u8 = undefined;
        // `init` encoded a command at least this long.
        const sequence = self.encode(&buffer, self.stamp(), page) catch unreachable;
        try out.writeAll(sequence);
        try out.flush();
        self.page_reported = page;
    }

    /// Withdraws the command, because the user quit.
    pub fn end(self: *Session, out: *Writer) Writer.Error!void {
        var buffer: [sequence_len_max]u8 = undefined;
        try out.writeAll(clear(&buffer, self.token, self.stamp()));
        try out.flush();
        self.page_reported = null;
    }

    fn encode(self: Session, buffer: *[sequence_len_max]u8, at: Stamp, page: u32) Error![]const u8 {
        var page_buffer: [10]u8 = undefined;
        // `rdr <file> <page>` takes the page 1-based.
        const page_text = std.fmt.bufPrint(&page_buffer, "{d}", .{@as(u64, page) + 1}) catch unreachable;
        return report(buffer, self.token, at, &.{ self.program, self.path, page_text });
    }

    fn stamp(self: *Session) Stamp {
        var now: std.c.timespec = undefined;
        const result = std.c.clock_gettime(.REALTIME, &now);
        assert(result == 0); // Fails only for an invalid clock id.
        // The clock can be set back, and time must not run backwards
        // within one process's reports.
        self.time_s_last = @max(self.time_s_last, @as(u64, @intCast(@max(now.sec, 1))));
        return .{ .pid = @intCast(std.c.getpid()), .time_s = self.time_s_last };
    }
};

// The token, stamps, and expected sequences are the specification's own
// examples.
const test_token: Token = .{ .text = "dummy-token-replace-me" };

test report {
    var buffer: [sequence_len_max]u8 = undefined;
    const stamp: Stamp = .{ .pid = 74877, .time_s = 1795543200 };
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200" ++
            ":argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt" ++
            ":mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\x1b\\",
        try report(&buffer, test_token, stamp, &.{ "nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim" }),
    );
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=90412:time=1795543200:argv=cmVzdW1lLXdyYXA=,c3No,ZGV2Ym94" ++
            ":mac=e76149d0ba54a83570ffab0583867dacdfa23928ba9d18604f0badea88b62b65\x1b\\",
        try report(&buffer, test_token, .{ .pid = 90412, .time_s = 1795543200 }, &.{ "resume-wrap", "ssh", "devbox" }),
    );
    // An absolute program, and an empty argument after it.
    _ = try report(&buffer, test_token, stamp, &.{ "/usr/bin/rdr", "" });
}

test "report refuses what the terminal would reject" {
    var buffer: [sequence_len_max]u8 = undefined;
    const stamp: Stamp = .{ .pid = 1, .time_s = 1 };
    const unreportable = [_][]const []const u8{
        &.{""},
        &.{"./rdr"},
        &.{"bin/rdr"},
        &.{"-rdr"},
        &.{ "rdr", "a\nb" },
        &.{ "rdr", "a\x1bb" },
        &.{ "rdr", "a\x7fb" },
        &.{ "rdr", "a\u{85}b" },
        &.{ "rdr", "\xff" },
    };
    for (unreportable) |argv| try std.testing.expectError(error.Unreportable, report(&buffer, test_token, stamp, argv));

    const long: [sequence_len_max]u8 = @splat('a');
    try std.testing.expectError(error.TooLong, report(&buffer, test_token, stamp, &.{ "rdr", &long }));
    const many: [argv_len_max + 1][]const u8 = @splat("a");
    try std.testing.expectError(error.TooLong, report(&buffer, test_token, stamp, &many));
    _ = try report(&buffer, test_token, stamp, many[0..argv_len_max]);
}

test clear {
    var buffer: [sequence_len_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:clear=1" ++
            ":mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        clear(&buffer, test_token, .{ .pid = 74877, .time_s = 1795543200 }),
    );
}

test "Token.parse" {
    try std.testing.expect(Token.parse("dummy-token-replace-me") != null);
    const letters: [65]u8 = @splat('A');
    try std.testing.expect(Token.parse(letters[0..22]) != null);
    try std.testing.expect(Token.parse(letters[0..64]) != null);
    try std.testing.expectEqual(null, Token.parse(""));
    try std.testing.expectEqual(null, Token.parse(letters[0..21]));
    try std.testing.expectEqual(null, Token.parse(&letters));
    try std.testing.expectEqual(null, Token.parse("dummy:token:replace:me"));
}

test Session {
    var out_buffer: [2 * sequence_len_max]u8 = undefined;
    var out: Writer = .fixed(&out_buffer);
    var session = Session.init(test_token, "rdr", "/home/user/paper.pdf").?;

    try session.update(&out, 4);
    const first = out.buffered().len;
    // base64("5"): the page is reported 1-based.
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), ",NQ==:mac=") != null);
    // The same page again sends nothing.
    try session.update(&out, 4);
    try std.testing.expectEqual(first, out.buffered().len);
    try session.update(&out, 5);
    try std.testing.expect(out.buffered().len > first);

    const before_end = out.buffered().len;
    try session.end(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered()[before_end..], ":clear=1:mac=") != null);

    try std.testing.expectEqual(null, Session.init(test_token, "./rdr", "/home/user/paper.pdf"));
    try std.testing.expectEqual(null, Session.init(test_token, "rdr", "/home/user/a\nb.pdf"));
    const long_path: [sequence_len_max]u8 = @splat('/');
    try std.testing.expectEqual(null, Session.init(test_token, "rdr", &long_path));
}
