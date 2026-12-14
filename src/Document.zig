//! A document opened with MuPDF through the C shim in `shim.c`.
const Document = @This();

const std = @import("std");
const assert = std.debug.assert;
const shim = @import("shim");

handle: *shim.doc,
page_count: u32,

pub const OpenError = error{ OutOfMemory, OpenFailed };
pub const Error = error{ OutOfMemory, PageFailed, RenderFailed };
pub const OutlineError = error{ OutOfMemory, OutlineFailed };
/// MuPDF could not extract the page's text.
pub const TextError = error{TextFailed};

/// A position on a page in points from its top-left corner, the space
/// `pageSize` measures. Multiply by a render scale to get image pixels.
pub const Point = shim.doc_point;
/// An area of a page in the same space as `Point`.
pub const Rect = shim.doc_rect;

/// Selected text: NUL-terminated UTF-8 owned by MuPDF.
pub const Text = struct {
    bytes: [:0]const u8,
    raw: [*c]u8,

    pub fn deinit(self: *Text, doc: Document) void {
        shim.doc_text_drop(doc.handle, self.raw);
        self.* = undefined;
    }
};

/// A table of contents entry. See `doc_outline_item` in `shim.h`.
pub const OutlineItem = shim.doc_outline_item;

/// A page's extent in points (1/72 inch).
pub const PageSize = struct {
    /// In the page's own coordinates, which need not start at 0. Kept
    /// whole because MuPDF's pixel rounding depends on where it starts.
    bounds: Rect,

    /// A page of `width` by `height` points starting at 0.
    pub fn init(width_pt: f32, height_pt: f32) PageSize {
        return .{ .bounds = .{ .x0 = 0, .y0 = 0, .x1 = width_pt, .y1 = height_pt } };
    }

    pub fn width(self: PageSize) f32 {
        return self.bounds.x1 - self.bounds.x0;
    }

    pub fn height(self: PageSize) f32 {
        return self.bounds.y1 - self.bounds.y0;
    }
};

/// Image size in pixels.
pub const ImageSize = struct {
    width: u32,
    height: u32,

    /// Bytes of packed 8-bit RGB.
    pub fn bytes(self: ImageSize) usize {
        return @as(usize, self.width) * self.height * 3;
    }
};

/// Opens `path`. On failure, MuPDF's reason is left in `message` as a
/// NUL-terminated string.
pub fn open(path: [:0]const u8, message: []u8) OpenError!Document {
    var handle: ?*shim.doc = null;
    var page_count: c_int = 0;
    switch (shim.doc_open(path.ptr, &handle, &page_count, message.ptr, message.len)) {
        shim.DOC_OK => {},
        shim.DOC_E_NOMEM => return error.OutOfMemory,
        else => return error.OpenFailed,
    }
    assert(page_count >= 1);
    return .{ .handle = handle.?, .page_count = @intCast(page_count) };
}

pub fn close(self: Document) void {
    shim.doc_close(self.handle);
}

pub fn pageSize(self: Document, page: u32) Error!PageSize {
    assert(page < self.page_count);
    var size: PageSize = undefined;
    try check(shim.doc_page_bounds(self.handle, @intCast(page), &size.bounds));
    assert(size.width() > 0);
    assert(size.height() > 0);
    return size;
}

/// The table of contents in reading order, empty if the document has none.
/// Loaded on the first call; the items live until `close`. Their `open`
/// fields belong to the caller.
pub fn outline(self: Document) OutlineError![]OutlineItem {
    var items: [*c]OutlineItem = null;
    var count: c_int = 0;
    switch (shim.doc_outline(self.handle, &items, &count)) {
        shim.DOC_OK => {},
        shim.DOC_E_NOMEM => return error.OutOfMemory,
        shim.DOC_E_OUTLINE => return error.OutlineFailed,
        else => unreachable, // doc_outline returns no other status.
    }
    assert(count >= 0);
    assert(count <= shim.DOC_OUTLINE_ITEMS_MAX);
    if (count == 0) return &.{};
    const result = items[0..@intCast(count)];
    for (result) |item| {
        assert(item.title != null);
        assert(item.page >= -1);
        assert(item.page < self.page_count);
        assert(item.y >= 0);
    }
    return result;
}

/// The size of the image of a page of `size` at `scale`, rounded as MuPDF
/// rounds it. Pure: nothing is loaded.
pub fn imageSize(size: PageSize, scale: f32) error{PageFailed}!ImageSize {
    assert(scale > 0);
    var width: c_int = 0;
    var height: c_int = 0;
    if (shim.doc_image_size(size.bounds, scale, &width, &height) != shim.DOC_OK) return error.PageFailed;
    assert(width > 0);
    assert(height > 0);
    return .{ .width = @intCast(width), .height = @intCast(height) };
}

/// Renders `page` at `scale` pixels per point into `pixels`, packed 8-bit
/// RGB of `size`, normally `imageSize` of the page. Writing straight into
/// the caller's memory saves a copy of the whole image.
pub fn render(self: Document, page: u32, scale: f32, pixels: []u8, size: ImageSize) Error!void {
    assert(page < self.page_count);
    assert(scale > 0);
    assert(size.width > 0);
    assert(size.height > 0);
    assert(size.width <= std.math.maxInt(c_int));
    assert(size.height <= std.math.maxInt(c_int));
    assert(pixels.len == size.bytes());
    try check(shim.doc_render(self.handle, @intCast(page), scale, pixels.ptr, @intCast(size.width), @intCast(size.height)));
}

/// Rectangles covering the text from `a` to `b` on `page` in reading order,
/// roughly one per line. A selection needing more than `rects.len` is cut
/// short. Extracts the page's text on the first call for that page.
pub fn highlight(self: Document, page: u32, a: Point, b: Point, rects: []Rect) TextError![]Rect {
    assert(page < self.page_count);
    assert(rects.len > 0);
    assert(rects.len <= std.math.maxInt(c_int));
    assertFinite(a);
    assertFinite(b);
    var count: c_int = 0;
    try checkText(shim.doc_highlight(self.handle, @intCast(page), a, b, rects.ptr, @intCast(rects.len), &count));
    assert(count >= 0);
    assert(count <= rects.len);
    const result = rects[0..@intCast(count)];
    for (result) |rect| {
        assert(rect.x0 <= rect.x1);
        assert(rect.y0 <= rect.y1);
    }
    return result;
}

/// The text from `a` to `b` on `page` in reading order, with "\n" line
/// endings; empty when the selection holds no text. Release with
/// `Text.deinit`.
pub fn copy(self: Document, page: u32, a: Point, b: Point) TextError!Text {
    assert(page < self.page_count);
    assertFinite(a);
    assertFinite(b);
    var raw: [*c]u8 = null;
    try checkText(shim.doc_copy(self.handle, @intCast(page), a, b, &raw));
    assert(raw != null);
    return .{ .bytes = std.mem.span(@as([*:0]const u8, @ptrCast(raw))), .raw = raw };
}

fn assertFinite(point: Point) void {
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
}

fn checkText(status: c_int) TextError!void {
    return switch (status) {
        shim.DOC_OK => {},
        shim.DOC_E_TEXT => error.TextFailed,
        else => unreachable, // doc_highlight and doc_copy return no other status.
    };
}

fn check(status: c_int) Error!void {
    return switch (status) {
        shim.DOC_OK => {},
        shim.DOC_E_NOMEM => error.OutOfMemory,
        shim.DOC_E_PAGE => error.PageFailed,
        shim.DOC_E_RENDER => error.RenderFailed,
        else => unreachable, // doc_page_bounds and doc_render return no other status.
    };
}

const testing = std.testing;

test imageSize {
    try testing.expectEqual(ImageSize{ .width = 150, .height = 300 }, try imageSize(.init(100, 200), 1.5));
    // Rounded outward from where the page starts, as MuPDF rounds: 0.4
    // to 100.4 covers pixels 0 through 100.
    const offset: PageSize = .{ .bounds = .{ .x0 = 0.4, .y0 = 0, .x1 = 100.4, .y1 = 10 } };
    try testing.expectEqual(ImageSize{ .width = 101, .height = 10 }, try imageSize(offset, 1));
    try testing.expectError(error.PageFailed, imageSize(.init(100, 0.001), 0.1));
}

/// One 100 x 100 pt page with a black square over its bottom-left quarter.
/// No xref table: MuPDF rebuilds it, as it does for any damaged file.
const test_pdf =
    \\%PDF-1.4
    \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
    \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
    \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >> endobj
    \\4 0 obj << /Length 14 >> stream
    \\0 0 50 50 re f
    \\endstream endobj
    \\trailer << /Root 1 0 R >>
    \\%%EOF
    \\
;

fn openTestPdf(path_buffer: []u8) !Document {
    const path = try std.fmt.bufPrintSentinel(path_buffer, "/tmp/rdr-test-{d}.pdf", .{std.c.getpid()}, 0);
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try testing.expectEqual(test_pdf.len, @as(usize, @intCast(std.c.write(fd, test_pdf, test_pdf.len))));
    var message: [256]u8 = undefined;
    return open(path, &message);
}

test "render draws straight into the caller's pixels" {
    var path_buffer: [64]u8 = undefined;
    const doc = try openTestPdf(&path_buffer);
    defer doc.close();
    defer _ = std.c.unlink(@ptrCast(&path_buffer));
    try testing.expectEqual(1, doc.page_count);

    const size = try doc.pageSize(0);
    try testing.expectEqual(100, size.width());
    try testing.expectEqual(100, size.height());
    const image = try imageSize(size, 0.5);
    try testing.expectEqual(ImageSize{ .width = 50, .height = 50 }, image);

    var pixels: [50 * 50 * 3]u8 = @splat(0x7f);
    try doc.render(0, 0.5, &pixels, image);
    const pixel = struct {
        fn at(bytes: []const u8, x: usize, y: usize) [3]u8 {
            return bytes[(y * 50 + x) * 3 ..][0..3].*;
        }
    }.at;
    // The square is at the bottom left of the image, and the rest is white.
    try testing.expectEqual([3]u8{ 0, 0, 0 }, pixel(&pixels, 5, 45));
    try testing.expectEqual([3]u8{ 0xff, 0xff, 0xff }, pixel(&pixels, 45, 5));
    try testing.expectEqual([3]u8{ 0xff, 0xff, 0xff }, pixel(&pixels, 45, 45));

    // A buffer of another size is cropped at the right and bottom, not
    // shifted, so the top-left corner stays white.
    var small: [10 * 10 * 3]u8 = @splat(0x7f);
    try doc.render(0, 0.5, &small, .{ .width = 10, .height = 10 });
    for (0..small.len) |index| try testing.expectEqual(0xff, small[index]);
}

test "Markdown is converted, laid out on A4 pages, and outlined by its headings" {
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/rdr-test-{d}.md", .{std.c.getpid()}, 0);
    const markdown =
        \\# Notes
        \\
        \\Some *emphasis*, `code`, and a [link](https://example.com).
        \\
        \\## Table
        \\
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
        \\
    ;
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
    try testing.expect(fd >= 0);
    try testing.expectEqual(markdown.len, @as(usize, @intCast(std.c.write(fd, markdown, markdown.len))));
    _ = std.c.close(fd);
    defer _ = std.c.unlink(path);

    var message: [256]u8 = undefined;
    const doc = try open(path, &message);
    defer doc.close();
    try testing.expectEqual(1, doc.page_count);
    const size = try doc.pageSize(0);
    try testing.expectEqual(595, size.width());
    try testing.expectEqual(842, size.height());

    const entries = try doc.outline();
    try testing.expectEqual(2, entries.len);
    try testing.expectEqualStrings("Notes", std.mem.span(entries[0].title));
    try testing.expectEqualStrings("Table", std.mem.span(entries[1].title));
    try testing.expectEqual(1, entries[1].depth);

    // The heading is rendered: some pixel in the top band is not white.
    const image = try imageSize(size, 0.25);
    const pixels = try testing.allocator.alloc(u8, image.bytes());
    defer testing.allocator.free(pixels);
    try doc.render(0, 0.25, pixels, image);
    const band = pixels[0 .. image.bytes() / 6];
    try testing.expect(std.mem.indexOfNone(u8, band, &.{0xff}) != null);
}
