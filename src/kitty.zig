//! The subset of the kitty graphics protocol that rdr uses: transmit an RGB
//! image through shared memory or a temp file, show a crop of it, delete it.
//!
//! An image is written straight into the mapped object (see `Upload`), so
//! its pixels are copied once, by whoever makes them.
//!
//! https://sw.kovidgoyal.net/kitty/graphics-protocol/
const std = @import("std");
const assert = std.debug.assert;
const c = std.c;
const posix = std.posix;
const Writer = std.Io.Writer;
const Tty = @import("Tty.zig");

/// Image ids are nonzero. `probe` is used once at startup, `highlight` is
/// the selection tile, and page images take the ids after them.
pub const ImageId = enum(u32) {
    probe = 1,
    highlight = 2,
    _,
};

pub const Format = enum {
    rgb,
    /// Not premultiplied.
    rgba,

    pub fn bytesPerPixel(self: Format) usize {
        return switch (self) {
            .rgb => 3,
            .rgba => 4,
        };
    }

    /// The `f` key's value.
    fn bits(self: Format) u8 {
        return switch (self) {
            .rgb => 24,
            .rgba => 32,
        };
    }
};

/// A rectangle of an image, in pixels.
pub const Rect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

pub const Error = error{ StoreFailed, NoReply, NoMedium } || Writer.Error || Tty.Error;

/// Where the pixels travel. The terminal reads the object and deletes it.
pub const Medium = enum {
    shm,
    file,

    /// Picks the first medium the terminal accepts by sending a 1x1 image
    /// and reading the reply. Must run after `Tty.enter`, because switching
    /// to the alternate screen clears images.
    pub fn probe(tty: Tty, out: *Writer) Error!Medium {
        for ([_]Medium{ .shm, .file }) |medium| {
            defer medium.remove(.probe);
            var upload = Upload.begin(medium, .probe, 1, 1, .rgb) catch |err| switch (err) {
                error.StoreFailed => continue,
            };
            @memset(upload.pixels, 0); // Black.
            try upload.send(out, .reply);
            if (try readReply(tty)) {
                try delete(out, .probe);
                try out.flush();
                return medium;
            }
        }
        return error.NoMedium;
    }

    /// Removes the object for image `id` if the terminal has not consumed
    /// it. The terminal normally has, so ENOENT is expected and ignored.
    pub fn remove(self: Medium, id: ImageId) void {
        var buffer: [64]u8 = undefined;
        const name = self.objectName(id, &buffer);
        _ = switch (self) {
            .shm => c.shm_unlink(name),
            .file => c.unlink(name),
        };
    }

    /// The name depends only on the pid and image id, so cleanup can
    /// recompute it. Shared memory names must start with "/" and fit in 31
    /// bytes on macOS. The terminal only accepts temp files whose name
    /// contains "tty-graphics-protocol".
    fn objectName(self: Medium, id: ImageId, buffer: *[64]u8) [:0]const u8 {
        const prefix = switch (self) {
            .shm => "/",
            .file => "/tmp/tty-graphics-protocol-",
        };
        const args = .{ prefix, c.getpid(), @backingInt(id) };
        return std.fmt.bufPrintSentinel(buffer, "{s}rdr-{d}-{d}", args, 0) catch
            unreachable; // The longest prefix plus two u32s fits in 64 bytes.
    }

    fn key(self: Medium) u8 {
        return switch (self) {
            .shm => 's',
            .file => 't',
        };
    }

    /// Creates the object for image `id`, `len` bytes, and maps it.
    fn map(self: Medium, id: ImageId, len: usize) error{StoreFailed}![]align(std.heap.page_size_min) u8 {
        var buffer: [64]u8 = undefined;
        const name = self.objectName(id, &buffer);
        self.remove(id); // A crashed run with a recycled pid may have left one.
        errdefer self.remove(id);
        const flags: c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true };
        const mode: c_uint = 0o600;
        const fd = switch (self) {
            .shm => shm_open(name, @bitCast(flags), mode),
            .file => c.open(name, flags, mode),
        };
        if (fd < 0) return error.StoreFailed;
        // The mapping keeps the object; the descriptor is not needed.
        defer _ = c.close(fd);

        if (c.ftruncate(fd, @intCast(len)) != 0) return error.StoreFailed;
        const protection: posix.PROT = .{ .READ = true, .WRITE = true };
        return posix.mmap(null, len, protection, .{ .TYPE = .SHARED }, fd, 0) catch error.StoreFailed;
    }
};

pub const Response = enum { quiet, reply };

/// An image on its way to the terminal: `begin` maps a `medium` object for
/// it, the caller writes the pixels into `pixels`, and `send` hands it over
/// or `cancel` drops it. Exactly one of the two must follow `begin`.
pub const Upload = struct {
    medium: Medium,
    id: ImageId,
    width: u32,
    height: u32,
    format: Format,
    /// Packed pixels, rows without padding. Empty once sent or cancelled.
    pixels: []align(std.heap.page_size_min) u8,

    pub fn begin(medium: Medium, id: ImageId, width: u32, height: u32, format: Format) error{StoreFailed}!Upload {
        assert(width > 0);
        assert(height > 0);
        const len = @as(usize, width) * height * format.bytesPerPixel();
        return .{
            .medium = medium,
            .id = id,
            .width = width,
            .height = height,
            .format = format,
            .pixels = try medium.map(id, len),
        };
    }

    /// Unmaps the pixels and tells the terminal to load them. Flushes `out`.
    pub fn send(self: *Upload, out: *Writer, response: Response) Writer.Error!void {
        self.unmap();
        errdefer self.medium.remove(self.id);
        var name_buffer: [64]u8 = undefined;
        const name = self.medium.objectName(self.id, &name_buffer);
        var encoded: [std.base64.standard.Encoder.calcSize(name_buffer.len)]u8 = undefined;
        try out.print("\x1b_Ga=t,i={d},f={d},s={d},v={d},t={c}{s};{s}\x1b\\", .{
            @backingInt(self.id),
            self.format.bits(),
            self.width,
            self.height,
            self.medium.key(),
            if (response == .quiet) ",q=2" else "",
            std.base64.standard.Encoder.encode(&encoded, name),
        });
        try out.flush();
    }

    /// Unmaps and removes the object without sending it. Does nothing once
    /// `send` has run, so it can sit in an `errdefer` around `send`.
    pub fn cancel(self: *Upload) void {
        if (self.pixels.len == 0) return;
        self.unmap();
        self.medium.remove(self.id);
    }

    fn unmap(self: *Upload) void {
        assert(self.pixels.len > 0);
        posix.munmap(self.pixels);
        self.pixels = &.{};
    }
};

/// Shows `rect` of image `id` at the cursor, at native pixel size, without
/// moving the cursor, as placement `placement`, shifted right and down by
/// `offset.x` and `offset.y` pixels within the cursor's cell, and above
/// images with a lower `z`. Placing an image again under the same
/// placement number moves the earlier placement, without flicker.
pub fn place(out: *Writer, id: ImageId, placement: u32, rect: Rect, offset: Offset) Writer.Error!void {
    assert(placement > 0);
    try out.print("\x1b_Ga=p,i={d},p={d},x={d},y={d},w={d},h={d},X={d},Y={d},z={d},C=1,q=2\x1b\\", .{
        @backingInt(id), placement, rect.x, rect.y, rect.width, rect.height, offset.x, offset.y, offset.z,
    });
}

/// Where `place` puts an image relative to the cursor's cell. kitty
/// requires `x` and `y` to be smaller than the cell.
pub const Offset = struct {
    x: u32,
    y: u32,
    z: i32,
};

/// Removes every placement of image `id` but keeps the image.
pub fn unplaceAll(out: *Writer, id: ImageId) Writer.Error!void {
    try out.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{@backingInt(id)});
}

/// Removes placement `placement` of image `id` but keeps the image for
/// later use.
pub fn unplace(out: *Writer, id: ImageId, placement: u32) Writer.Error!void {
    assert(placement > 0);
    try out.print("\x1b_Ga=d,d=i,i={d},p={d},q=2\x1b\\", .{ @backingInt(id), placement });
}

/// Deletes image `id` and its placements, freeing the terminal's copy.
pub fn delete(out: *Writer, id: ImageId) Writer.Error!void {
    try out.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{@backingInt(id)});
}

/// Reads one reply, "ESC _G i=<id>;OK ESC \" on success. Each read times out
/// on its own (see `Tty.read`).
fn readReply(tty: Tty) Error!bool {
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    while (len < buffer.len) {
        const bytes = try tty.read(buffer[len..]);
        if (bytes.len == 0) return error.NoReply;
        len += bytes.len;
        const reply = buffer[0..len];
        if (std.mem.indexOf(u8, reply, "\x1b\\") != null) {
            return std.mem.indexOf(u8, reply, ";OK") != null;
        }
    }
    return false;
}

// shm_open is variadic in Darwin's libc, and std.c declares it with a fixed
// arity. On arm64, variadic arguments go on the stack, so the fixed-arity
// prototype would pass a garbage mode.
extern "c" fn shm_open(name: [*:0]const u8, flags: c_int, ...) c_int;

const testing = std.testing;

test "an upload maps the object, sends its name, and cancel removes it" {
    var name_buffer: [64]u8 = undefined;
    // An id no other test or run of this process uses.
    const id: ImageId = @fromBackingInt(0xffff_fff0);
    const name = Medium.file.objectName(id, &name_buffer);

    var cancelled: Upload = try .begin(.file, id, 2, 1, .rgba);
    try testing.expectEqual(8, cancelled.pixels.len);
    try testing.expectEqual(0, c.access(name, 0));
    cancelled.cancel();
    try testing.expect(c.access(name, 0) != 0);
    cancelled.cancel(); // A second cancel does nothing.

    var upload: Upload = try .begin(.file, id, 1, 1, .rgb);
    @memcpy(upload.pixels, &[_]u8{ 1, 2, 3 });
    var buffer: [256]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try upload.send(&out, .quiet);
    upload.cancel(); // After `send`, as an `errdefer` would: does nothing.
    // The terminal deletes the object once it has read it; here nobody did.
    defer Medium.file.remove(id);
    try testing.expectEqual(0, c.access(name, 0));
    try testing.expect(std.mem.startsWith(u8, out.buffered(), "\x1b_Ga=t,i=4294967280,f=24,s=1,v=1,t=t,q=2;"));
}
