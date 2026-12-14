//! Text for one row, cut to its width. Wide characters count as two
//! columns and everything else as one, so combining marks are over-counted:
//! the row then ends a little short, which is harmless, where under-counting
//! would push the page number off the edge.
const Line = @This();

const std = @import("std");
const assert = std.debug.assert;

out: *std.Io.Writer,
/// Columns left in the row.
columns: usize,

/// Writes `text`, cut to `columns_max` columns. Control characters,
/// which a title could use to send escape sequences, become spaces, and
/// invalid UTF-8 becomes U+FFFD.
pub fn write(self: *Line, text: []const u8, columns_max: usize) std.Io.Writer.Error!void {
    var budget = @min(columns_max, self.columns);
    var rest = text;
    while (rest.len > 0) {
        const char = nextChar(rest);
        const width = columnWidth(char.code_point);
        // A wide character in the last free column would overflow it.
        if (width > budget) break;
        switch (char.code_point) {
            0x00...0x1f, 0x7f...0x9f => try self.out.writeByte(' '),
            std.unicode.replacement_character => try self.out.writeAll("\u{fffd}"),
            else => try self.out.writeAll(rest[0..char.len]),
        }
        rest = rest[char.len..];
        budget -= width;
        self.columns -= width;
    }
}

/// Writes spaces until `columns` columns are left.
pub fn padTo(self: *Line, columns: usize) std.Io.Writer.Error!void {
    while (self.columns > columns) : (self.columns -= 1) try self.out.writeByte(' ');
}

/// The last `len` bytes of `text` at most, starting on a whole UTF-8
/// character.
pub fn tail(text: []const u8, len: usize) []const u8 {
    if (text.len <= len) return text;
    var start = text.len - len;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

const Char = struct {
    /// U+FFFD for invalid UTF-8.
    code_point: u21,
    /// Bytes used, at least 1.
    len: usize,
};

/// Decodes the first character of `text`, which is not empty. Invalid
/// UTF-8 uses its lead byte and any continuation bytes after it, up to the
/// length the lead byte claims, so a valid character right after a bad lead
/// byte is not swallowed.
fn nextChar(text: []const u8) Char {
    assert(text.len > 0);
    const bad: Char = .{ .code_point = std.unicode.replacement_character, .len = 1 };
    // utf8Decode does not check single bytes, so a byte that cannot start a
    // sequence must not reach it.
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return bad;
    if (len <= text.len) {
        if (std.unicode.utf8Decode(text[0..len])) |code_point| {
            return .{ .code_point = code_point, .len = len };
        } else |_| {}
    }
    var used: usize = 1;
    while (used < len and used < text.len and text[used] & 0xc0 == 0x80) used += 1;
    return .{ .code_point = bad.code_point, .len = used };
}

/// Columns a terminal gives `code_point`: 2 for East Asian Wide and
/// Fullwidth characters and wide emoji, else 1. The ranges cover the main
/// blocks rather than every assigned code point. Where they are loose they
/// err toward 2, which costs a column of padding instead of the page number.
fn columnWidth(code_point: u21) usize {
    // Sorted and disjoint (checked below), so the scan can stop early.
    for (wide_ranges) |range| {
        if (code_point < range[0]) return 1;
        if (code_point <= range[1]) return 2;
    }
    return 1;
}

/// Inclusive code point ranges that `columnWidth` counts as two columns.
const wide_ranges = [_][2]u21{
    .{ 0x1100, 0x115f }, // Hangul Jamo initial consonants.
    .{ 0x231a, 0x231b }, // Watch, hourglass.
    .{ 0x2329, 0x232a }, // Angle brackets.
    .{ 0x23e9, 0x23f3 }, // Media control emoji.
    .{ 0x25fd, 0x25fe },
    .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 }, // Zodiac.
    .{ 0x26a1, 0x26a1 },
    .{ 0x26bd, 0x26be },
    .{ 0x26c4, 0x26c5 },
    .{ 0x26d4, 0x26d4 },
    .{ 0x26ea, 0x26ea },
    .{ 0x26f2, 0x26f5 },
    .{ 0x26fa, 0x26fd },
    .{ 0x2705, 0x2705 },
    .{ 0x270a, 0x270b },
    .{ 0x2728, 0x2728 },
    .{ 0x274c, 0x274e },
    .{ 0x2753, 0x2757 },
    .{ 0x2795, 0x2797 },
    .{ 0x27b0, 0x27bf },
    .{ 0x2b1b, 0x2b1c },
    .{ 0x2b50, 0x2b55 },
    .{ 0x2e80, 0x303e }, // CJK radicals through CJK punctuation.
    .{ 0x3041, 0x33ff }, // Kana, Bopomofo, Hangul compatibility, CJK compatibility.
    .{ 0x3400, 0x4dbf }, // CJK extension A.
    .{ 0x4e00, 0x9fff }, // CJK unified ideographs.
    .{ 0xa000, 0xa4cf }, // Yi.
    .{ 0xa960, 0xa97f }, // Hangul Jamo extended A.
    .{ 0xac00, 0xd7a3 }, // Hangul syllables.
    .{ 0xf900, 0xfaff }, // CJK compatibility ideographs.
    .{ 0xfe10, 0xfe19 }, // Vertical forms.
    .{ 0xfe30, 0xfe6f }, // CJK compatibility forms, small forms.
    .{ 0xff00, 0xff60 }, // Fullwidth forms.
    .{ 0xffe0, 0xffe6 },
    .{ 0x16fe0, 0x16fe4 },
    .{ 0x17000, 0x18cff }, // Tangut, Khitan.
    .{ 0x1aff0, 0x1b2ff }, // Kana supplement and extensions, Nushu.
    .{ 0x1f004, 0x1f004 },
    .{ 0x1f0cf, 0x1f0cf },
    .{ 0x1f18e, 0x1f18e },
    .{ 0x1f191, 0x1f19a },
    .{ 0x1f200, 0x1f2ff }, // Enclosed ideographic supplement.
    .{ 0x1f300, 0x1f64f }, // Pictographs and emoticons.
    .{ 0x1f680, 0x1f6ff }, // Transport and map symbols.
    .{ 0x1f7e0, 0x1f7eb },
    .{ 0x1f90c, 0x1f9ff }, // Supplemental symbols and pictographs.
    .{ 0x1fa70, 0x1faff },
    .{ 0x20000, 0x2fffd }, // CJK extensions B and later.
    .{ 0x30000, 0x3fffd },
};

comptime {
    for (wide_ranges) |range| assert(range[0] <= range[1]);
    for (wide_ranges[0 .. wide_ranges.len - 1], wide_ranges[1..]) |range, next| assert(range[1] < next[0]);
}

const testing = std.testing;

test tail {
    try testing.expectEqualStrings("abc", tail("abc", 5));
    try testing.expectEqualStrings("bc", tail("abc", 2));
    try testing.expectEqualStrings("b", tail("\u{e9}b", 2));
    try testing.expectEqualStrings("\u{e9}b", tail("a\u{e9}b", 3));
    try testing.expectEqualStrings("", tail("abc", 0));
}

fn testLine(text: []const u8, cols: usize, label_len: usize) ![]const u8 {
    const state = struct {
        var buffer: [64]u8 = undefined;
    };
    var out: std.Io.Writer = .fixed(&state.buffer);
    var line: Line = .{ .out = &out, .columns = cols };
    try line.write(text, line.columns -| (label_len + 1));
    try line.padTo(label_len);
    return out.buffered();
}

test Line {
    try testing.expectEqualStrings("ab   ", try testLine("ab", 5, 0));
    try testing.expectEqualStrings("abc ", try testLine("abcdef", 5, 1));
    try testing.expectEqualStrings("a\u{e9}cd ", try testLine("a\u{e9}cdef", 5, 0));
    try testing.expectEqualStrings("a b c ", try testLine("a\x1bb\u{9b}c", 6, 0));
    try testing.expectEqualStrings("\u{fffd}x ", try testLine("\xffx", 3, 0));
    try testing.expectEqualStrings("", try testLine("abc", 0, 0));
    try testing.expectEqualStrings("", try testLine("abc", 2, 3));
}

test "Line keeps the characters after invalid UTF-8" {
    // 0xE9 is Latin-1 é and claims a 3-byte sequence here.
    try testing.expectEqualStrings("\u{fffd}ab ", try testLine("\xe9ab", 4, 0));
    try testing.expectEqualStrings("Caf\u{fffd} au ", try testLine("Caf\xe9 au lait", 8, 0));
    // A cut-short sequence is one replacement, not one per byte.
    try testing.expectEqualStrings("\u{fffd}x ", try testLine("\xe2\x82x", 3, 0));
    // So is a sequence cut off by the end of the text.
    try testing.expectEqualStrings("a\u{fffd}  ", try testLine("a\xe2\x82", 4, 0));
    // A stray continuation byte.
    try testing.expectEqualStrings("\u{fffd}\u{fffd}a ", try testLine("\x80\xbfa", 4, 0));
}

test "Line counts wide characters as two columns" {
    // Two columns each, so three fit in 6 and the pad is one space.
    try testing.expectEqualStrings("\u{7b2c}\u{4e00}\u{7ae0} ", try testLine("\u{7b2c}\u{4e00}\u{7ae0}\u{6982}", 7, 0));
    // A wide character never takes the last free column.
    try testing.expectEqualStrings("a\u{7b2c}  ", try testLine("a\u{7b2c}\u{4e00}", 5, 0));
    // The label's columns stay free.
    try testing.expectEqualStrings("\u{7b2c}\u{4e00} ", try testLine("\u{7b2c}\u{4e00}\u{7ae0}", 8, 3));
}

test columnWidth {
    try testing.expectEqual(1, columnWidth('a'));
    try testing.expectEqual(1, columnWidth(0xe9));
    try testing.expectEqual(1, columnWidth(0x25b8)); // The index marker.
    try testing.expectEqual(2, columnWidth(0x4e00));
    try testing.expectEqual(2, columnWidth(0xac00));
    try testing.expectEqual(2, columnWidth(0xff21)); // Fullwidth A.
    try testing.expectEqual(2, columnWidth(0x1f600)); // Grinning face.
    try testing.expectEqual(2, columnWidth(0x20000));
    try testing.expectEqual(1, columnWidth(0x10ffff));
}
