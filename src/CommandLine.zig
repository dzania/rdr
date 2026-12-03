//! The text typed after `:`, edited at its end as in zathura's input bar.
//!
//! Pure state with no I/O. Holds bytes as typed: UTF-8 is checked when the
//! line runs, not per byte, since a character arrives one byte at a time.
const CommandLine = @This();

const std = @import("std");
const assert = std.debug.assert;

/// Longest line in bytes. Commands and bookmark names are far shorter.
pub const len_max = 256;

bytes: [len_max]u8 = undefined,
len: usize = 0,

pub fn text(self: *const CommandLine) []const u8 {
    assert(self.len <= len_max);
    return self.bytes[0..self.len];
}

/// Appends a printable byte: ASCII from space to `~`, or part of a UTF-8
/// sequence. Control bytes are refused, so the line is safe to print.
/// False if the byte is refused or the line is full.
pub fn insert(self: *CommandLine, byte: u8) bool {
    if (byte < 0x20 or byte == 0x7f) return false;
    if (self.len == len_max) return false;
    self.bytes[self.len] = byte;
    self.len += 1;
    return true;
}

/// Removes the last character, with all its UTF-8 bytes.
pub fn deleteChar(self: *CommandLine) void {
    while (self.len > 0) {
        self.len -= 1;
        // Stop at the byte that starts the character.
        if (self.bytes[self.len] & 0xc0 != 0x80) return;
    }
}

/// Removes the last word and the spaces after it, as Ctrl-W does.
pub fn deleteWord(self: *CommandLine) void {
    while (self.len > 0 and self.bytes[self.len - 1] == ' ') self.len -= 1;
    while (self.len > 0 and self.bytes[self.len - 1] != ' ') self.len -= 1;
}

pub fn clear(self: *CommandLine) void {
    self.len = 0;
}

/// Replaces everything from byte `start` on with `tail`. False, and no
/// change, if the result would not fit.
pub fn replaceFrom(self: *CommandLine, start: usize, tail: []const u8) bool {
    assert(start <= self.len);
    if (start + tail.len > len_max) return false;
    @memcpy(self.bytes[start..][0..tail.len], tail);
    self.len = start + tail.len;
    return true;
}

const testing = std.testing;

fn typed(line: *CommandLine, bytes: []const u8) void {
    for (bytes) |byte| _ = line.insert(byte);
}

test "insert keeps printable bytes and refuses control bytes" {
    var line: CommandLine = .{};
    typed(&line, "bm\x1bark\x7f \u{e9}\t");
    try testing.expectEqualStrings("bmark \u{e9}", line.text());
}

test "a full line refuses more" {
    var line: CommandLine = .{};
    for (0..len_max) |_| try testing.expect(line.insert('x'));
    try testing.expect(!line.insert('y'));
    try testing.expectEqual(len_max, line.text().len);
    try testing.expect(!line.replaceFrom(len_max - 1, "ab"));
    try testing.expectEqual(len_max, line.text().len);
}

test "deleteChar removes whole UTF-8 characters" {
    var line: CommandLine = .{};
    typed(&line, "a\u{e9}\u{7b2c}");
    line.deleteChar();
    try testing.expectEqualStrings("a\u{e9}", line.text());
    line.deleteChar();
    line.deleteChar();
    try testing.expectEqualStrings("", line.text());
    line.deleteChar();
    try testing.expectEqualStrings("", line.text());
}

test "deleteWord removes the last word and trailing spaces" {
    var line: CommandLine = .{};
    typed(&line, "bjump intro  ");
    line.deleteWord();
    try testing.expectEqualStrings("bjump ", line.text());
    line.deleteWord();
    try testing.expectEqualStrings("", line.text());
    line.deleteWord();
    try testing.expectEqualStrings("", line.text());
}

test replaceFrom {
    var line: CommandLine = .{};
    typed(&line, "bju");
    try testing.expect(line.replaceFrom(0, "bjump "));
    try testing.expectEqualStrings("bjump ", line.text());
    try testing.expect(line.replaceFrom(6, "intro"));
    try testing.expectEqualStrings("bjump intro", line.text());
}
