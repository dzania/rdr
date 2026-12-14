//! The file behind the document: a descriptor for fingerprinting it, its
//! absolute path, and a watch that tells the viewer when to reload.
//!
//! pdflatex rewrites its PDF in place, so the descriptor sees the new bytes
//! and its vnode events say they changed. Editors and tools may instead
//! write a new file and rename it over the old one. The descriptor then
//! still holds the old file, so the directory is watched too: a new inode
//! at the path means the file was replaced, and `reopen` follows it.
const Source = @This();

const std = @import("std");
const assert = std.debug.assert;
const c = std.c;
const posix = std.posix;

/// Read-only, open for the whole session: the fingerprint is then of the
/// file on screen, even after it is renamed. `reopen` replaces it.
fd: posix.fd_t,
/// Absolute, so the same file always gives the same path.
path: [:0]const u8,
/// The directory holding `path`, open only for its events.
dir_fd: posix.fd_t,
/// Holds the vnode watches on `fd` and `dir_fd`. Readable while a change
/// is pending, so the terminal's kqueue can wait on it.
kq: posix.fd_t,

pub const OpenError = error{OpenFailed};

pub const Change = enum {
    none,
    /// The file's bytes or attributes changed in place.
    modified,
    /// Another file now has the path. Follow it with `reopen`.
    replaced,
};

/// Whether the file holds a whole document, as far as its bytes tell.
pub const Completeness = enum {
    /// A PDF ending in `%%EOF`, which a writer puts last.
    complete,
    /// A PDF still being written, or an empty file, as a writer leaves it
    /// right after truncating it.
    incomplete,
    /// Not a PDF, so the bytes do not say.
    unknown,
};

const file_events = c.NOTE.WRITE | c.NOTE.EXTEND | c.NOTE.ATTRIB | c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE;
/// A directory's WRITE event fires when an entry is added, removed, or
/// renamed, not when a file in it is written.
const dir_events = c.NOTE.WRITE;

const Tag = enum(usize) { file = 1, dir = 2 };

/// `path` must be absolute and outlive the source.
pub fn open(path: [:0]const u8) OpenError!Source {
    assert(std.fs.path.isAbsolute(path));
    const fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    errdefer _ = c.close(fd);

    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = std.fs.path.dirname(path) orelse "/";
    const dir_z = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{dir_path}, 0) catch return error.OpenFailed;
    const dir_fd = c.open(dir_z, .{ .ACCMODE = .RDONLY, .EVTONLY = true, .CLOEXEC = true });
    if (dir_fd < 0) return error.OpenFailed;
    errdefer _ = c.close(dir_fd);

    const kq = c.kqueue();
    if (kq < 0) return error.OpenFailed;
    errdefer _ = c.close(kq);
    var source: Source = .{ .fd = fd, .path = path, .dir_fd = dir_fd, .kq = kq };
    try source.watch(dir_fd, .dir, dir_events);
    try source.watch(fd, .file, file_events);
    return source;
}

pub fn close(self: *Source) void {
    // Read-only and event-only descriptors: closing cannot lose data.
    _ = c.close(self.kq);
    _ = c.close(self.dir_fd);
    _ = c.close(self.fd);
    self.* = undefined;
}

/// Drains the pending events and says what they mean for the path. A file
/// deleted and not yet replaced is `none`: the directory reports it again
/// when a file appears there.
pub fn poll(self: *Source) Change {
    var events: [8]c.Kevent = undefined;
    const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
    var file_changed = false;
    var file_gone = false;
    while (true) {
        const count = c.kevent(self.kq, &events, 0, &events, events.len, &zero);
        // Fails only for a bad descriptor or a signal: either way there is
        // nothing more to read now, and a later event tries again.
        if (count <= 0) break;
        for (events[0..@intCast(count)]) |event| {
            if (event.udata != @backingInt(Tag.file)) continue;
            file_changed = true;
            if (event.fflags & (c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE) != 0) file_gone = true;
        }
        if (count < events.len) break;
    }
    if (self.replaced()) return .replaced;
    // Moved or deleted, with nothing new at the path yet.
    if (file_gone) return .none;
    return if (file_changed) .modified else .none;
}

/// Opens the file now at the path in place of the one held, and watches it.
pub fn reopen(self: *Source) OpenError!void {
    const fd = c.open(self.path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    errdefer _ = c.close(fd);
    try self.watch(fd, .file, file_events);
    // Closing the old descriptor also removes its watch.
    _ = c.close(self.fd);
    self.fd = fd;
}

/// Reads the first and last bytes, two syscalls, so it is cheap enough to
/// ask on every event while a PDF is being written.
pub fn completeness(self: *const Source) Completeness {
    const magic = "%PDF-";
    var head: [magic.len]u8 = undefined;
    const head_len = readAt(self.fd, &head, 0);
    if (head_len == 0) return .incomplete;
    if (!std.mem.startsWith(u8, magic, head[0..head_len])) return .unknown;
    if (head_len < magic.len) return .incomplete;
    var stat: c.Stat = undefined;
    if (c.fstat(self.fd, &stat) != 0) return .incomplete;
    var tail_buffer: [32]u8 = undefined;
    const size: u64 = @intCast(stat.size);
    const tail_len = @min(tail_buffer.len, size);
    const tail = tail_buffer[0..tail_len];
    if (readAt(self.fd, tail, size - tail_len) != tail_len) return .incomplete;
    const trimmed = std.mem.trimEnd(u8, tail, " \t\r\n\x00");
    return if (std.mem.endsWith(u8, trimmed, "%%EOF")) .complete else .incomplete;
}

/// True if the path now names another file than the one held. False if
/// nothing is at the path.
fn replaced(self: *const Source) bool {
    var held: c.Stat = undefined;
    var current: c.Stat = undefined;
    if (c.fstat(self.fd, &held) != 0) return false;
    if (c.stat(self.path, &current) != 0) return false;
    return held.ino != current.ino or held.dev != current.dev;
}

fn watch(self: *Source, fd: posix.fd_t, tag: Tag, fflags: u32) OpenError!void {
    var change: [1]c.Kevent = .{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = fflags,
        .data = 0,
        .udata = @backingInt(tag),
    }};
    if (c.kevent(self.kq, &change, 1, &change, 0, null) < 0) return error.OpenFailed;
}

/// Bytes read at `offset`, or 0 on failure.
fn readAt(fd: posix.fd_t, buffer: []u8, offset: u64) usize {
    while (true) {
        const result = c.pread(fd, buffer.ptr, buffer.len, @intCast(offset));
        if (result >= 0) return @intCast(result);
        if (c.errno(result) != .INTR) return 0;
    }
}

const testing = std.testing;

/// A scratch directory for one test, removed with its files by `deinit`.
const TestDir = struct {
    buffer: [128]u8 = undefined,
    path: [:0]const u8 = undefined,

    fn init(self: *TestDir, name: []const u8) !void {
        self.path = try std.fmt.bufPrintSentinel(&self.buffer, "/tmp/rdr-test-{d}-{s}", .{ c.getpid(), name }, 0);
        if (c.mkdir(self.path, 0o700) != 0) return error.MkdirFailed;
    }

    fn file(self: *const TestDir, buffer: []u8, name: []const u8) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ self.path, name }, 0);
    }

    fn deinit(self: *TestDir) void {
        for ([_][]const u8{ "doc.pdf", "new.pdf" }) |name| {
            var buffer: [160]u8 = undefined;
            const path = self.file(&buffer, name) catch continue;
            _ = c.unlink(path);
        }
        _ = c.rmdir(self.path);
    }
};

fn writeFile(path: [:0]const u8, bytes: []const u8, truncate: bool) !void {
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = truncate, .APPEND = !truncate }, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    if (bytes.len > 0) try testing.expectEqual(bytes.len, @as(usize, @intCast(c.write(fd, bytes.ptr, bytes.len))));
}

/// The pending events, after waiting up to a second for the first. kqueue
/// delivers vnode events at once, so the wait only guards a slow machine.
fn waitAndPoll(source: *Source) !Change {
    const outer = c.kqueue();
    try testing.expect(outer >= 0);
    defer _ = c.close(outer);
    // Waited on through another kqueue, as `Tty.wait` does.
    var changes: [1]c.Kevent = .{.{ .ident = @intCast(source.kq), .filter = c.EVFILT.READ, .flags = c.EV.ADD, .fflags = 0, .data = 0, .udata = 0 }};
    const timeout: c.timespec = .{ .sec = 1, .nsec = 0 };
    const count = c.kevent(outer, &changes, 1, &changes, 1, &timeout);
    try testing.expect(count >= 0);
    return source.poll();
}

test "a write in place is a modification, a rename over the path a replacement" {
    var dir: TestDir = .{};
    try dir.init("source");
    defer dir.deinit();
    var path_buffer: [160]u8 = undefined;
    const path = try dir.file(&path_buffer, "doc.pdf");
    try writeFile(path, "%PDF-1.4\n", true);

    var source = try open(path);
    defer source.close();
    try testing.expectEqual(Change.none, source.poll());

    try writeFile(path, "more\n", false);
    try testing.expectEqual(Change.modified, try waitAndPoll(&source));
    try testing.expectEqual(Change.none, source.poll());

    var new_buffer: [160]u8 = undefined;
    const new_path = try dir.file(&new_buffer, "new.pdf");
    try writeFile(new_path, "%PDF-1.4\nnew\n%%EOF\n", true);
    try testing.expectEqual(0, c.rename(new_path, path));
    try testing.expectEqual(Change.replaced, try waitAndPoll(&source));
    // Still the old file until `reopen`.
    try testing.expectEqual(Completeness.incomplete, source.completeness());
    try source.reopen();
    try testing.expectEqual(Completeness.complete, source.completeness());
    try testing.expectEqual(Change.none, source.poll());

    // The new file is watched.
    try writeFile(path, "x", false);
    try testing.expectEqual(Change.modified, try waitAndPoll(&source));
}

test "a deleted file is no change until another takes its path" {
    var dir: TestDir = .{};
    try dir.init("delete");
    defer dir.deinit();
    var path_buffer: [160]u8 = undefined;
    const path = try dir.file(&path_buffer, "doc.pdf");
    try writeFile(path, "a", true);
    var source = try open(path);
    defer source.close();

    try testing.expectEqual(0, c.unlink(path));
    try testing.expectEqual(Change.none, try waitAndPoll(&source));
    try writeFile(path, "b", true);
    try testing.expectEqual(Change.replaced, try waitAndPoll(&source));
}

test completeness {
    var dir: TestDir = .{};
    try dir.init("complete");
    defer dir.deinit();
    var path_buffer: [160]u8 = undefined;
    const path = try dir.file(&path_buffer, "doc.pdf");

    try writeFile(path, "", true);
    var source = try open(path);
    defer source.close();
    // An empty file, as right after a writer truncates it, and the start
    // of a PDF header.
    try testing.expectEqual(Completeness.incomplete, source.completeness());
    try writeFile(path, "%PD", true);
    try testing.expectEqual(Completeness.incomplete, source.completeness());
    try writeFile(path, "%PDF-1.7\n1 0 obj", true);
    try testing.expectEqual(Completeness.incomplete, source.completeness());
    try writeFile(path, "\nstartxref\n42\n%%EOF\r\n", false);
    try testing.expectEqual(Completeness.complete, source.completeness());
    try writeFile(path, "# Notes\n%%EOF\n", true);
    try testing.expectEqual(Completeness.unknown, source.completeness());
}
