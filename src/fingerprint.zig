//! Identifies a document by its bytes, so its bookmarks follow it when the
//! file is renamed, moved, or copied.
//!
//! BLAKE3 of the whole file. Hashing every byte, rather than a sample, is
//! what keeps two revisions of a paper apart: PDFs that differ by one
//! incremental update share their first megabytes. BLAKE3 reads well over
//! 1 GB/s, so a typical PDF takes milliseconds, and rdr only hashes when a
//! bookmark command first needs it.
const std = @import("std");
const assert = std.debug.assert;
const Blake3 = std.crypto.hash.Blake3;
const c = std.c;
const posix = std.posix;

pub const Fingerprint = [Blake3.digest_length]u8;

pub const Error = error{ReadFailed};

/// Bytes read per call: large enough for BLAKE3's SIMD paths and few
/// syscalls, small enough for the stack.
const chunk_len = 64 * 1024;

/// Hashes the file open at `fd` from its first byte to its end, without
/// moving its offset.
pub fn ofFile(fd: posix.fd_t) Error!Fingerprint {
    const File = struct {
        fd: posix.fd_t,

        fn readAt(self: @This(), buffer: []u8, offset: u64) Error!usize {
            while (true) {
                const result = c.pread(self.fd, buffer.ptr, buffer.len, @intCast(offset));
                if (result >= 0) return @intCast(result);
                if (c.errno(result) == .INTR) continue;
                return error.ReadFailed;
            }
        }
    };
    return hash(File{ .fd = fd });
}

/// Hashes what `source.readAt` returns from offset 0 until it returns 0.
fn hash(source: anytype) Error!Fingerprint {
    var hasher: Blake3 = .init(.{});
    var buffer: [chunk_len]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const len = try source.readAt(&buffer, offset);
        if (len == 0) break;
        assert(len <= buffer.len);
        hasher.update(buffer[0..len]);
        offset += len;
    }
    var result: Fingerprint = undefined;
    hasher.final(&result);
    return result;
}

const testing = std.testing;

/// Serves `bytes` at most `step` bytes per read, like a file read in parts.
const Memory = struct {
    bytes: []const u8,
    step: usize,

    fn readAt(self: Memory, buffer: []u8, offset: u64) Error!usize {
        if (offset >= self.bytes.len) return 0;
        const rest = self.bytes[@intCast(offset)..];
        const len = @min(rest.len, buffer.len, self.step);
        @memcpy(buffer[0..len], rest[0..len]);
        return len;
    }
};

fn oneShot(bytes: []const u8) Fingerprint {
    var result: Fingerprint = undefined;
    Blake3.hash(bytes, &result, .{});
    return result;
}

test "reading in parts hashes like one call" {
    var bytes: [chunk_len * 2 + 17]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    try testing.expectEqual(oneShot(&bytes), try hash(Memory{ .bytes = &bytes, .step = chunk_len }));
    // Short reads, as a pipe or network file system may return.
    try testing.expectEqual(oneShot(&bytes), try hash(Memory{ .bytes = &bytes, .step = 1000 }));
    try testing.expectEqual(oneShot(""), try hash(Memory{ .bytes = "", .step = 1 }));
}

test "one changed byte changes the fingerprint" {
    const original: [4096]u8 = @splat('a');
    const before = try hash(Memory{ .bytes = &original, .step = original.len });
    var changed = original;
    changed[4000] = 'b';
    try testing.expect(!std.mem.eql(u8, &before, &try hash(Memory{ .bytes = &changed, .step = changed.len })));
    // An appended byte too, as an incremental PDF update does.
    try testing.expect(!std.mem.eql(u8, &before, &oneShot(&original ++ "x")));
}

test "a read error is reported" {
    try testing.expectError(error.ReadFailed, ofFile(-1));
}
