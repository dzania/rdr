//! The bookmark list view: which row is selected and which is at the top.
//!
//! Pure state with no I/O. The list itself lives elsewhere and must not
//! change while the view is open; every call takes its length.
const ListView = @This();

const std = @import("std");
const assert = std.debug.assert;
const Command = @import("input.zig").ListCommand;

selected: usize = 0,
top: usize = 0,

/// Selects `index` of a list of `len`, with the top row reset.
pub fn init(index: usize, len: usize) ListView {
    assert(index < len);
    return .{ .selected = index, .top = 0 };
}

pub fn apply(self: *ListView, command: Command, len: usize) void {
    assert(self.selected < len);
    switch (command) {
        .quit, .select => unreachable, // The caller handles them.
        .down => {
            if (self.selected + 1 < len) self.selected += 1;
        },
        .up => self.selected -|= 1,
        .first => self.selected = 0,
        .last => self.selected = len - 1,
    }
    assert(self.selected < len);
}

/// Moves `top` the least needed for the selection to be within `rows`
/// rows of it.
pub fn scrollIntoView(self: *ListView, rows: usize) void {
    assert(rows > 0);
    if (self.selected < self.top) {
        self.top = self.selected;
    } else if (self.selected - self.top >= rows) {
        self.top = self.selected + 1 - rows;
    }
    assert(self.top <= self.selected);
    assert(self.selected - self.top < rows);
}

const testing = std.testing;

test "moves stop at both ends" {
    var view: ListView = .init(0, 3);
    view.apply(.up, 3);
    try testing.expectEqual(0, view.selected);
    view.apply(.down, 3);
    view.apply(.down, 3);
    view.apply(.down, 3);
    try testing.expectEqual(2, view.selected);
    view.apply(.first, 3);
    try testing.expectEqual(0, view.selected);
    view.apply(.last, 3);
    try testing.expectEqual(2, view.selected);
}

test "a single row" {
    var view: ListView = .init(0, 1);
    for ([_]Command{ .down, .up, .first, .last }) |command| view.apply(command, 1);
    view.scrollIntoView(1);
    try testing.expectEqual(0, view.selected);
    try testing.expectEqual(0, view.top);
}

test "scrolling keeps the selection on screen" {
    var view: ListView = .init(9, 10);
    view.scrollIntoView(4);
    try testing.expectEqual(6, view.top);
    view.apply(.up, 10);
    view.scrollIntoView(4);
    try testing.expectEqual(6, view.top);
    view.apply(.first, 10);
    view.scrollIntoView(4);
    try testing.expectEqual(0, view.top);
    // A taller pane after a resize keeps the top row.
    view.apply(.last, 10);
    view.scrollIntoView(4);
    view.scrollIntoView(20);
    try testing.expectEqual(6, view.top);
}
