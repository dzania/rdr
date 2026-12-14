//! Page images held by the terminal, keyed by page and render scale.
//!
//! A full-pane page image is 8 to 17 MB and the terminal's image quota is
//! finite (kitty's default is 320 MB), so the cache holds the pages on
//! screen, one more on each side, and at most `bytes_budget` in all. The
//! least recently used image goes first, but never one used since the last
//! `beginFrame`: that one is on screen.
const PageCache = @This();

const std = @import("std");
const assert = std.debug.assert;
const Viewport = @import("Viewport.zig");
const kitty = @import("kitty.zig");

/// The pages on screen and a page prefetched on each side.
pub const capacity = Viewport.placements_max + 2;

/// Room for two of the largest images, so two pages at the highest zoom
/// can share the screen. Exceeded only by images on screen.
pub const bytes_budget = 2 * Viewport.image_bytes_max;

pub const Entry = struct {
    id: kitty.ImageId,
    page: u32,
    scale: f32,
    width: u32,
    height: u32,
    /// The frame that last used it.
    frame: u32 = 0,

    pub fn bytes(self: Entry) u64 {
        return @as(u64, self.width) * self.height * 3;
    }
};

/// Images the terminal should delete, after an `insert`.
pub const Evicted = struct {
    ids: [capacity]kitty.ImageId = undefined,
    len: usize = 0,

    pub fn append(self: *Evicted, id: kitty.ImageId) void {
        assert(self.len < capacity);
        self.ids[self.len] = id;
        self.len += 1;
    }

    pub fn slice(self: *const Evicted) []const kitty.ImageId {
        return self.ids[0..self.len];
    }
};

/// Most recently used first; empty slots are at the end.
entries: [capacity]?Entry = @splat(null),
next_id: u32 = @backingInt(kitty.ImageId.highlight) + 1,
frame: u32 = 1,

/// Starts a frame: images used from now on are on screen until the next.
pub fn beginFrame(self: *PageCache) void {
    self.frame +%= 1;
}

pub fn get(self: *PageCache, page: u32, scale: f32) ?Entry {
    for (self.entries, 0..) |slot, index| {
        const entry = slot orelse return null;
        if (entry.page == page and entry.scale == scale) {
            std.mem.rotate(?Entry, self.entries[0 .. index + 1], index);
            self.entries[0].?.frame = self.frame;
            return self.entries[0].?;
        }
    }
    return null;
}

/// True if the image of `page` at `scale` is held. Unlike `get`, does not
/// count as a use.
pub fn contains(self: *const PageCache, page: u32, scale: f32) bool {
    for (self.entries) |slot| {
        const entry = slot orelse return false;
        if (entry.page == page and entry.scale == scale) return true;
    }
    return false;
}

/// True if an image of `bytes` fits in the budget once every image not on
/// screen is evicted. For prefetching, which must not push images on screen
/// out or the total over the budget.
pub fn canHold(self: *const PageCache, bytes: u64) bool {
    var on_screen: u64 = 0;
    for (self.entries) |slot| {
        const entry = slot orelse break;
        if (entry.frame == self.frame) on_screen += entry.bytes();
    }
    return on_screen + bytes <= bytes_budget;
}

/// Empties the cache, as a reload does, and returns every image it held.
pub fn clear(self: *PageCache) Evicted {
    var all: Evicted = .{};
    for (self.entries) |slot| {
        const entry = slot orelse break;
        all.append(entry.id);
    }
    self.entries = @splat(null);
    return all;
}

/// A fresh id for an image about to be inserted. Never reused, so an id
/// taken for an image that then failed to render is simply skipped.
pub fn newId(self: *PageCache) kitty.ImageId {
    const id: kitty.ImageId = @fromBackingInt(self.next_id);
    self.next_id += 1;
    return id;
}

/// Adds the image of `page` at `scale`, under `id` from `newId`, and returns
/// it with the images evicted to make room. The caller transmits the new
/// image and deletes the evicted ones.
pub fn insert(self: *PageCache, id: kitty.ImageId, page: u32, scale: f32, width: u32, height: u32) struct { Entry, Evicted } {
    assert(@backingInt(id) < self.next_id);
    const entry: Entry = .{ .id = id, .page = page, .scale = scale, .width = width, .height = height, .frame = self.frame };
    var evicted: Evicted = .{};
    while (self.lru()) |index| {
        const oldest = self.entries[index].?;
        const full = index + 1 == capacity;
        const over = self.total() + entry.bytes() > bytes_budget;
        // A full cache always gives up its oldest: more pages are never on
        // screen than `capacity` leaves room for.
        if (!full and !(over and oldest.frame != self.frame)) break;
        evicted.append(oldest.id);
        self.entries[index] = null;
    }
    std.mem.copyBackwards(?Entry, self.entries[1..], self.entries[0 .. capacity - 1]);
    self.entries[0] = entry;
    return .{ entry, evicted };
}

/// The index of the least recently used image.
fn lru(self: *const PageCache) ?usize {
    var index: usize = capacity;
    while (index > 0) {
        index -= 1;
        if (self.entries[index] != null) return index;
    }
    return null;
}

fn total(self: *const PageCache) u64 {
    var sum: u64 = 0;
    for (self.entries) |slot| {
        const entry = slot orelse break;
        sum += entry.bytes();
    }
    return sum;
}

const testing = std.testing;

test "get finds an image only at the same page and scale" {
    var cache: PageCache = .{};
    const entry, const evicted = cache.insert(cache.newId(), 4, 1.5, 100, 200);
    try testing.expectEqual(0, evicted.len);
    try testing.expectEqual(entry.id, cache.get(4, 1.5).?.id);
    try testing.expectEqual(null, cache.get(4, 2.0));
    try testing.expectEqual(null, cache.get(5, 1.5));
}

test "ids are fresh and never a reserved id" {
    var cache: PageCache = .{};
    const first = cache.insert(cache.newId(), 0, 1, 1, 1)[0].id;
    const second = cache.insert(cache.newId(), 1, 1, 1, 1)[0].id;
    try testing.expect(first != kitty.ImageId.probe);
    try testing.expect(first != kitty.ImageId.highlight);
    try testing.expect(first != second);
}

test "a full cache evicts the least recently used image" {
    var cache: PageCache = .{};
    const page0 = cache.insert(cache.newId(), 0, 1, 1, 1)[0].id;
    const page1 = cache.insert(cache.newId(), 1, 1, 1, 1)[0].id;
    for (2..capacity) |page| _ = cache.insert(cache.newId(), @intCast(page), 1, 1, 1);
    _ = cache.get(0, 1); // Page 1 is now the oldest.

    const evicted = cache.insert(cache.newId(), capacity, 1, 1, 1)[1];
    try testing.expectEqualSlices(kitty.ImageId, &.{page1}, evicted.slice());
    try testing.expectEqual(null, cache.get(1, 1));
    try testing.expectEqual(page0, cache.get(0, 1).?.id);
}

/// Image width in the byte-budget tests: 1024 pixels of 3 bytes is 3 KiB a
/// row, so 32768 rows make 96 MiB.
const mib_side = 1024;

test "the byte budget evicts old images but not ones on screen" {
    var cache: PageCache = .{};
    // Each is 96 MiB: 3 bytes a pixel, 1024 x 32768.
    const tall = 32 * mib_side;
    _ = cache.insert(cache.newId(), 0, 1, mib_side, tall);
    cache.beginFrame();
    _ = cache.insert(cache.newId(), 1, 1, mib_side, tall);
    _ = cache.insert(cache.newId(), 2, 1, mib_side, tall);
    // Three would pass 256 MiB: the one from the earlier frame goes.
    try testing.expectEqual(null, cache.get(0, 1));
    // A fourth on screen goes over the budget rather than evict a page in
    // view.
    const evicted = cache.insert(cache.newId(), 3, 1, mib_side, tall)[1];
    try testing.expectEqual(0, evicted.len);
    try testing.expect(cache.get(1, 1) != null);
    try testing.expect(cache.total() > bytes_budget);
}

test "canHold counts only images on screen" {
    var cache: PageCache = .{};
    const tall = 32 * mib_side;
    _ = cache.insert(cache.newId(), 0, 1, mib_side, tall);
    _ = cache.insert(cache.newId(), 1, 1, mib_side, tall);
    try testing.expect(!cache.canHold(96 << 20));
    cache.beginFrame();
    // Both are from an earlier frame now, and could be evicted.
    try testing.expect(cache.canHold(96 << 20));
    _ = cache.get(0, 1);
    try testing.expect(cache.canHold(96 << 20));
    _ = cache.get(1, 1);
    try testing.expect(!cache.canHold(96 << 20));
}

test "clear empties the cache and returns every image" {
    var cache: PageCache = .{};
    const first = cache.insert(cache.newId(), 0, 1, 1, 1)[0].id;
    const second = cache.insert(cache.newId(), 1, 1, 1, 1)[0].id;
    const all = cache.clear();
    try testing.expectEqualSlices(kitty.ImageId, &.{ second, first }, all.slice());
    try testing.expectEqual(null, cache.get(0, 1));
    try testing.expectEqual(0, cache.clear().len);
}
