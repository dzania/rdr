//! One document's bookmarks, in document order: by page, then by position
//! down the page, then by name.
//!
//! Pure state with no I/O and a fixed capacity, so rdr still needs no heap
//! of its own. `Store` keeps the copy on disk; this one serves the list
//! view, `:bjump`, and completion without a query per keystroke.
const Bookmarks = @This();

const std = @import("std");
const assert = std.debug.assert;

/// Bookmarks kept per document. `:bmark` refuses more, and `Store.load`
/// reads no more than this.
pub const capacity = 256;
/// Longest name in bytes.
pub const name_len_max = 64;

pub const Bookmark = struct {
    name_bytes: [name_len_max]u8,
    name_len: u8,
    /// 0-based. May be past the last page when the file changed since the
    /// bookmark was made; jumping then fails with a notice.
    page: u32,
    /// From the top of the page in points, so it does not depend on zoom.
    y: f32,

    /// `name` must pass `validateName`.
    pub fn init(name_text: []const u8, page: u32, y: f32) Bookmark {
        validateName(name_text) catch unreachable; // The caller checks first.
        assert(std.math.isFinite(y));
        assert(y >= 0);
        var bookmark: Bookmark = .{ .name_bytes = undefined, .name_len = @intCast(name_text.len), .page = page, .y = y };
        @memcpy(bookmark.name_bytes[0..name_text.len], name_text);
        return bookmark;
    }

    pub fn name(self: *const Bookmark) []const u8 {
        return self.name_bytes[0..self.name_len];
    }

    /// Document order, with the name breaking ties so it is total.
    fn before(self: *const Bookmark, other: *const Bookmark) bool {
        if (self.page != other.page) return self.page < other.page;
        if (self.y != other.y) return self.y < other.y;
        return std.mem.order(u8, self.name(), other.name()) == .lt;
    }
};

pub const NameError = error{ NameEmpty, NameTooLong, NameInvalid };

/// A name is 1 to `name_len_max` bytes of UTF-8 with no whitespace or
/// control characters, so it is one word on the command line and safe to
/// print to the terminal.
pub fn validateName(text: []const u8) NameError!void {
    if (text.len == 0) return error.NameEmpty;
    if (text.len > name_len_max) return error.NameTooLong;
    const view = std.unicode.Utf8View.init(text) catch return error.NameInvalid;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |code_point| switch (code_point) {
        0x00...0x20, 0x7f...0xa0 => return error.NameInvalid,
        else => {},
    };
}

items: [capacity]Bookmark = undefined,
len: usize = 0,

pub fn slice(self: *const Bookmarks) []const Bookmark {
    assert(self.len <= capacity);
    return self.items[0..self.len];
}

/// The index of the bookmark called `name`.
pub fn find(self: *const Bookmarks, name: []const u8) ?usize {
    for (self.slice(), 0..) |*bookmark, index| {
        if (std.mem.eql(u8, bookmark.name(), name)) return index;
    }
    return null;
}

/// True if `put` would accept a bookmark called `name`.
pub fn hasRoomFor(self: *const Bookmarks, name: []const u8) bool {
    return self.len < capacity or self.find(name) != null;
}

/// Adds `bookmark`, replacing any bookmark with the same name.
pub fn put(self: *Bookmarks, bookmark: Bookmark) error{BookmarksFull}!void {
    if (self.find(bookmark.name())) |index| self.removeAt(index);
    if (self.len == capacity) return error.BookmarksFull;
    var index: usize = 0;
    while (index < self.len and self.items[index].before(&bookmark)) index += 1;
    std.mem.copyBackwards(Bookmark, self.items[index + 1 .. self.len + 1], self.items[index..self.len]);
    self.items[index] = bookmark;
    self.len += 1;
    self.assertSorted();
}

/// Removes the bookmark called `name`. False if there is none.
pub fn remove(self: *Bookmarks, name: []const u8) bool {
    const index = self.find(name) orelse return false;
    self.removeAt(index);
    return true;
}

fn removeAt(self: *Bookmarks, index: usize) void {
    assert(index < self.len);
    std.mem.copyForwards(Bookmark, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
    self.len -= 1;
}

fn assertSorted(self: *const Bookmarks) void {
    const items = self.slice();
    if (items.len < 2) return;
    for (items[0 .. items.len - 1], items[1..]) |*bookmark, *next| assert(bookmark.before(next));
}

const testing = std.testing;

fn names(bookmarks: *const Bookmarks) ![]const u8 {
    const state = struct {
        var buffer: [256]u8 = undefined;
    };
    var out: std.Io.Writer = .fixed(&state.buffer);
    for (bookmarks.slice()) |*bookmark| try out.print("{s} ", .{bookmark.name()});
    return out.buffered();
}

test "bookmarks stay in document order" {
    var bookmarks: Bookmarks = .{};
    try bookmarks.put(.init("end", 9, 0));
    try bookmarks.put(.init("intro", 0, 100));
    try bookmarks.put(.init("top", 0, 0));
    try bookmarks.put(.init("b", 4, 10));
    try bookmarks.put(.init("a", 4, 10));
    try testing.expectEqualStrings("top intro a b end ", try names(&bookmarks));
}

test "put replaces a bookmark of the same name and moves it" {
    var bookmarks: Bookmarks = .{};
    try bookmarks.put(.init("x", 1, 0));
    try bookmarks.put(.init("y", 2, 0));
    try bookmarks.put(.init("x", 3, 5));
    try testing.expectEqualStrings("y x ", try names(&bookmarks));
    try testing.expectEqual(3, bookmarks.items[bookmarks.find("x").?].page);
}

test "remove and find" {
    var bookmarks: Bookmarks = .{};
    try bookmarks.put(.init("x", 1, 0));
    try bookmarks.put(.init("y", 2, 0));
    try testing.expect(bookmarks.remove("x"));
    try testing.expect(!bookmarks.remove("x"));
    try testing.expectEqual(null, bookmarks.find("x"));
    try testing.expectEqual(0, bookmarks.find("y"));
    try testing.expect(bookmarks.remove("y"));
    try testing.expectEqual(0, bookmarks.len);
}

test "a full list refuses new names but still moves existing ones" {
    var bookmarks: Bookmarks = .{};
    var buffer: [8]u8 = undefined;
    for (0..capacity) |index| {
        const name = try std.fmt.bufPrint(&buffer, "b{d}", .{index});
        try bookmarks.put(.init(name, @intCast(index), 0));
    }
    try testing.expect(!bookmarks.hasRoomFor("new"));
    try testing.expectError(error.BookmarksFull, bookmarks.put(.init("new", 0, 0)));
    try testing.expect(bookmarks.hasRoomFor("b7"));
    try bookmarks.put(.init("b7", 1000, 0));
    try testing.expectEqualStrings("b7", bookmarks.slice()[capacity - 1].name());
}

test validateName {
    try validateName("chapter-3");
    try validateName("\u{7b2c}\u{4e00}\u{7ae0}");
    const longest: [name_len_max]u8 = @splat('x');
    const too_long: [name_len_max + 1]u8 = @splat('x');
    try validateName(&longest);
    try testing.expectError(error.NameEmpty, validateName(""));
    try testing.expectError(error.NameTooLong, validateName(&too_long));
    try testing.expectError(error.NameInvalid, validateName("a b"));
    try testing.expectError(error.NameInvalid, validateName("a\x1b[2J"));
    try testing.expectError(error.NameInvalid, validateName("a\u{9b}b"));
    try testing.expectError(error.NameInvalid, validateName("a\u{a0}b"));
    try testing.expectError(error.NameInvalid, validateName("\xe9t\xe9"));
}
