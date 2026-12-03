//! Bookmarks on disk: one SQLite database shared by every rdr process.
//!
//! A document is known by its fingerprint, the hash of its bytes, so its
//! bookmarks survive a rename, a move, or a copy. zathura keys bookmarks by
//! path, which loses them on a rename but keeps them when a file is rebuilt
//! in place, as a LaTeX paper is on every compile. The path is kept too, as
//! a fallback for that case: a fingerprint rdr has not seen, at a path it
//! has, is taken as a new revision of the document last opened there.
const Store = @This();

const std = @import("std");
const assert = std.debug.assert;
const Bookmarks = @import("Bookmarks.zig");
const fingerprint = @import("fingerprint.zig");
const sqlite = @import("sqlite.zig");

const Fingerprint = fingerprint.Fingerprint;

db: sqlite.Db,
/// SQLite's reason for the last failure, copied before a rollback can
/// replace it.
message_buffer: [message_len_max]u8 = undefined,
message_len: usize = 0,

const message_len_max = 160;

pub const Error = sqlite.Error || error{SchemaTooNew};

/// A row of `documents`.
pub const DocumentId = enum(i64) { _ };

pub const file_name = "rdr.sqlite3";

/// Bumped by every change to `schema`, with a migration in `setUp`.
const schema_version = 1;

const schema = std.fmt.comptimePrint(
    \\CREATE TABLE documents (
    \\    id INTEGER PRIMARY KEY,
    \\    fingerprint BLOB NOT NULL UNIQUE CHECK (length(fingerprint) = {[fingerprint_len]d}),
    \\    -- Where the document was last opened. Unique, so a path leads to
    \\    -- at most one document.
    \\    path TEXT UNIQUE
    \\);
    \\CREATE TABLE bookmarks (
    \\    document_id INTEGER NOT NULL REFERENCES documents (id) ON DELETE CASCADE,
    \\    name TEXT NOT NULL CHECK (length(CAST(name AS BLOB)) BETWEEN 1 AND {[name_len_max]d}),
    \\    page INTEGER NOT NULL CHECK (page BETWEEN 0 AND {[page_max]d}),
    \\    -- Points from the top of the page.
    \\    y REAL NOT NULL CHECK (y >= 0),
    \\    created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
    \\    PRIMARY KEY (document_id, name)
    \\) WITHOUT ROWID;
    \\PRAGMA user_version = {[version]d};
, .{
    .fingerprint_len = @sizeOf(Fingerprint),
    .name_len_max = Bookmarks.name_len_max,
    .page_max = std.math.maxInt(u32),
    .version = schema_version,
});

/// Opens the database at `path`, creating it and its tables if needed. On
/// failure, the reason is left in `message` as a NUL-terminated string.
pub fn open(path: [:0]const u8, message: []u8) Error!Store {
    const db: sqlite.Db = try .open(path, message);
    var store: Store = .{ .db = db };
    store.setUp() catch |err| {
        copyZ(message, store.errorMessage());
        db.close();
        return err;
    };
    return store;
}

pub fn close(self: *Store) void {
    self.db.close();
    self.* = undefined;
}

/// The reason for the last failure.
pub fn errorMessage(self: *const Store) []const u8 {
    return self.message_buffer[0..self.message_len];
}

fn setUp(self: *Store) Error!void {
    self.db.exec("PRAGMA foreign_keys = ON") catch |err| return self.fail(err);
    // Read outside a transaction first, so the common case takes no lock.
    if (try self.userVersion() == schema_version) return;
    try self.begin();
    // Another rdr may have created the tables since the first read.
    const version = self.userVersion() catch |err| return self.abort(err);
    switch (version) {
        0 => self.db.exec(schema) catch |err| return self.abort(err),
        schema_version => {},
        else => {
            self.keepMessage("the bookmark database is from a newer rdr");
            self.rollback();
            return error.SchemaTooNew;
        },
    }
    try self.commit();
}

fn userVersion(self: *Store) Error!i64 {
    const stmt = self.db.prepare("PRAGMA user_version") catch |err| return self.fail(err);
    defer stmt.deinit();
    const found = stmt.step() catch |err| return self.fail(err);
    assert(found); // The pragma always returns one row.
    return stmt.columnInt(0);
}

/// The document with `print`, or else the one last opened at `path`, or
/// else a new one. Records that it is now at `path` and has `print`.
/// `path` should be absolute, so the same file always gives the same path.
pub fn resolve(self: *Store, print: *const Fingerprint, path: []const u8) Error!DocumentId {
    assert(path.len > 0);
    try self.begin();
    const id = self.resolveLocked(print, path) catch |err| return self.abort(err);
    try self.commit();
    return id;
}

fn resolveLocked(self: *Store, print: *const Fingerprint, path: []const u8) sqlite.Error!DocumentId {
    if (try self.findByFingerprint(print)) |id| {
        // Renamed, moved, or a copy: the path follows the bytes.
        try self.run("UPDATE documents SET path = NULL WHERE path = ?2 AND id <> ?1", id, path);
        try self.run("UPDATE documents SET path = ?2 WHERE id = ?1", id, path);
        return id;
    }
    if (try self.findByPath(path)) |id| {
        // Changed in place: the bytes follow the path.
        const stmt = try self.db.prepare("UPDATE documents SET fingerprint = ?2 WHERE id = ?1");
        defer stmt.deinit();
        try stmt.bindInt(1, @backingInt(id));
        try stmt.bindBlob(2, print);
        assert(!try stmt.step());
        return id;
    }
    const stmt = try self.db.prepare("INSERT INTO documents (fingerprint, path) VALUES (?1, ?2)");
    defer stmt.deinit();
    try stmt.bindBlob(1, print);
    try stmt.bindText(2, path);
    assert(!try stmt.step());
    return @fromBackingInt(@intCast(self.db.lastInsertRowid()));
}

fn findByFingerprint(self: *Store, print: *const Fingerprint) sqlite.Error!?DocumentId {
    const stmt = try self.db.prepare("SELECT id FROM documents WHERE fingerprint = ?1");
    defer stmt.deinit();
    try stmt.bindBlob(1, print);
    if (!try stmt.step()) return null;
    return @fromBackingInt(@intCast(stmt.columnInt(0)));
}

fn findByPath(self: *Store, path: []const u8) sqlite.Error!?DocumentId {
    const stmt = try self.db.prepare("SELECT id FROM documents WHERE path = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, path);
    if (!try stmt.step()) return null;
    return @fromBackingInt(@intCast(stmt.columnInt(0)));
}

/// Runs `sql` with a document id as parameter 1 and text as parameter 2.
fn run(self: *Store, sql: [:0]const u8, id: DocumentId, text: []const u8) sqlite.Error!void {
    const stmt = try self.db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt(1, @backingInt(id));
    try stmt.bindText(2, text);
    assert(!try stmt.step());
}

/// Replaces `out` with the document's bookmarks, at most
/// `Bookmarks.capacity` of them. Rows rdr could not have written, such as
/// a name with control characters, are skipped.
pub fn load(self: *Store, document: DocumentId, out: *Bookmarks) Error!void {
    out.* = .{};
    const sql = std.fmt.comptimePrint(
        "SELECT name, page, y FROM bookmarks WHERE document_id = ?1 ORDER BY page, y, name LIMIT {d}",
        .{Bookmarks.capacity},
    );
    const stmt = self.db.prepare(sql) catch |err| return self.fail(err);
    defer stmt.deinit();
    stmt.bindInt(1, @backingInt(document)) catch |err| return self.fail(err);
    while (stmt.step() catch |err| return self.fail(err)) {
        const name = stmt.columnText(0);
        const page = stmt.columnInt(1);
        const y = stmt.columnDouble(2);
        Bookmarks.validateName(name) catch continue;
        if (page < 0 or page > std.math.maxInt(u32)) continue;
        if (!(y >= 0 and y <= std.math.floatMax(f32))) continue; // Also drops NaN.
        // Fewer than `capacity` rows and the names are unique.
        out.put(.init(name, @intCast(page), @floatCast(y))) catch unreachable;
    }
}

/// Saves `bookmark`, replacing any of the same name in the document.
pub fn put(self: *Store, document: DocumentId, bookmark: *const Bookmarks.Bookmark) Error!void {
    self.putUnchecked(document, bookmark) catch |err| return self.fail(err);
}

fn putUnchecked(self: *Store, document: DocumentId, bookmark: *const Bookmarks.Bookmark) sqlite.Error!void {
    const stmt = try self.db.prepare(
        \\INSERT INTO bookmarks (document_id, name, page, y) VALUES (?1, ?2, ?3, ?4)
        \\ON CONFLICT (document_id, name) DO UPDATE SET page = excluded.page, y = excluded.y
    );
    defer stmt.deinit();
    try stmt.bindInt(1, @backingInt(document));
    try stmt.bindText(2, bookmark.name());
    try stmt.bindInt(3, bookmark.page);
    try stmt.bindDouble(4, bookmark.y);
    assert(!try stmt.step());
}

/// Deletes the document's bookmark called `name`. False if there was none.
pub fn delete(self: *Store, document: DocumentId, name: []const u8) Error!bool {
    return self.deleteUnchecked(document, name) catch |err| return self.fail(err);
}

fn deleteUnchecked(self: *Store, document: DocumentId, name: []const u8) sqlite.Error!bool {
    const stmt = try self.db.prepare("DELETE FROM bookmarks WHERE document_id = ?1 AND name = ?2");
    defer stmt.deinit();
    try stmt.bindInt(1, @backingInt(document));
    try stmt.bindText(2, name);
    assert(!try stmt.step());
    return self.db.changes() > 0;
}

/// Takes the write lock now, so a transaction that reads before it writes
/// cannot fail halfway with SQLITE_BUSY.
fn begin(self: *Store) Error!void {
    self.db.exec("BEGIN IMMEDIATE") catch |err| return self.fail(err);
}

fn commit(self: *Store) Error!void {
    self.db.exec("COMMIT") catch |err| return self.abort(err);
}

/// Records the failure, then rolls back the open transaction.
fn abort(self: *Store, err: Error) Error {
    const result = self.fail(err);
    self.rollback();
    return result;
}

fn rollback(self: *Store) void {
    // Best effort: SQLite rolls back by itself after most failures inside a
    // transaction, and then ROLLBACK fails with "no transaction is active".
    self.db.exec("ROLLBACK") catch {};
}

/// Copies SQLite's reason for `err`, so a later call cannot replace it.
fn fail(self: *Store, err: Error) Error {
    self.keepMessage(self.db.errorMessage());
    return err;
}

fn keepMessage(self: *Store, text: []const u8) void {
    self.message_len = @min(text.len, self.message_buffer.len);
    @memcpy(self.message_buffer[0..self.message_len], text[0..self.message_len]);
}

fn copyZ(buffer: []u8, text: []const u8) void {
    assert(buffer.len > 0);
    const len = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..len], text[0..len]);
    buffer[len] = 0;
}

pub const PathError = error{ NoHome, PathTooLong, CreateDirFailed };

/// `$XDG_DATA_HOME/rdr/rdr.sqlite3`, or `$HOME/.local/share/rdr/rdr.sqlite3`
/// when XDG_DATA_HOME is unset or relative, as the XDG spec says. Creates
/// the directories that are missing.
pub fn defaultPath(buffer: []u8) PathError![:0]const u8 {
    const xdg = if (std.c.getenv("XDG_DATA_HOME")) |value| std.mem.span(value) else null;
    const home = if (std.c.getenv("HOME")) |value| std.mem.span(value) else null;
    const dir = try dataDir(buffer, xdg, home);
    try makeDirs(dir);
    const file = std.mem.printSentinel(buffer[dir.len..], "/" ++ file_name, .{}, 0) catch return error.PathTooLong;
    return buffer[0 .. dir.len + file.len :0];
}

/// Writes rdr's data directory to `buffer`, NUL-terminated.
fn dataDir(buffer: []u8, xdg: ?[]const u8, home: ?[]const u8) PathError![:0]u8 {
    if (xdg) |base| {
        if (std.fs.path.isAbsolute(base)) {
            return std.mem.printSentinel(buffer, "{s}/rdr", .{base}, 0) catch error.PathTooLong;
        }
    }
    const base = home orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(base)) return error.NoHome;
    return std.mem.printSentinel(buffer, "{s}/.local/share/rdr", .{base}, 0) catch error.PathTooLong;
}

/// Creates `path` and its missing parents, private to the user.
fn makeDirs(path: [:0]u8) PathError!void {
    assert(std.fs.path.isAbsolute(path));
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end < path.len and path[end] != '/') continue;
        const saved = path[end];
        path[end] = 0;
        defer path[end] = saved;
        const result = std.c.mkdir(path[0..end :0], 0o700);
        if (result != 0 and std.c.errno(result) != .EXIST) return error.CreateDirFailed;
    }
}

const testing = std.testing;

fn testStore() !Store {
    var message: [128]u8 = undefined;
    return open(":memory:", &message);
}

fn testPrint(byte: u8) Fingerprint {
    return @splat(byte);
}

test "a renamed file keeps its document" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/papers/a.pdf");
    try testing.expectEqual(a, try store.resolve(&testPrint(1), "/papers/a.pdf"));
    try testing.expectEqual(a, try store.resolve(&testPrint(1), "/archive/renamed.pdf"));
    // The old path now belongs to nobody: new bytes there are a new document.
    const b = try store.resolve(&testPrint(2), "/papers/a.pdf");
    try testing.expect(a != b);
}

test "a file changed in place keeps its document" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/papers/a.pdf");
    try testing.expectEqual(a, try store.resolve(&testPrint(2), "/papers/a.pdf"));
    // The new bytes are the document now, wherever they go.
    try testing.expectEqual(a, try store.resolve(&testPrint(2), "/elsewhere.pdf"));
    // And the old bytes, opened again, are a document of their own.
    try testing.expect(a != try store.resolve(&testPrint(1), "/old-copy.pdf"));
}

test "copies share a document and the path follows the last one opened" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/one.pdf");
    try testing.expectEqual(a, try store.resolve(&testPrint(1), "/two.pdf"));
    try testing.expectEqual(a, try store.resolve(&testPrint(1), "/one.pdf"));
    // "/two.pdf" was given up, so changed bytes there start a new document.
    try testing.expect(a != try store.resolve(&testPrint(3), "/two.pdf"));
}

test "bookmarks round trip and stay with their document" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/a.pdf");
    const b = try store.resolve(&testPrint(2), "/b.pdf");
    try store.put(a, &.init("intro", 0, 72.5));
    try store.put(a, &.init("results", 11, 300));
    try store.put(b, &.init("intro", 4, 0));

    var bookmarks: Bookmarks = .{};
    try store.load(a, &bookmarks);
    try testing.expectEqual(2, bookmarks.len);
    try testing.expectEqualStrings("intro", bookmarks.slice()[0].name());
    try testing.expectEqual(72.5, bookmarks.slice()[0].y);
    try testing.expectEqual(11, bookmarks.slice()[1].page);

    // Putting an existing name moves it.
    try store.put(a, &.init("intro", 20, 0));
    try store.load(a, &bookmarks);
    try testing.expectEqualStrings("intro", bookmarks.slice()[1].name());
    try testing.expectEqual(20, bookmarks.slice()[1].page);

    try testing.expect(try store.delete(a, "intro"));
    try testing.expect(!try store.delete(a, "intro"));
    try store.load(a, &bookmarks);
    try testing.expectEqual(1, bookmarks.len);
    try store.load(b, &bookmarks);
    try testing.expectEqual(4, bookmarks.slice()[0].page);
}

test "load skips rows rdr could not have written" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/a.pdf");
    try store.db.exec(
        \\INSERT INTO bookmarks (document_id, name, page, y) VALUES
        \\    (1, 'ok', 1, 0), (1, 'bad' || char(27), 1, 0), (1, 'huge', 1, 1e300), (1, 'inf', 1, 9e999)
    );
    var bookmarks: Bookmarks = .{};
    try store.load(a, &bookmarks);
    try testing.expectEqual(1, bookmarks.len);
    try testing.expectEqualStrings("ok", bookmarks.slice()[0].name());
}

test "the schema rejects what rdr never writes" {
    var store = try testStore();
    defer store.close();
    const a = try store.resolve(&testPrint(1), "/a.pdf");
    try testing.expectError(error.SqliteFailed, store.db.exec("INSERT INTO bookmarks (document_id, name, page, y) VALUES (1, '', 0, 0)"));
    try testing.expectError(error.SqliteFailed, store.db.exec("INSERT INTO bookmarks (document_id, name, page, y) VALUES (1, 'x', -1, 0)"));
    try testing.expectError(error.SqliteFailed, store.db.exec("INSERT INTO bookmarks (document_id, name, page, y) VALUES (1, 'x', 0, -1)"));
    try testing.expectError(error.SqliteFailed, store.db.exec("INSERT INTO bookmarks (document_id, name, page, y) VALUES (99, 'x', 0, 0)"));
    try testing.expectError(error.SqliteFailed, store.db.exec("INSERT INTO documents (fingerprint, path) VALUES (x'00', '/x')"));
    // Deleting a document deletes its bookmarks.
    try store.put(a, &.init("x", 0, 0));
    try store.db.exec("DELETE FROM documents");
    var bookmarks: Bookmarks = .{};
    try store.load(a, &bookmarks);
    try testing.expectEqual(0, bookmarks.len);
}

test "a database from a newer rdr is refused" {
    var message: [128]u8 = undefined;
    const db: sqlite.Db = try .open(":memory:", &message);
    defer db.close();
    try db.exec("PRAGMA user_version = 99");
    var store: Store = .{ .db = db };
    try testing.expectError(error.SchemaTooNew, store.setUp());
    try testing.expectEqualStrings("the bookmark database is from a newer rdr", store.errorMessage());
}

test "setUp is idempotent" {
    var store = try testStore();
    defer store.close();
    try store.setUp();
    try testing.expectEqual(schema_version, try store.userVersion());
}

test "a failure keeps SQLite's reason past the rollback" {
    var store = try testStore();
    defer store.close();
    try store.db.exec("DROP TABLE bookmarks");
    try testing.expectError(error.SqliteFailed, store.put(@fromBackingInt(@intCast(1)), &.init("x", 0, 0)));
    try testing.expectEqualStrings("no such table: bookmarks", store.errorMessage());
}

test dataDir {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("/x/rdr", try dataDir(&buffer, "/x", "/home/u"));
    try testing.expectEqualStrings("/home/u/.local/share/rdr", try dataDir(&buffer, null, "/home/u"));
    // A relative XDG_DATA_HOME is ignored.
    try testing.expectEqualStrings("/home/u/.local/share/rdr", try dataDir(&buffer, "rel", "/home/u"));
    try testing.expectError(error.NoHome, dataDir(&buffer, null, null));
    try testing.expectError(error.NoHome, dataDir(&buffer, null, "rel"));
    var small: [8]u8 = undefined;
    try testing.expectError(error.PathTooLong, dataDir(&small, "/long/enough", null));
}

test makeDirs {
    var buffer: [128]u8 = undefined;
    const root = try std.mem.printSentinel(&buffer, "/tmp/rdr-test-{d}", .{std.c.getpid()}, 0);
    const root_len = root.len;
    var nested = try std.mem.printSentinel(&buffer, "/tmp/rdr-test-{d}/a/b", .{std.c.getpid()}, 0);
    try makeDirs(nested);
    // Existing directories are fine.
    try makeDirs(nested);
    // Removed deepest first; every rmdir must succeed, or a directory is missing.
    while (true) {
        try testing.expectEqual(0, std.c.rmdir(nested));
        const slash = std.mem.lastIndexOfScalar(u8, nested, '/').?;
        if (slash < root_len) break;
        nested[slash] = 0;
        nested = nested[0..slash :0];
    }
}
