//! A thin wrapper over the SQLite C API: one connection and prepared
//! statements. Failures become `error.SqliteFailed`; `Db.errorMessage` then
//! holds SQLite's reason until the next call on the connection.
const std = @import("std");
const assert = std.debug.assert;
const c = @import("sqlite3");

pub const Error = error{SqliteFailed};

/// How long a write waits for another rdr holding the database lock.
const busy_timeout_ms = 2000;

pub const Db = struct {
    handle: *c.sqlite3,

    /// Opens or creates the database at `path`, or an in-memory one for
    /// ":memory:". On failure, SQLite's reason is left in `message` as a
    /// NUL-terminated string.
    pub fn open(path: [:0]const u8, message: []u8) Error!Db {
        assert(message.len > 0);
        var handle: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE;
        const status = c.sqlite3_open_v2(path.ptr, &handle, flags, null);
        // A handle comes back even on failure, unless SQLite ran out of
        // memory, and must be closed either way.
        const db: Db = .{ .handle = handle orelse {
            copyMessage(message, "out of memory");
            return error.SqliteFailed;
        } };
        if (status != c.SQLITE_OK) {
            copyMessage(message, db.errorMessage());
            db.close();
            return error.SqliteFailed;
        }
        _ = c.sqlite3_busy_timeout(db.handle, busy_timeout_ms); // Cannot fail.
        return db;
    }

    pub fn close(self: Db) void {
        // Every statement is finalized by its owner, so this succeeds.
        const status = c.sqlite3_close(self.handle);
        assert(status == c.SQLITE_OK);
    }

    /// SQLite's reason for the last failure on this connection.
    pub fn errorMessage(self: Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// Runs one or more statements that take no parameters and return no
    /// rows.
    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        if (c.sqlite3_exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK) return error.SqliteFailed;
    }

    /// Compiles one statement. Release with `Stmt.deinit`.
    pub fn prepare(self: Db, sql: [:0]const u8) Error!Stmt {
        var handle: ?*c.sqlite3_stmt = null;
        const status = c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len + 1), &handle, null);
        if (status != c.SQLITE_OK) return error.SqliteFailed;
        // Null only for SQL holding no statement, which callers never pass.
        return .{ .handle = handle orelse unreachable };
    }

    /// The rowid of the last row inserted on this connection.
    pub fn lastInsertRowid(self: Db) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }

    /// Rows changed by the last INSERT, UPDATE, or DELETE.
    pub fn changes(self: Db) i64 {
        return c.sqlite3_changes64(self.handle);
    }
};

/// A prepared statement. Parameter and column indexes follow SQLite:
/// parameters count from 1, columns from 0.
pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: Stmt) void {
        // Returns the last step's error, which `step` already reported.
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn bindInt(self: Stmt, index: c_int, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(self.handle, index, value));
    }

    pub fn bindDouble(self: Stmt, index: c_int, value: f64) Error!void {
        try check(c.sqlite3_bind_double(self.handle, index, value));
    }

    /// `text` is not copied, so it must outlive the statement's last step.
    pub fn bindText(self: Stmt, index: c_int, text: []const u8) Error!void {
        assert(text.len <= std.math.maxInt(c_int));
        // A null destructor is SQLITE_STATIC: SQLite keeps the pointer.
        try check(c.sqlite3_bind_text(self.handle, index, text.ptr, @intCast(text.len), null));
    }

    /// `bytes` is not copied, as for `bindText`.
    pub fn bindBlob(self: Stmt, index: c_int, bytes: []const u8) Error!void {
        assert(bytes.len <= std.math.maxInt(c_int));
        try check(c.sqlite3_bind_blob(self.handle, index, bytes.ptr, @intCast(bytes.len), null));
    }

    /// True when a row is ready to read, false when the statement is done.
    pub fn step(self: Stmt) Error!bool {
        return switch (c.sqlite3_step(self.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteFailed,
        };
    }

    pub fn columnInt(self: Stmt, index: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }

    pub fn columnDouble(self: Stmt, index: c_int) f64 {
        return c.sqlite3_column_double(self.handle, index);
    }

    /// Valid until the next `step` or `deinit`. Empty for NULL.
    pub fn columnText(self: Stmt, index: c_int) []const u8 {
        // Text first, then its length: the documented order, since asking
        // for text can convert the value.
        const text = c.sqlite3_column_text(self.handle, index) orelse return "";
        const len = c.sqlite3_column_bytes(self.handle, index);
        assert(len >= 0);
        return text[0..@intCast(len)];
    }
};

fn check(status: c_int) Error!void {
    if (status != c.SQLITE_OK) return error.SqliteFailed;
}

/// Copies `text` into `buffer` as a NUL-terminated string, cut short if it
/// does not fit.
pub fn copyMessage(buffer: []u8, text: []const u8) void {
    assert(buffer.len > 0);
    const len = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..len], text[0..len]);
    buffer[len] = 0;
}

const testing = std.testing;

test "statements bind and read back values" {
    var message: [128]u8 = undefined;
    const db: Db = try .open(":memory:", &message);
    defer db.close();
    try db.exec("CREATE TABLE t (i INTEGER, d REAL, s TEXT)");

    const insert = try db.prepare("INSERT INTO t VALUES (?1, ?2, ?3)");
    defer insert.deinit();
    try insert.bindInt(1, -7);
    try insert.bindDouble(2, 1.5);
    try insert.bindText(3, "caf\u{e9}");
    try testing.expect(!try insert.step());
    try testing.expectEqual(1, db.changes());

    const select = try db.prepare("SELECT i, d, s FROM t");
    defer select.deinit();
    try testing.expect(try select.step());
    try testing.expectEqual(-7, select.columnInt(0));
    try testing.expectEqual(1.5, select.columnDouble(1));
    try testing.expectEqualStrings("caf\u{e9}", select.columnText(2));
    try testing.expect(!try select.step());
}

test "failures keep SQLite's reason" {
    var message: [128]u8 = undefined;
    const db: Db = try .open(":memory:", &message);
    defer db.close();
    try testing.expectError(error.SqliteFailed, db.exec("SELECT * FROM missing"));
    try testing.expectEqualStrings("no such table: missing", db.errorMessage());
    try testing.expectError(error.SqliteFailed, db.prepare("NOT SQL"));
}

test "open reports why it failed" {
    var message: [128]u8 = undefined;
    try testing.expectError(error.SqliteFailed, Db.open("/nonexistent-rdr-dir/x.sqlite3", &message));
    try testing.expect(std.mem.sliceTo(&message, 0).len > 0);
}
