//! Which part of the document is on screen, and how commands move it.
//!
//! Pure state with no I/O. Pages are stacked top to bottom with `page_gap`
//! pixels between them, as in zathura's continuous mode, so scrolling runs
//! from one page into the next. The position is the page at the top of the
//! pane, `page`, and how far down that page's slot the pane starts, `y`: a
//! slot is the page image followed by the gap.
//!
//! Page image sizes come from the caller as a `pages` argument with a
//! `size(page: u32) !Size` method, giving the page's image size at the
//! current zoom. Only pages on screen or next to it are asked for, so a long
//! document is never measured whole.
//!
//! Vertical scrolling is animated: a scroll command adds to `pending`, and
//! each `tick` moves part of what is left, so the document glides instead of
//! jumping. Holding a key adds to the same glide.
const Viewport = @This();

const std = @import("std");
const assert = std.debug.assert;
const Command = @import("input.zig").Command;
const Document = @import("Document.zig");
const Tty = @import("Tty.zig");
const kitty = @import("kitty.zig");

pub const zoom_step = 1.2;
pub const zoom_min = 0.1;
pub const zoom_max = 16.0;

/// Largest page image in bytes. Caps the zoom on large pages so a single
/// image cannot exhaust the terminal's image quota.
pub const image_bytes_max = 128 << 20;

/// Pixels between two pages, where the terminal background shows.
pub const page_gap = 8;

/// Most pages on screen at once. At the lowest zoom a page of ordinary
/// proportions takes about a quarter of the pane, so this many fill it; any
/// more stay blank.
pub const placements_max = 6;

/// Rows moved by `j` and `k`. About zathura's 40 px scroll step at
/// common font sizes.
const line_rows = 2;
/// Rows moved by one wheel report. Trackpads send many reports per swipe,
/// so it is smaller than a key's step.
const wheel_rows = 1;
/// Columns moved by `h` and `l`.
const scroll_columns = 3;

/// Each `tick` moves this fraction of the pending distance, at least a
/// pixel: fast at first, easing out at the end. A step settles in about a
/// dozen frames.
const ease_numerator = 3;
const ease_denominator = 10;
comptime {
    assert(ease_numerator > 0);
    assert(ease_numerator < ease_denominator);
}

/// A page image's size in pixels.
pub const Size = Document.ImageSize;

/// A position on the pane in pixels from its top-left corner.
pub const Point = struct {
    x: u32,
    y: u32,
};

/// One page on screen: the part of its image shown, and where.
pub const Placement = struct {
    page: u32,
    /// The shown part of the page image.
    rect: kitty.Rect,
    /// The pane pixel where the top-left corner of `rect` is drawn.
    /// `pane_x` is a whole number of cells, `pane_y` any pixel.
    pane_x: u32,
    pane_y: u32,

    /// The image pixel under `point`, clamped to the part shown, so a point
    /// beside the page or past its edge gives the nearest pixel shown.
    pub fn imagePoint(self: Placement, point: Point) Point {
        assert(self.rect.width > 0);
        assert(self.rect.height > 0);
        const x = std.math.clamp(point.x, self.pane_x, self.pane_x + self.rect.width - 1) - self.pane_x;
        const y = std.math.clamp(point.y, self.pane_y, self.pane_y + self.rect.height - 1) - self.pane_y;
        return .{ .x = self.rect.x + x, .y = self.rect.y + y };
    }

    /// The part of `rect`, in image pixels, that is on screen, in pane
    /// pixels. Null if none of it is.
    pub fn paneRect(self: Placement, rect: kitty.Rect) ?kitty.Rect {
        const x0 = @max(rect.x, self.rect.x);
        const y0 = @max(rect.y, self.rect.y);
        const x1 = @min(rect.x +| rect.width, self.rect.x + self.rect.width);
        const y1 = @min(rect.y +| rect.height, self.rect.y + self.rect.height);
        if (x0 >= x1 or y0 >= y1) return null;
        return .{
            .x = self.pane_x + x0 - self.rect.x,
            .y = self.pane_y + y0 - self.rect.y,
            .width = x1 - x0,
            .height = y1 - y0,
        };
    }

    /// The pane rows the placement covers, as a half-open pixel range.
    pub fn bottom(self: Placement) u32 {
        return self.pane_y + self.rect.height;
    }
};

/// The page at the top of the pane.
page: u32,
page_count: u32,
/// The page under the middle of the pane, as `layout` last found it: the
/// one being read, shown in the status line and moved from by `J` and `K`.
current: u32,
/// Relative to fit-width: 1.0 makes the page as wide as the pane.
zoom: f32 = 1.0,
x: u32 = 0,
/// Pixels down the top page's slot. `layout` brings it below the slot's
/// end, moving to later pages.
y: u32 = 0,
cell: Size,
/// The pane above the status line, in pixels.
area: Size,
/// Pixels left to scroll: positive down, negative up. At most a pane
/// height either way.
pending: i64 = 0,

pub fn init(page: u32, page_count: u32, pane: Tty.Size) Viewport {
    assert(page < page_count);
    var viewport: Viewport = .{
        .page = page,
        .page_count = page_count,
        .current = page,
        .cell = undefined,
        .area = undefined,
    };
    viewport.resize(pane);
    return viewport;
}

pub fn resize(self: *Viewport, pane: Tty.Size) void {
    assert(pane.rows >= 2);
    self.pending = 0;
    self.cell = .{ .width = pane.cell_width, .height = pane.cell_height };
    self.area = .{
        .width = @as(u32, pane.cols) * pane.cell_width,
        .height = @as(u32, pane.rows - 1) * pane.cell_height,
    };
}

/// Render scale for a page of `size` points: `zoom` times the scale that
/// makes it as wide as the pane, capped so its image stays within
/// `image_bytes_max`. Pure, so every caller gets the same value for the
/// same page and the page cache keeps hitting.
pub fn scaleOf(zoom: f32, area_width: u32, size: Document.PageSize) f32 {
    assert(size.width() > 0);
    assert(size.height() > 0);
    const fit_width = @as(f32, @floatFromInt(area_width)) / size.width();
    const scale_max = @sqrt(image_bytes_max / (3 * size.width() * size.height()));
    return @min(zoom * fit_width, scale_max);
}

/// `scaleOf` at the current zoom. Lowers `zoom` first when it would exceed
/// the cap for this page, so zooming in past the cap does nothing instead
/// of piling up steps that zooming out must undo.
pub fn scale(self: *Viewport, size: Document.PageSize) f32 {
    const fit_width = @as(f32, @floatFromInt(self.area.width)) / size.width();
    const capped = scaleOf(self.zoom, self.area.width, size);
    if (self.zoom * fit_width > capped) self.zoom = capped / fit_width;
    return scaleOf(self.zoom, self.area.width, size);
}

/// Brings the position within the document, so the pane starts on a page
/// and the end of the last page is never above the pane's bottom, and
/// returns the pages on screen from top to bottom. Updates `current`.
pub fn layout(self: *Viewport, pages: anytype, out: *[placements_max]Placement) ![]Placement {
    assert(self.page < self.page_count);
    try self.settleForward(pages);
    _ = try self.clampEnd(pages);
    const top_size = try pages.size(self.page);
    // Horizontal scrolling follows the top page; others are cut to fit.
    self.x = @min(self.x, top_size.width -| self.area.width);

    const area_height: i64 = self.area.height;
    const centre = @divFloor(area_height, 2);
    var len: usize = 0;
    var current: ?u32 = null;
    var page = self.page;
    // The pane row of the page's top edge, above the pane at first.
    var top: i64 = -@as(i64, self.y);
    while (len < out.len) {
        const size = if (page == self.page) top_size else try pages.size(page);
        const bottom = top + size.height;
        const shown_top = @max(top, 0);
        const shown_bottom = @min(bottom, area_height);
        if (shown_top < shown_bottom) {
            out[len] = self.placement(page, size, top, shown_top, shown_bottom);
            len += 1;
            // The first page reaching past the middle, which is the next
            // page when the middle falls in a gap.
            if (current == null and bottom > centre) current = page;
        }
        top = bottom + page_gap;
        if (top >= area_height or page + 1 == self.page_count) break;
        page += 1;
    }
    assert(len > 0); // `settleForward` and `clampEnd` leave a page on screen.
    self.current = current orelse out[len - 1].page;
    return out[0..len];
}

fn placement(self: Viewport, page: u32, size: Size, top: i64, shown_top: i64, shown_bottom: i64) Placement {
    assert(shown_top >= top);
    assert(shown_top < shown_bottom);
    const width = @min(size.width, self.area.width);
    return .{
        .page = page,
        .rect = .{
            .x = @min(self.x, size.width - width),
            .y = @intCast(shown_top - top),
            .width = width,
            .height = @intCast(shown_bottom - shown_top),
        },
        // A page narrower than the pane is centred to the nearest cell.
        .pane_x = (self.area.width - width) / 2 / self.cell.width * self.cell.width,
        .pane_y = @intCast(shown_top),
    };
}

/// Moves `page` forward past slots that `y` has scrolled beyond.
fn settleForward(self: *Viewport, pages: anytype) !void {
    while (self.page + 1 < self.page_count) {
        const slot = (try pages.size(self.page)).height + page_gap;
        if (self.y < slot) return;
        self.y -= slot;
        self.page += 1;
    }
}

/// Moves up until the end of the last page is at the pane's bottom or
/// below, or the first page is at the top. True if it moved. Walks at most
/// the pages that fit on screen: past that the end is not in view.
fn clampEnd(self: *Viewport, pages: anytype) !bool {
    const area_height: i64 = self.area.height;
    var top: i64 = -@as(i64, self.y);
    var page = self.page;
    for (0..placements_max) |_| {
        const bottom = top + (try pages.size(page)).height;
        if (page + 1 == self.page_count) {
            if (bottom >= area_height) return false;
            _ = try self.moveUp(@intCast(area_height - bottom), pages);
            return true;
        }
        top = bottom + page_gap;
        if (top >= area_height) return false;
        page += 1;
    }
    return false;
}

/// Moves up `distance` pixels, across pages. True if it stopped early at
/// the top of the first page.
fn moveUp(self: *Viewport, distance: u64, pages: anytype) !bool {
    var left = distance;
    while (left > self.y) {
        if (self.page == 0) {
            self.y = 0;
            return true;
        }
        left -= self.y;
        self.page -= 1;
        // The bottom of the previous slot is where this page's top was.
        self.y = (try pages.size(self.page)).height + page_gap;
    }
    self.y -= @intCast(left);
    return false;
}

/// The centre of the cell at 1-based `column` and `row`.
pub fn cellCentre(self: Viewport, column: u32, row: u32) Point {
    return .{
        .x = (column -| 1) *| self.cell.width +| self.cell.width / 2,
        .y = (row -| 1) *| self.cell.height +| self.cell.height / 2,
    };
}

pub fn apply(self: *Viewport, command: Command) void {
    const line = line_rows * self.cell.height;
    const half_page = self.area.height / 2;
    switch (command) {
        .quit, .open_index, .open_command_line, .reload => unreachable, // The caller handles them.
        .scroll_down => return self.addPending(line),
        .scroll_up => return self.addPending(-@as(i64, line)),
        .half_page_down => return self.addPending(half_page),
        .half_page_up => return self.addPending(-@as(i64, half_page)),
        else => {},
    }
    // Anything else ends a glide, so it cannot carry on from a new place.
    self.pending = 0;
    switch (command) {
        .quit,
        .open_index,
        .open_command_line,
        .reload,
        .scroll_down,
        .scroll_up,
        .half_page_down,
        .half_page_up,
        => unreachable, // Handled above.
        .scroll_left => self.x -|= scroll_columns * self.cell.width,
        .scroll_right => self.x +|= scroll_columns * self.cell.width,
        .next_page => self.goTo(@min(self.current + 1, self.page_count - 1)),
        .previous_page => self.goTo(self.current -| 1),
        .first_page => self.goTo(0),
        .last_page => self.goTo(self.page_count - 1),
        .zoom_in => self.setZoom(self.zoom * zoom_step),
        .zoom_out => self.setZoom(self.zoom / zoom_step),
        .fit_width => {
            self.setZoom(1.0);
            self.x = 0;
        },
    }
}

/// One wheel report: a smaller step than `j` and `k`.
pub fn wheel(self: *Viewport, up: bool) void {
    const step: i64 = wheel_rows * self.cell.height;
    self.addPending(if (up) -step else step);
}

fn addPending(self: *Viewport, delta: i64) void {
    // Bounded, so a held key cannot queue a glide that runs on long after
    // it is released.
    const limit: i64 = self.area.height;
    self.pending = std.math.clamp(self.pending + delta, -limit, limit);
}

/// Ends a glide where it is.
pub fn stop(self: *Viewport) void {
    self.pending = 0;
}

/// True while a glide is under way and `tick` should run again.
pub fn animating(self: Viewport) bool {
    return self.pending != 0;
}

/// Moves part of the pending distance, across pages, stopping at the
/// start and end of the document.
pub fn tick(self: *Viewport, pages: anytype) !void {
    if (self.pending == 0) return;
    const distance = @abs(self.pending);
    const move = @max(1, distance * ease_numerator / ease_denominator);
    assert(move <= distance);
    if (self.pending > 0) {
        self.y +|= @intCast(@min(move, std.math.maxInt(u32)));
        try self.settleForward(pages);
        if (try self.clampEnd(pages)) {
            self.pending = 0;
        } else {
            self.pending -= @intCast(move);
        }
    } else {
        if (try self.moveUp(move, pages)) {
            self.pending = 0;
        } else {
            self.pending += @intCast(move);
        }
    }
}

/// Shows `page` from its top.
fn goTo(self: *Viewport, page: u32) void {
    assert(page < self.page_count);
    self.page = page;
    self.current = page;
    self.y = 0;
}

/// Shows `page` from `y` pixels down its image at the current zoom.
/// `layout` keeps the end of the document from rising above the bottom.
pub fn jump(self: *Viewport, page: u32, y: u32) void {
    assert(page < self.page_count);
    self.pending = 0;
    self.page = page;
    self.current = page;
    self.y = y;
}

/// Keeps the same point of the page at the top-left corner.
fn setZoom(self: *Viewport, zoom: f32) void {
    const clamped = std.math.clamp(zoom, zoom_min, zoom_max);
    const ratio = clamped / self.zoom;
    self.x = @intFromFloat(@as(f32, @floatFromInt(self.x)) * ratio);
    self.y = @intFromFloat(@as(f32, @floatFromInt(self.y)) * ratio);
    self.zoom = clamped;
}

const testing = std.testing;

/// Fixed page sizes, as `layout` and `tick` ask for them.
const TestPages = struct {
    sizes: []const Size,

    pub fn size(self: TestPages, page: u32) error{}!Size {
        return self.sizes[page];
    }
};

/// A 100x200 px page area: 10 columns and 10 page rows of 10x20 px cells.
fn testViewport(page: u32, page_count: u32) Viewport {
    const pane: Tty.Size = .{ .rows = 11, .cols = 10, .cell_width = 10, .cell_height = 20 };
    return .init(page, page_count, pane);
}

/// Five pages of `size`.
fn uniform(size: Size) [5]Size {
    return @splat(size);
}

fn layoutOf(viewport: *Viewport, pages: TestPages) ![]Placement {
    const state = struct {
        var out: [placements_max]Placement = undefined;
    };
    return viewport.layout(pages, &state.out);
}

/// Runs the glide to its end and returns the frames it took.
fn settle(viewport: *Viewport, pages: TestPages) !usize {
    var frames: usize = 0;
    while (viewport.animating()) : (frames += 1) {
        try testing.expect(frames < 1000);
        try viewport.tick(pages);
    }
    _ = try layoutOf(viewport, pages);
    return frames;
}

test "the status line row is not part of the area" {
    const viewport = testViewport(0, 1);
    try testing.expectEqual(Size{ .width = 100, .height = 200 }, viewport.area);
}

test "one page fills the pane from its top" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 300 });
    const placements = try layoutOf(&viewport, .{ .sizes = &sizes });
    try testing.expectEqual(1, placements.len);
    try testing.expectEqual(Placement{
        .page = 0,
        .rect = .{ .x = 0, .y = 0, .width = 100, .height = 200 },
        .pane_x = 0,
        .pane_y = 0,
    }, placements[0]);
}

test "scrolling runs from one page into the next with both on screen" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 300 });
    const pages: TestPages = .{ .sizes = &sizes };
    // 250 px down: the last 50 px of page 0, the gap, then page 1's top.
    viewport.y = 250;
    const placements = try layoutOf(&viewport, pages);
    try testing.expectEqual(2, placements.len);
    try testing.expectEqual(Placement{
        .page = 0,
        .rect = .{ .x = 0, .y = 250, .width = 100, .height = 50 },
        .pane_x = 0,
        .pane_y = 0,
    }, placements[0]);
    try testing.expectEqual(Placement{
        .page = 1,
        .rect = .{ .x = 0, .y = 0, .width = 100, .height = 142 },
        .pane_x = 0,
        .pane_y = 50 + page_gap,
    }, placements[1]);
    // Page 1 holds the middle of the pane.
    try testing.expectEqual(1, viewport.current);
}

test "a glide crosses pages and counts the gap" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 300 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.y = 280;
    viewport.apply(.scroll_down); // 40 px.
    _ = try settle(&viewport, pages);
    try testing.expectEqual(1, viewport.page);
    try testing.expectEqual(280 + 40 - (300 + page_gap), viewport.y);
    // And back up across the same boundary.
    viewport.apply(.scroll_up);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(0, viewport.page);
    try testing.expectEqual(280, viewport.y);
}

test "the document starts at the top of the first page" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 300 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.half_page_up);
    try testing.expect(try settle(&viewport, pages) <= 1);
    try testing.expectEqual(0, viewport.page);
    try testing.expectEqual(0, viewport.y);
}

test "the document ends with the last page's bottom at the pane's bottom" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 120 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.last_page);
    const placements = try layoutOf(&viewport, pages);
    // Page 4's 120 px end the pane, after the gap and 72 px of page 3.
    try testing.expectEqual(3, viewport.page);
    try testing.expectEqual(48, viewport.y);
    try testing.expectEqual(2, placements.len);
    try testing.expectEqual(200, placements[1].bottom());
    try testing.expectEqual(4, viewport.current);
    // Scrolling on does nothing and ends at once.
    viewport.apply(.scroll_down);
    try testing.expect(try settle(&viewport, pages) <= 1);
    try testing.expectEqual(48, viewport.y);
}

test "a long last page scrolls to its bottom" {
    var viewport = testViewport(4, 5);
    const sizes = uniform(.{ .width = 100, .height = 350 });
    const pages: TestPages = .{ .sizes = &sizes };
    for (0..3) |_| viewport.apply(.half_page_down);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(4, viewport.page);
    try testing.expectEqual(150, viewport.y);
}

test "a document shorter than the pane stays at its top" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 120 }};
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.half_page_down);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(0, viewport.y);
    viewport.apply(.last_page);
    _ = try layoutOf(&viewport, pages);
    try testing.expectEqual(0, viewport.y);
}

test "J and K move from the page in the middle" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 300 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.y = 250;
    _ = try layoutOf(&viewport, pages);
    try testing.expectEqual(1, viewport.current);
    viewport.apply(.next_page);
    try testing.expectEqual(2, viewport.page);
    try testing.expectEqual(0, viewport.y);
    _ = try layoutOf(&viewport, pages);
    viewport.apply(.previous_page);
    try testing.expectEqual(1, viewport.page);
    viewport.apply(.first_page);
    try testing.expectEqual(0, viewport.page);
    viewport.apply(.previous_page);
    try testing.expectEqual(0, viewport.page);
}

test "small pages: several on screen, at most placements_max" {
    var viewport = testViewport(0, 20);
    const sizes: [20]Size = @splat(.{ .width = 20, .height = 22 });
    const placements = try layoutOf(&viewport, .{ .sizes = &sizes });
    try testing.expectEqual(placements_max, placements.len);
    for (placements, 0..) |shown, index| {
        try testing.expectEqual(index, shown.page);
        try testing.expectEqual(index * (22 + page_gap), shown.pane_y);
        try testing.expectEqual(40, shown.pane_x);
    }
}

test "pages of different widths: the top one scrolls sideways, narrow ones centre" {
    var viewport = testViewport(0, 2);
    const sizes = [_]Size{ .{ .width = 150, .height = 150 }, .{ .width = 40, .height = 150 } };
    const pages: TestPages = .{ .sizes = &sizes };
    for (0..10) |_| viewport.apply(.scroll_right);
    const placements = try layoutOf(&viewport, pages);
    try testing.expectEqual(50, viewport.x);
    try testing.expectEqual(50, placements[0].rect.x);
    try testing.expectEqual(100, placements[0].rect.width);
    try testing.expectEqual(0, placements[1].rect.x);
    try testing.expectEqual(40, placements[1].rect.width);
    try testing.expectEqual(30, placements[1].pane_x);
}

test "zoom keeps the top-left point and fit-width resets it" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 100, .height = 400 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.scroll_down);
    _ = try settle(&viewport, pages);
    viewport.apply(.zoom_in);
    try testing.expectApproxEqAbs(1.2, viewport.zoom, 1e-6);
    try testing.expectEqual(48, viewport.y);
    viewport.apply(.fit_width);
    try testing.expectEqual(1.0, viewport.zoom);
    try testing.expectEqual(0, viewport.x);
}

test "scale fits the page width and caps large images" {
    var viewport = testViewport(0, 1);
    const a4: Document.PageSize = .init(595, 842);
    try testing.expectApproxEqAbs(100.0 / 595.0, viewport.scale(a4), 1e-6);

    viewport.zoom = zoom_max;
    const huge: Document.PageSize = .init(10, 10_000);
    const capped = viewport.scale(huge);
    try testing.expect(viewport.zoom < zoom_max);
    try testing.expectEqual(capped, viewport.scale(huge));
    try testing.expectEqual(capped, scaleOf(viewport.zoom, viewport.area.width, huge));
    const bytes = 3 * (10 * capped) * (10_000 * capped);
    try testing.expect(bytes <= image_bytes_max * 1.001);
}

test "jump keeps the horizontal offset and layout keeps the end in place" {
    var viewport = testViewport(0, 5);
    const sizes = uniform(.{ .width = 150, .height = 300 });
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.scroll_right);
    viewport.jump(4, 1000);
    const placements = try layoutOf(&viewport, pages);
    try testing.expectEqual(4, viewport.page);
    try testing.expectEqual(100, viewport.y);
    try testing.expectEqual(30, placements[0].rect.x);
}

test "a step glides, fast first and easing out" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 1000 }};
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.half_page_down);
    // Nothing moves until the first frame.
    try testing.expectEqual(0, viewport.y);
    try testing.expect(viewport.animating());
    var previous_y: u32 = 0;
    var previous_move: u32 = std.math.maxInt(u32);
    var first = true;
    while (viewport.animating()) {
        try viewport.tick(pages);
        const move = viewport.y - previous_y;
        if (first) try testing.expectEqual(30, move);
        first = false;
        try testing.expect(move > 0);
        try testing.expect(move <= previous_move);
        previous_move = move;
        previous_y = viewport.y;
    }
    try testing.expectEqual(100, viewport.y);
}

test "a step settles in a bounded number of frames" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 1000 }};
    viewport.apply(.scroll_down);
    try testing.expect(try settle(&viewport, .{ .sizes = &sizes }) <= 15);
    try testing.expectEqual(40, viewport.y);
}

test "held keys add to one glide, capped at a pane height" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 1000 }};
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.scroll_down);
    try viewport.tick(pages);
    viewport.apply(.scroll_down);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(80, viewport.y);
    for (0..1000) |_| viewport.apply(.scroll_down);
    try testing.expectEqual(200, viewport.pending);
}

test "reversing mid-glide cancels out" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 1000 }};
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.apply(.half_page_down);
    _ = try settle(&viewport, pages);
    viewport.apply(.scroll_down);
    viewport.apply(.scroll_up);
    try testing.expect(!viewport.animating());
    viewport.apply(.scroll_up);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(60, viewport.y);
}

test "page jumps, zoom, jump, and resize end a glide" {
    var viewport = testViewport(1, 5);
    viewport.apply(.scroll_down);
    viewport.apply(.next_page);
    try testing.expect(!viewport.animating());
    viewport.apply(.scroll_down);
    viewport.apply(.zoom_in);
    try testing.expect(!viewport.animating());
    viewport.apply(.scroll_down);
    viewport.jump(0, 0);
    try testing.expect(!viewport.animating());
    viewport.apply(.scroll_down);
    viewport.resize(.{ .rows = 11, .cols = 10, .cell_width = 10, .cell_height = 20 });
    try testing.expect(!viewport.animating());
}

test "the wheel takes smaller steps than j and k" {
    var viewport = testViewport(0, 1);
    const sizes = [_]Size{.{ .width = 100, .height = 1000 }};
    const pages: TestPages = .{ .sizes = &sizes };
    viewport.wheel(false);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(20, viewport.y);
    viewport.wheel(true);
    _ = try settle(&viewport, pages);
    try testing.expectEqual(0, viewport.y);
}

test "imagePoint follows the crop and clamps to it" {
    const shown: Placement = .{
        .page = 0,
        .rect = .{ .x = 30, .y = 60, .width = 100, .height = 50 },
        .pane_x = 0,
        .pane_y = 58,
    };
    try testing.expectEqual(Point{ .x = 30 + 12, .y = 60 + 2 }, shown.imagePoint(.{ .x = 12, .y = 60 }));
    // Above, below, and right of the placement clamp to its edges.
    try testing.expectEqual(Point{ .x = 30, .y = 60 }, shown.imagePoint(.{ .x = 0, .y = 0 }));
    try testing.expectEqual(Point{ .x = 30 + 99, .y = 60 + 49 }, shown.imagePoint(.{ .x = 500, .y = 500 }));
}

test "paneRect clips to the crop and drops what is off screen" {
    const shown: Placement = .{
        .page = 0,
        .rect = .{ .x = 0, .y = 100, .width = 100, .height = 100 },
        .pane_x = 30,
        .pane_y = 50,
    };
    try testing.expectEqual(
        kitty.Rect{ .x = 30 + 90, .y = 50, .width = 10, .height = 10 },
        shown.paneRect(.{ .x = 90, .y = 90, .width = 20, .height = 20 }).?,
    );
    try testing.expectEqual(null, shown.paneRect(.{ .x = 0, .y = 0, .width = 100, .height = 100 }));
    try testing.expectEqual(null, shown.paneRect(.{ .x = 100, .y = 150, .width = 50, .height = 10 }));
    try testing.expectEqual(null, shown.paneRect(.{ .x = 10, .y = 150, .width = 0, .height = 10 }));
}
