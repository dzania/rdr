//! Runs the viewer: applies commands to the viewport and keeps the terminal
//! showing the right crop of the right page image, the table of contents,
//! or the bookmark list.
const App = @This();

const std = @import("std");
const Bookmarks = @import("Bookmarks.zig");
const CommandLine = @import("CommandLine.zig");
const Document = @import("Document.zig");
const Index = @import("Index.zig");
const ListView = @import("ListView.zig");
const PageCache = @import("PageCache.zig");
const Store = @import("Store.zig");
const Tty = @import("Tty.zig");
const Viewport = @import("Viewport.zig");
const clipboard = @import("clipboard.zig");
const commands = @import("command.zig");
const fingerprint = @import("fingerprint.zig");
const highlight = @import("highlight.zig");
const input = @import("input.zig");
const kitty = @import("kitty.zig");
const program_resume = @import("program_resume.zig");
const assert = std.debug.assert;

tty: Tty,
out: *std.Io.Writer,
doc: Document,
/// Shown in the status line.
title: []const u8,
medium: kitty.Medium,
size: Tty.Size,
viewport: Viewport,
cache: PageCache = .{},
/// What `Tty.enter`'s mouse reports count.
mouse_units: Tty.MouseUnits,
/// The pages on screen, top to bottom, as the last `drawPages` placed
/// them. Empty while an overlay hides them.
shown: [Viewport.placements_max]Shown = undefined,
shown_len: usize = 0,
/// Page sizes, so a frame does not ask MuPDF for them again.
sizes: SizeCache = .{},
/// A frame was drawn since the neighbours of the pages on screen were last
/// rendered ahead of time.
prefetch_due: bool = false,
mode: Mode = .page,
/// Made on the first `Tab`, so a document whose outline is never opened
/// does not load it. Kept after closing, with its expanded entries.
index: ?Index = null,
/// Replaces the status line until the next command.
notice: ?Notice = null,
/// Backs a notice made by `say`.
notice_buffer: [notice_len_max]u8 = undefined,
/// The file shown, for bookmarks. Null if it could not be opened a second
/// time, which leaves bookmarks unavailable.
source: ?Source,
/// Opened by the first bookmark command, so a session without one never
/// reads the whole file to fingerprint it. Null until then, and after a
/// failure, so the next command tries again.
library: ?Library = null,
/// Text typed after `:`. Null when the command line is closed. Keys go to
/// it while it is open, over any mode.
command_line: ?CommandLine = null,
/// The bookmark list's rows, while `mode` is `.bookmarks`.
list: ListView = .{},
/// Text being or last selected with the mouse. Drawn while its page is on
/// screen; a new press or Escape drops it.
selection: ?Selection = null,
/// The terminal holds the highlight tile.
highlight_sent: bool = false,
/// Highlight placements are on screen.
highlight_shown: bool = false,
/// The selection changed since the last `draw`.
redraw: bool = false,
/// When the last glide frame ran, from `monotonicNs`.
frame_ns: u64 = 0,
decoder: input.Decoder = .{},
parser: input.Parser = .{},
/// Tells the terminal how to reopen the document at the top page. Null on
/// a terminal without the Program Resume Protocol.
resume_session: ?program_resume.Session,

const Mode = enum { page, index, bookmarks };
const Next = enum { run, quit };

/// Why the viewer stopped.
const Exit = enum {
    /// The user quit, so the document should not come back.
    user,
    /// A signal arrived or the terminal hung up. The terminal may be
    /// restarting, so it keeps the command to resume with.
    interrupted,
};

const Notice = union(enum) {
    text: []const u8,
    /// Characters sent to the clipboard.
    copied: usize,
};

/// Kept in page points, so it stays on the same text across scrolling,
/// zoom, and resizes.
const Selection = struct {
    page: u32,
    /// Where the drag started.
    anchor: Document.Point,
    /// Where it is now, or ended.
    head: Document.Point,
    dragging: bool,
};

/// A page on screen: its image and where it is drawn.
const Shown = struct {
    image: PageCache.Entry,
    placement: Viewport.Placement,
};

/// The file on disk behind the document.
pub const Source = struct {
    /// Read-only, open for the whole session: the fingerprint is then of
    /// the file on screen, even after it is renamed or replaced.
    fd: std.posix.fd_t,
    /// Absolute, so the same file always gives the same path.
    path: []const u8,
};

/// The bookmark database and this document's bookmarks.
const Library = struct {
    store: Store,
    document: Store.DocumentId,
    /// A copy of the rows on disk, read again before every bookmark command
    /// so another rdr's changes show up.
    bookmarks: Bookmarks = .{},
};

const notice_len_max = 192;

/// Time between frames of a scroll glide, about 120 per second. Frames
/// only re-place the image on screen, so they send no pixels.
const frame_ms = 8;

/// Highlight rectangles per frame. One per selected line, so a full pane of
/// small print fits.
const highlight_rects_max = 512;

pub const Error = Document.Error || kitty.Error;

/// Probes the terminal, so the tty must already be in the alternate screen.
pub fn init(
    tty: Tty,
    out: *std.Io.Writer,
    doc: Document,
    title: []const u8,
    source: ?Source,
    first_page: u32,
    resume_session: ?program_resume.Session,
) Error!App {
    const size = try tty.size();
    const medium: kitty.Medium = try .probe(tty, out);
    const mouse_units = try tty.probeMouseUnits();
    return .{
        .tty = tty,
        .out = out,
        .doc = doc,
        .title = title,
        .source = source,
        .medium = medium,
        .mouse_units = mouse_units,
        .size = size,
        .viewport = .init(first_page, doc.page_count, size),
        .resume_session = resume_session,
    };
}

/// Frees the terminal's images and removes any object it has not consumed.
pub fn deinit(self: *App) void {
    for (self.cache.entries) |slot| {
        const entry = slot orelse continue;
        // Best effort on the way out: the terminal may already be gone.
        kitty.delete(self.out, entry.id) catch {};
        self.medium.remove(entry.id);
    }
    if (self.highlight_sent) {
        kitty.delete(self.out, .highlight) catch {};
        self.medium.remove(.highlight);
    }
    self.out.flush() catch {};
    if (self.library) |*library| library.store.close();
}

pub fn run(self: *App) Error!void {
    switch (try self.loop()) {
        .user => if (self.resume_session) |*session| try session.end(self.out),
        .interrupted => {},
    }
}

fn loop(self: *App) Error!Exit {
    try self.draw();
    while (true) {
        // Ticks run on a deadline, not only on a quiet timeout: a trackpad
        // can report faster than the frame rate and would otherwise stall
        // the glide until the swipe ends.
        const timeout_ms: ?u32 = if (self.gliding()) try self.frameDue() else null;
        // Idle: render the pages next to the screen now, so scrolling onto
        // them later does not stall a frame.
        if (timeout_ms == null and self.prefetch_due) try self.prefetch();
        // Once per settled scroll, not once per glide frame.
        if (timeout_ms == null) {
            if (self.resume_session) |*session| try session.update(self.out, self.viewport.page);
        }
        switch (try self.tty.wait(timeout_ms)) {
            .quit => return .interrupted,
            .timeout => {},
            .resize => {
                try self.resize();
                try self.draw();
            },
            .input => if (try self.readInput()) |exit| return exit,
        }
    }
}

/// Runs a glide frame if one is due. Returns the milliseconds until the
/// next one.
fn frameDue(self: *App) Error!u32 {
    assert(self.gliding());
    const now = monotonicNs();
    const elapsed_ms = (now -| self.frame_ns) / std.time.ns_per_ms;
    if (elapsed_ms < frame_ms) return @intCast(frame_ms - elapsed_ms);
    self.frame_ns = now;
    try self.viewport.tick(self.pageSizes());
    try self.draw();
    return frame_ms;
}

fn monotonicNs() u64 {
    var now: std.c.timespec = undefined;
    const result = std.c.clock_gettime(.MONOTONIC, &now);
    assert(result == 0); // Fails only for an invalid clock id.
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

/// Handles one read of terminal input. Null unless the viewer should stop.
fn readInput(self: *App) Error!?Exit {
    var buffer: [64]u8 = undefined;
    const bytes = try self.tty.read(&buffer);
    if (bytes.len == 0) return .interrupted; // The terminal hung up.
    for (bytes) |byte| {
        const keys = self.decoder.feed(byte);
        if (keys.escape) try self.escapeKey();
        if (keys.mouse) |event| try self.mouse(event);
        const key = keys.byte orelse continue;
        const next = if (self.command_line != null) try self.lineKey(key) else switch (self.mode) {
            .page => try self.pageKey(key),
            .index => try self.indexKey(key),
            .bookmarks => try self.listKey(key),
        };
        if (next == .quit) return .user;
    }
    if (self.decoder.flush()) try self.escapeKey();
    // A drag reports every pixel moved, so the highlight is redrawn once
    // per read rather than once per report.
    if (self.redraw) try self.draw();
    return null;
}

/// Escape closes the command line, the index, or the bookmark list, or
/// drops the selection, and in any mode drops a pending `g`.
fn escapeKey(self: *App) Error!void {
    self.parser.reset();
    if (self.command_line != null) {
        self.command_line = null;
    } else switch (self.mode) {
        .index, .bookmarks => try self.closeOverlay(),
        .page => {
            if (self.selection == null) return;
            self.selection = null;
        },
    }
    self.notice = null;
    try self.draw();
}

fn mouse(self: *App, event: input.Mouse) Error!void {
    switch (event.action) {
        .wheel_up, .wheel_down => self.wheel(event.action == .wheel_up),
        .press, .drag, .release => try self.selectText(event),
    }
}

/// Scrolls the page in small steps, or moves the index or list selection.
/// Drawn after the read, by `run`: a trackpad sends many reports at once.
fn wheel(self: *App, up: bool) void {
    self.parser.reset();
    self.notice = null;
    switch (self.mode) {
        .page => self.viewport.wheel(up),
        .index => self.index.?.apply(if (up) .up else .down),
        .bookmarks => self.list.apply(if (up) .up else .down, self.library.?.bookmarks.len),
    }
    self.redraw = true;
}

/// A scroll glide is under way on the page shown.
fn gliding(self: *const App) bool {
    return self.mode == .page and self.viewport.animating();
}

/// A press starts a selection on the page under the pointer, a drag
/// extends it within that page, and the release copies its text. Redrawn
/// after the read, by `run`.
fn selectText(self: *App, event: input.Mouse) Error!void {
    if (self.mode != .page) return;
    if (self.shown_len == 0) return;
    const pane = self.panePoint(event);
    switch (event.action) {
        .press => {
            self.parser.reset();
            self.notice = null;
            const shown = self.shownAt(pane.y);
            const point = pagePoint(shown, pane);
            self.selection = .{ .page = shown.placement.page, .anchor = point, .head = point, .dragging = true };
        },
        .drag, .release => {
            const selection = if (self.selection) |*selection| selection else return;
            if (!selection.dragging) return;
            const shown = self.shownPage(selection.page) orelse {
                // Scrolled off screen mid-drag.
                self.selection = null;
                self.redraw = true;
                return;
            };
            // Past the page's edge the point stays on its edge, so a drag
            // into the next page selects to the end of this one.
            selection.head = pagePoint(shown, pane);
            if (event.action == .release) {
                selection.dragging = false;
                try self.copySelection();
            }
        },
        .wheel_up, .wheel_down => unreachable, // `mouse` handles the wheel.
    }
    self.redraw = true;
}

/// Sends the finished selection's text to the clipboard. A click without a
/// drag, or a drag over no text, just drops the selection.
fn copySelection(self: *App) Error!void {
    const selection = self.selection.?;
    assert(!selection.dragging);
    if (selection.anchor.x == selection.head.x and selection.anchor.y == selection.head.y) {
        self.selection = null;
        return;
    }
    var text = self.doc.copy(selection.page, selection.anchor, selection.head) catch |err| switch (err) {
        error.TextFailed => {
            self.selection = null;
            self.notice = .{ .text = text_failed };
            return;
        },
    };
    defer text.deinit(self.doc);
    if (text.bytes.len == 0) {
        self.selection = null;
        self.notice = .{ .text = "no text selected" };
        return;
    }
    if (text.bytes.len > clipboard.bytes_max) {
        self.notice = .{ .text = "selection too long to copy" };
        return;
    }
    try clipboard.write(self.out, text.bytes);
    self.notice = .{ .copied = clipboard.countChars(text.bytes) };
}

const text_failed = "cannot read the text on this page";

/// The pane pixel under a mouse report.
fn panePoint(self: *App, event: input.Mouse) Viewport.Point {
    return switch (self.mouse_units) {
        // Taken as 1-based like cells. A terminal counting from 0 puts the
        // point one pixel off, which no selection notices.
        .pixels => .{ .x = event.x -| 1, .y = event.y -| 1 },
        .cells => self.viewport.cellCentre(event.x, event.y),
    };
}

/// The page on screen at pane row `y`: the one covering it, the next one
/// down when `y` is in a gap, or the last one below them all.
fn shownAt(self: *App, y: u32) *const Shown {
    assert(self.shown_len > 0);
    for (self.shown[0..self.shown_len]) |*shown| {
        if (y < shown.placement.bottom()) return shown;
    }
    return &self.shown[self.shown_len - 1];
}

fn shownPage(self: *App, page: u32) ?*const Shown {
    for (self.shown[0..self.shown_len]) |*shown| {
        if (shown.placement.page == page) return shown;
    }
    return null;
}

/// The page position under pane point `pane`, through `shown`'s image.
fn pagePoint(shown: *const Shown, pane: Viewport.Point) Document.Point {
    const scale = shown.image.scale;
    assert(scale > 0);
    const pixel = shown.placement.imagePoint(pane);
    // The pixel's centre.
    return .{
        .x = (@as(f32, @floatFromInt(pixel.x)) + 0.5) / scale,
        .y = (@as(f32, @floatFromInt(pixel.y)) + 0.5) / scale,
    };
}

fn pageKey(self: *App, byte: u8) Error!Next {
    const command = self.parser.feed(byte) orelse return .run;
    self.notice = null;
    switch (command) {
        .quit => return .quit,
        .open_index => try self.openIndex(),
        .open_command_line => self.command_line = .{},
        else => self.viewport.apply(command),
    }
    try self.draw();
    return .run;
}

fn indexKey(self: *App, byte: u8) Error!Next {
    const command = self.parser.feedIndex(byte) orelse return .run;
    self.notice = null;
    switch (command) {
        .quit => return .quit,
        .close => try self.closeOverlay(),
        .select => try self.select(),
        else => self.index.?.apply(command),
    }
    try self.draw();
    return .run;
}

/// Shows the table of contents with the current page's entry selected, or
/// a notice if the document has none.
fn openIndex(self: *App) Error!void {
    if (self.index == null) {
        const items = self.doc.outline() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OutlineFailed => {
                self.notice = .{ .text = "cannot read the table of contents" };
                return;
            },
        };
        if (items.len == 0) {
            self.notice = .{ .text = "no table of contents" };
            return;
        }
        self.index = .init(items);
    }
    self.index.?.reveal(self.viewport.current);
    self.openOverlay(.index);
}

/// Shows the index or the bookmark list in place of the page.
fn openOverlay(self: *App, mode: Mode) void {
    assert(mode != .page);
    self.mode = mode;
    self.parser.reset();
    // A glide would resume when the overlay closes, from a stale start.
    self.viewport.stop();
    // Overlays ignore the mouse, so an unfinished drag would never see its
    // release.
    if (self.selection) |selection| {
        if (selection.dragging) self.selection = null;
    }
}

fn closeOverlay(self: *App) Error!void {
    assert(self.mode != .page);
    self.mode = .page;
    self.parser.reset();
    // A page narrower than the pane would leave overlay text at its sides.
    try self.clearRows();
}

/// Jumps to the selected entry's target and closes the index.
fn select(self: *App) Error!void {
    const item = self.index.?.selectedItem();
    if (item.page < 0) {
        self.notice = .{ .text = "this entry points outside the document" };
        return;
    }
    // A damaged page should not end the session: the index stays open so
    // another entry can be picked.
    if (!try self.jumpTo(@intCast(item.page), item.y, "cannot open this entry's page")) return;
    try self.closeOverlay();
}

/// Shows `page` from `y_pt` points down. False, with `failed` as the
/// notice, if MuPDF cannot load the page.
fn jumpTo(self: *App, page: u32, y_pt: f32, comptime failed: []const u8) Error!bool {
    assert(page < self.viewport.page_count);
    assert(y_pt >= 0);
    const size = self.doc.pageSize(page) catch |err| switch (err) {
        error.PageFailed => {
            self.notice = .{ .text = failed };
            return false;
        },
        else => return err,
    };
    // `draw` gets the same scale for this page, so the offset matches its
    // image. Bounded by the image height, so it fits in a u32.
    const scale = self.viewport.scale(size);
    const y_clamped = @min(y_pt, size.height);
    self.viewport.jump(page, @intFromFloat(y_clamped * scale));
    return true;
}

/// Edits the command line, or runs it on Enter. Drawn after the read, by
/// `run`, so a pasted line is drawn once.
fn lineKey(self: *App, byte: u8) Error!Next {
    const line = &self.command_line.?;
    self.redraw = true;
    switch (input.lineKey(byte)) {
        .ignore => self.redraw = false,
        .insert => |printable| self.redraw = line.insert(printable),
        // Backspace on an empty line closes it, as in vim and zathura.
        .delete_char => if (line.len == 0) {
            self.command_line = null;
        } else {
            line.deleteChar();
        },
        .delete_word => line.deleteWord(),
        .clear => line.clear(),
        .complete => self.complete(line),
        .cancel => self.command_line = null,
        .run => {
            // A copy: the line closes before the command runs, and the
            // command's arguments point into it.
            const typed = line.*;
            self.command_line = null;
            self.notice = null;
            return self.runCommand(typed.text());
        },
    }
    return .run;
}

/// Completes the command name, or the bookmark name after `:bmark`,
/// `:bjump`, or `:bdelete`, as far as the candidates agree.
fn complete(self: *App, line: *CommandLine) void {
    const target = commands.completionTarget(line.text()) orelse return;
    var names: [Bookmarks.capacity][]const u8 = undefined;
    const candidates: []const []const u8 = switch (target.kind) {
        .command => commands.names,
        .bookmark => blk: {
            const library = self.openLibrary() orelse return;
            for (library.bookmarks.slice(), 0..) |*bookmark, index| names[index] = bookmark.name();
            break :blk names[0..library.bookmarks.len];
        },
    };
    const completion = commands.complete(line.text()[target.start..], candidates) orelse return;
    // A completion longer than the line has room for is left out.
    if (!line.replaceFrom(target.start, completion.text)) return;
    if (completion.unique and target.kind == .command) _ = line.insert(' ');
}

fn runCommand(self: *App, text: []const u8) Error!Next {
    const parsed = commands.parse(text) catch |err| {
        self.say("{s}: {s}", .{ commands.describe(err), text });
        return .run;
    };
    switch (parsed orelse return .run) {
        .quit => return .quit,
        .goto_page => |number| self.gotoPage(number),
        .bookmark_set => |name| self.setBookmark(name),
        .bookmark_delete => |name| self.deleteBookmark(name),
        .bookmark_jump => |name| try self.jumpToBookmark(name),
        .bookmark_list => self.openList(),
    }
    return .run;
}

/// `number` is 1-based, as typed.
fn gotoPage(self: *App, number: u32) void {
    if (number < 1 or number > self.viewport.page_count) {
        self.say("no page {d}: the document has {d}", .{ number, self.viewport.page_count });
        return;
    }
    self.viewport.jump(number - 1, 0);
}

/// The bookmark database, opened on first use, with this document's
/// bookmarks read again. Null, with a notice saying why, if it is
/// unavailable.
fn openLibrary(self: *App) ?*Library {
    if (self.library == null) self.library = self.connect() orelse return null;
    const library = &self.library.?;
    library.store.load(library.document, &library.bookmarks) catch {
        self.say("cannot read bookmarks: {s}", .{library.store.errorMessage()});
        return null;
    };
    return library;
}

/// Fingerprints the file and finds its document in the database.
fn connect(self: *App) ?Library {
    const source = self.source orelse {
        self.notice = .{ .text = "bookmarks unavailable: cannot open the file a second time" };
        return null;
    };
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = Store.defaultPath(&path_buffer) catch |err| {
        self.say("bookmarks unavailable: {s}", .{describePathError(err)});
        return null;
    };
    const print = fingerprint.ofFile(source.fd) catch {
        self.notice = .{ .text = "bookmarks unavailable: cannot read the file" };
        return null;
    };
    var message: [notice_len_max]u8 = undefined;
    var store = Store.open(path, &message) catch {
        self.say("bookmarks unavailable: {s}", .{std.mem.sliceTo(&message, 0)});
        return null;
    };
    const document = store.resolve(&print, source.path) catch {
        self.say("bookmarks unavailable: {s}", .{store.errorMessage()});
        store.close();
        return null;
    };
    return .{ .store = store, .document = document };
}

fn describePathError(err: Store.PathError) []const u8 {
    return switch (err) {
        error.NoHome => "neither XDG_DATA_HOME nor HOME is an absolute path",
        error.PathTooLong => "the data directory's path is too long",
        error.CreateDirFailed => "cannot create the data directory",
    };
}

/// Bookmarks the top of the screen as `name`, replacing any bookmark of
/// that name.
fn setBookmark(self: *App, name: []const u8) void {
    Bookmarks.validateName(name) catch |err| {
        self.notice = .{
            .text = switch (err) {
                error.NameEmpty => unreachable, // `parse` gives a word.
                error.NameTooLong => std.fmt.comptimePrint("a bookmark name has at most {d} bytes", .{Bookmarks.name_len_max}),
                error.NameInvalid => "a bookmark name cannot hold control characters or invalid UTF-8",
            },
        };
        return;
    };
    const library = self.openLibrary() orelse return;
    if (!library.bookmarks.hasRoomFor(name)) {
        self.notice = .{ .text = std.fmt.comptimePrint("a document has at most {d} bookmarks", .{Bookmarks.capacity}) };
        return;
    }
    const top = self.screenTop();
    const bookmark: Bookmarks.Bookmark = .init(name, top.page, top.y);
    const existed = library.bookmarks.find(name) != null;
    library.store.put(library.document, &bookmark) catch {
        self.say("cannot save the bookmark: {s}", .{library.store.errorMessage()});
        return;
    };
    library.bookmarks.put(bookmark) catch unreachable; // `hasRoomFor` said yes.
    self.say("{s} {s} at page {d}", .{ if (existed) "moved" else "bookmarked", name, top.page + 1 });
}

const Position = struct {
    page: u32,
    /// Points from the top of the page.
    y: f32,
};

/// Where the top of the screen is, independent of zoom.
fn screenTop(self: *App) Position {
    const page = self.viewport.page;
    // The command line opens over drawn pages, so the top one is there,
    // unless the top of the pane is in the gap below it.
    const shown = self.shownPage(page) orelse return .{ .page = page, .y = 0 };
    const scale = shown.image.scale;
    assert(scale > 0);
    return .{ .page = page, .y = @as(f32, @floatFromInt(self.viewport.y)) / scale };
}

fn deleteBookmark(self: *App, name: []const u8) void {
    const library = self.openLibrary() orelse return;
    const deleted = library.store.delete(library.document, name) catch {
        self.say("cannot delete the bookmark: {s}", .{library.store.errorMessage()});
        return;
    };
    if (!deleted) {
        self.say("no bookmark {s}", .{name});
        return;
    }
    // Usually present, but another rdr may have added the row since the
    // list was read, so a miss is not an error.
    _ = library.bookmarks.remove(name);
    self.say("deleted {s}", .{name});
}

fn jumpToBookmark(self: *App, name: []const u8) Error!void {
    const library = self.openLibrary() orelse return;
    const index = library.bookmarks.find(name) orelse {
        self.say("no bookmark {s}", .{name});
        return;
    };
    // On failure the notice says why.
    _ = try self.jumpToBookmarkAt(index);
}

/// False, with a notice, if the bookmark's page is gone or broken.
fn jumpToBookmarkAt(self: *App, index: usize) Error!bool {
    const bookmark = &self.library.?.bookmarks.slice()[index];
    // The file was changed in place since the bookmark was made.
    if (bookmark.page >= self.viewport.page_count) {
        self.say("{s} is on page {d}, past the last page", .{ bookmark.name(), bookmark.page + 1 });
        return false;
    }
    return self.jumpTo(bookmark.page, bookmark.y, "cannot open the bookmark's page");
}

/// Shows the bookmarks with the last one at or before the current page
/// selected.
fn openList(self: *App) void {
    const library = self.openLibrary() orelse return;
    const items = library.bookmarks.slice();
    if (items.len == 0) {
        self.notice = .{ .text = "no bookmarks: add one with :bmark <name>" };
        return;
    }
    var selected: usize = 0;
    for (items, 0..) |*bookmark, index| {
        if (bookmark.page > self.viewport.current) break;
        selected = index;
    }
    self.list = .init(selected, items.len);
    self.openOverlay(.bookmarks);
}

fn listKey(self: *App, byte: u8) Error!Next {
    const list_command = self.parser.feedList(byte) orelse return .run;
    self.notice = null;
    switch (list_command) {
        .quit => return .quit,
        // On failure the list stays open, as the index does.
        .select => if (try self.jumpToBookmarkAt(self.list.selected)) try self.closeOverlay(),
        else => self.list.apply(list_command, self.library.?.bookmarks.len),
    }
    try self.draw();
    return .run;
}

/// Formats a notice into `notice_buffer`, cut short if it does not fit.
fn say(self: *App, comptime format: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(&self.notice_buffer);
    // Full is fine: the status line would cut it anyway.
    writer.print(format, args) catch {};
    self.notice = .{ .text = writer.buffered() };
}

fn resize(self: *App) Error!void {
    self.size = try self.tty.size();
    self.viewport.resize(self.size);
    // Erase stale text such as the old status line.
    try self.clearRows();
}

/// Erases every row, one at a time: clearing the screen with ED would also
/// delete the images.
fn clearRows(self: *App) Error!void {
    try self.out.writeAll("\x1b[H");
    for (0..self.size.rows) |_| try self.out.writeAll("\x1b[2K\x1b[B");
}

fn draw(self: *App) Error!void {
    self.redraw = false;
    switch (self.mode) {
        .page => try self.drawPages(),
        .index => try self.drawIndex(),
        .bookmarks => try self.drawList(),
    }
    try self.drawStatus();
    try self.out.flush();
}

/// Places every page on screen, then removes the placements of pages no
/// longer on it. Placing first means a page staying on screen moves in
/// one step, without flicker.
fn drawPages(self: *App) Error!void {
    self.cache.beginFrame();
    // Lowers the zoom if the top page's image would be too large.
    _ = self.viewport.scale(try self.pageSize(self.viewport.page));
    var placements: [Viewport.placements_max]Viewport.Placement = undefined;
    const laid = try self.viewport.layout(self.pageSizes(), &placements);
    var next: [Viewport.placements_max]Shown = undefined;
    const cell = self.viewport.cell;
    for (laid, next[0..laid.len]) |placement, *shown| {
        const image = try self.pageImage(placement.page);
        shown.* = .{ .image = image, .placement = placement };
        // `imageSize` predicts MuPDF's rounding; cut to the real image
        // anyway, so a difference can never ask for pixels it lacks.
        var rect = placement.rect;
        rect.width = @min(rect.width, image.width -| rect.x);
        rect.height = @min(rect.height, image.height -| rect.y);
        if (rect.width == 0 or rect.height == 0) continue;
        try self.out.print("\x1b[{d};{d}H", .{ placement.pane_y / cell.height + 1, placement.pane_x / cell.width + 1 });
        // Placement 1 again, so the terminal moves the image's earlier
        // placement instead of adding one.
        try kitty.place(self.out, image.id, 1, rect, .{ .x = 0, .y = placement.pane_y % cell.height, .z = 0 });
    }
    for (self.shown[0..self.shown_len]) |old| {
        if (!showsImage(next[0..laid.len], old.image.id)) try kitty.unplace(self.out, old.image.id);
    }
    @memcpy(self.shown[0..laid.len], next[0..laid.len]);
    self.shown_len = laid.len;
    self.prefetch_due = true;
    try self.drawHighlight();
}

fn showsImage(shown: []const Shown, id: kitty.ImageId) bool {
    for (shown) |entry| {
        if (entry.image.id == id) return true;
    }
    return false;
}

/// Covers the selected text, if its page is on screen, replacing any
/// earlier highlight.
fn drawHighlight(self: *App) Error!void {
    try self.clearHighlight();
    const selection = self.selection orelse return;
    const shown = self.shownPage(selection.page) orelse return;
    var rects: [highlight_rects_max]Document.Rect = undefined;
    const found = self.doc.highlight(selection.page, selection.anchor, selection.head, &rects) catch |err| switch (err) {
        error.TextFailed => {
            self.selection = null;
            self.notice = .{ .text = text_failed };
            return;
        },
    };
    if (found.len == 0) return;
    if (!self.highlight_sent) {
        try highlight.transmit(self.out, self.medium);
        self.highlight_sent = true;
    }
    var placement: u32 = 1;
    for (found) |rect| {
        const pane = shown.placement.paneRect(imageRect(rect, shown.image)) orelse continue;
        placement = try highlight.place(self.out, pane, self.viewport.cell.width, self.viewport.cell.height, placement);
    }
    self.highlight_shown = placement > 1;
}

fn clearHighlight(self: *App) Error!void {
    if (!self.highlight_shown) return;
    try kitty.unplaceAll(self.out, .highlight);
    self.highlight_shown = false;
}

/// `rect`, in page points, as whole pixels of `image`: rounded outwards
/// and clamped to the image.
fn imageRect(rect: Document.Rect, image: PageCache.Entry) kitty.Rect {
    const x0 = toPixel(@floor(rect.x0 * image.scale), image.width);
    const y0 = toPixel(@floor(rect.y0 * image.scale), image.height);
    const x1 = toPixel(@ceil(rect.x1 * image.scale), image.width);
    const y1 = toPixel(@ceil(rect.y1 * image.scale), image.height);
    assert(x0 <= x1);
    assert(y0 <= y1);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

/// `value` clamped to 0 through `limit`. Handles an infinite product of a
/// huge coordinate and the scale.
fn toPixel(value: f32, limit: u32) u32 {
    if (!(value > 0)) return 0;
    if (value >= @as(f32, @floatFromInt(limit))) return limit;
    return @intFromFloat(value);
}

/// The page images are hidden but stay in the terminal for when the
/// overlay closes.
fn hidePage(self: *App) Error!void {
    try self.clearHighlight();
    for (self.shown[0..self.shown_len]) |shown| try kitty.unplace(self.out, shown.image.id);
    self.shown_len = 0;
}

/// One entry per row above the status line.
fn drawIndex(self: *App) Error!void {
    try self.hidePage();
    const index = &self.index.?;
    const rows = self.size.rows - 1;
    index.scrollIntoView(rows);
    // Autowrap off, so a title with wide characters cannot spill onto the
    // next row.
    try self.out.writeAll("\x1b[?7l");
    var entry: ?usize = index.top;
    for (1..rows + 1) |row| {
        try self.out.print("\x1b[{d};1H\x1b[2K", .{row});
        const current = entry orelse continue;
        try drawEntry(self.out, index.*, current, self.size.cols);
        entry = index.nextVisible(current);
    }
    try self.out.writeAll("\x1b[?7h");
}

/// Indent, a marker if the entry has children, the title, and the page
/// number at the right edge. The selected entry is in reverse video.
fn drawEntry(out: *std.Io.Writer, index: Index, entry: usize, cols: u16) std.Io.Writer.Error!void {
    const item = index.items[entry];
    const selected = entry == index.selected;
    var label_buffer: [16]u8 = undefined;
    const label = if (item.page < 0) "" else std.fmt.bufPrint(&label_buffer, "{d}", .{item.page + 1}) catch
        unreachable; // A c_int has at most 10 digits.

    var line: Line = .{ .out = out, .columns = cols };
    if (selected) try out.writeAll("\x1b[7m");
    for (0..@intCast(item.depth)) |_| try line.write("  ", line.columns);
    const marker = if (!index.hasChildren(entry)) "  " else if (index.isExpanded(entry)) "\u{25be} " else "\u{25b8} ";
    try line.write(marker, line.columns);
    // One column stays free between the title and the page number.
    try line.write(std.mem.span(item.title), line.columns -| (label.len + 1));
    try line.padTo(label.len);
    try line.write(label, line.columns);
    if (selected) try out.writeAll("\x1b[27m");
}

/// One bookmark per row above the status line: its name, and its page at
/// the right edge.
fn drawList(self: *App) Error!void {
    try self.hidePage();
    const items = self.library.?.bookmarks.slice();
    const rows = self.size.rows - 1;
    self.list.scrollIntoView(rows);
    // Autowrap off, as in `drawIndex`.
    try self.out.writeAll("\x1b[?7l");
    for (1..rows + 1) |row| {
        try self.out.print("\x1b[{d};1H\x1b[2K", .{row});
        const index = self.list.top + row - 1;
        if (index >= items.len) continue;
        try drawBookmark(self.out, &items[index], index == self.list.selected, self.size.cols);
    }
    try self.out.writeAll("\x1b[?7h");
}

fn drawBookmark(out: *std.Io.Writer, bookmark: *const Bookmarks.Bookmark, selected: bool, cols: u16) std.Io.Writer.Error!void {
    var label_buffer: [16]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buffer, "{d}", .{@as(u64, bookmark.page) + 1}) catch
        unreachable; // A u32 has at most 10 digits.
    var line: Line = .{ .out = out, .columns = cols };
    if (selected) try out.writeAll("\x1b[7m");
    try line.write("  ", line.columns);
    try line.write(bookmark.name(), line.columns -| (label.len + 1));
    try line.padTo(label.len);
    try line.write(label, line.columns);
    if (selected) try out.writeAll("\x1b[27m");
}

/// Text for one row, cut to its width. Wide characters count as two
/// columns and everything else as one, so combining marks are over-counted:
/// the row then ends a little short, which is harmless, where under-counting
/// would push the page number off the edge.
const Line = struct {
    out: *std.Io.Writer,
    /// Columns left in the row.
    columns: usize,

    /// Writes `text`, cut to `columns_max` columns. Control characters,
    /// which a title could use to send escape sequences, become spaces, and
    /// invalid UTF-8 becomes U+FFFD.
    fn write(self: *Line, text: []const u8, columns_max: usize) std.Io.Writer.Error!void {
        var budget = @min(columns_max, self.columns);
        var rest = text;
        while (rest.len > 0) {
            const char = nextChar(rest);
            const width = columnWidth(char.code_point);
            // A wide character in the last free column would overflow it.
            if (width > budget) break;
            switch (char.code_point) {
                0x00...0x1f, 0x7f...0x9f => try self.out.writeByte(' '),
                std.unicode.replacement_character => try self.out.writeAll("\u{fffd}"),
                else => try self.out.writeAll(rest[0..char.len]),
            }
            rest = rest[char.len..];
            budget -= width;
            self.columns -= width;
        }
    }

    /// Writes spaces until `columns` columns are left.
    fn padTo(self: *Line, columns: usize) std.Io.Writer.Error!void {
        while (self.columns > columns) : (self.columns -= 1) try self.out.writeByte(' ');
    }
};

const Char = struct {
    /// U+FFFD for invalid UTF-8.
    code_point: u21,
    /// Bytes used, at least 1.
    len: usize,
};

/// Decodes the first character of `text`, which is not empty. Invalid
/// UTF-8 uses its lead byte and any continuation bytes after it, up to the
/// length the lead byte claims, so a valid character right after a bad lead
/// byte is not swallowed.
fn nextChar(text: []const u8) Char {
    assert(text.len > 0);
    const bad: Char = .{ .code_point = std.unicode.replacement_character, .len = 1 };
    // utf8Decode does not check single bytes, so a byte that cannot start a
    // sequence must not reach it.
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return bad;
    if (len <= text.len) {
        if (std.unicode.utf8Decode(text[0..len])) |code_point| {
            return .{ .code_point = code_point, .len = len };
        } else |_| {}
    }
    var used: usize = 1;
    while (used < len and used < text.len and text[used] & 0xc0 == 0x80) used += 1;
    return .{ .code_point = bad.code_point, .len = used };
}

/// Columns a terminal gives `code_point`: 2 for East Asian Wide and
/// Fullwidth characters and wide emoji, else 1. The ranges cover the main
/// blocks rather than every assigned code point. Where they are loose they
/// err toward 2, which costs a column of padding instead of the page number.
fn columnWidth(code_point: u21) usize {
    // Sorted and disjoint (checked below), so the scan can stop early.
    for (wide_ranges) |range| {
        if (code_point < range[0]) return 1;
        if (code_point <= range[1]) return 2;
    }
    return 1;
}

/// Inclusive code point ranges that `columnWidth` counts as two columns.
const wide_ranges = [_][2]u21{
    .{ 0x1100, 0x115f }, // Hangul Jamo initial consonants.
    .{ 0x231a, 0x231b }, // Watch, hourglass.
    .{ 0x2329, 0x232a }, // Angle brackets.
    .{ 0x23e9, 0x23f3 }, // Media control emoji.
    .{ 0x25fd, 0x25fe },
    .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 }, // Zodiac.
    .{ 0x26a1, 0x26a1 },
    .{ 0x26bd, 0x26be },
    .{ 0x26c4, 0x26c5 },
    .{ 0x26d4, 0x26d4 },
    .{ 0x26ea, 0x26ea },
    .{ 0x26f2, 0x26f5 },
    .{ 0x26fa, 0x26fd },
    .{ 0x2705, 0x2705 },
    .{ 0x270a, 0x270b },
    .{ 0x2728, 0x2728 },
    .{ 0x274c, 0x274e },
    .{ 0x2753, 0x2757 },
    .{ 0x2795, 0x2797 },
    .{ 0x27b0, 0x27bf },
    .{ 0x2b1b, 0x2b1c },
    .{ 0x2b50, 0x2b55 },
    .{ 0x2e80, 0x303e }, // CJK radicals through CJK punctuation.
    .{ 0x3041, 0x33ff }, // Kana, Bopomofo, Hangul compatibility, CJK compatibility.
    .{ 0x3400, 0x4dbf }, // CJK extension A.
    .{ 0x4e00, 0x9fff }, // CJK unified ideographs.
    .{ 0xa000, 0xa4cf }, // Yi.
    .{ 0xa960, 0xa97f }, // Hangul Jamo extended A.
    .{ 0xac00, 0xd7a3 }, // Hangul syllables.
    .{ 0xf900, 0xfaff }, // CJK compatibility ideographs.
    .{ 0xfe10, 0xfe19 }, // Vertical forms.
    .{ 0xfe30, 0xfe6f }, // CJK compatibility forms, small forms.
    .{ 0xff00, 0xff60 }, // Fullwidth forms.
    .{ 0xffe0, 0xffe6 },
    .{ 0x16fe0, 0x16fe4 },
    .{ 0x17000, 0x18cff }, // Tangut, Khitan.
    .{ 0x1aff0, 0x1b2ff }, // Kana supplement and extensions, Nushu.
    .{ 0x1f004, 0x1f004 },
    .{ 0x1f0cf, 0x1f0cf },
    .{ 0x1f18e, 0x1f18e },
    .{ 0x1f191, 0x1f19a },
    .{ 0x1f200, 0x1f2ff }, // Enclosed ideographic supplement.
    .{ 0x1f300, 0x1f64f }, // Pictographs and emoticons.
    .{ 0x1f680, 0x1f6ff }, // Transport and map symbols.
    .{ 0x1f7e0, 0x1f7eb },
    .{ 0x1f90c, 0x1f9ff }, // Supplemental symbols and pictographs.
    .{ 0x1fa70, 0x1faff },
    .{ 0x20000, 0x2fffd }, // CJK extensions B and later.
    .{ 0x30000, 0x3fffd },
};

comptime {
    for (wide_ranges) |range| assert(range[0] <= range[1]);
    for (wide_ranges[0 .. wide_ranges.len - 1], wide_ranges[1..]) |range, next| assert(range[1] < next[0]);
}

/// `page`'s image at the current zoom, rendered and transmitted first if
/// the terminal does not have it.
fn pageImage(self: *App, page: u32) Error!PageCache.Entry {
    const scale = try self.pageScale(page, self.viewport.zoom);
    if (self.cache.get(page, scale)) |entry| return entry;

    var pixmap = try self.doc.render(page, scale);
    defer pixmap.deinit(self.doc);
    const entry, const evicted = self.cache.insert(page, scale, pixmap.width, pixmap.height);
    // An evicted image that was on screen is either placed again this
    // frame or unplaced after it; unplacing a deleted image is harmless.
    for (evicted.slice()) |id| try kitty.delete(self.out, id);
    const image: kitty.Image = .{ .pixels = pixmap.pixels, .width = pixmap.width, .height = pixmap.height };
    try kitty.transmit(self.out, self.medium, entry.id, image, .quiet);
    return entry;
}

/// Renders and sends the page below the screen and the page above it, so
/// scrolling onto them later does not stall a frame. Skips a page the cache
/// cannot hold without pushing a page on screen out.
fn prefetch(self: *App) Error!void {
    self.prefetch_due = false;
    if (self.mode != .page or self.shown_len == 0) return;
    const first = self.shown[0].placement.page;
    const last = self.shown[self.shown_len - 1].placement.page;
    if (last + 1 < self.viewport.page_count) try self.prefetchPage(last + 1);
    if (first > 0) try self.prefetchPage(first - 1);
    try self.out.flush();
}

fn prefetchPage(self: *App, page: u32) Error!void {
    // A damaged page is reported when it scrolls into view, not ahead of
    // time.
    const scale = self.pageScale(page, self.viewport.zoom) catch |err| switch (err) {
        error.PageFailed => return,
        else => return err,
    };
    if (self.cache.contains(page, scale)) return;
    const size = self.imageSize(page, scale) catch |err| switch (err) {
        error.PageFailed => return,
        else => return err,
    };
    if (!self.cache.canHold(@as(u64, size.width) * size.height * 3)) return;
    _ = self.pageImage(page) catch |err| switch (err) {
        error.PageFailed, error.RenderFailed => return,
        else => return err,
    };
}

/// Page image sizes for `Viewport.layout` and `Viewport.tick`, at the zoom
/// the viewport has now.
const PageSizes = struct {
    app: *App,
    zoom: f32,

    pub fn size(self: PageSizes, page: u32) Error!Viewport.Size {
        const scale = try self.app.pageScale(page, self.zoom);
        return self.app.imageSize(page, scale);
    }
};

fn pageSizes(self: *App) PageSizes {
    return .{ .app = self, .zoom = self.viewport.zoom };
}

fn pageScale(self: *App, page: u32, zoom: f32) Error!f32 {
    return Viewport.scaleOf(zoom, self.viewport.area.width, try self.pageSize(page));
}

fn pageSize(self: *App, page: u32) Error!Document.PageSize {
    if (self.sizes.find(page)) |entry| return entry.points;
    const points = try self.doc.pageSize(page);
    _ = self.sizes.add(page, points);
    return points;
}

/// The size of `page`'s image at `scale`, without rendering it.
fn imageSize(self: *App, page: u32, scale: f32) Error!Viewport.Size {
    const entry = self.sizes.find(page) orelse self.sizes.add(page, try self.doc.pageSize(page));
    if (entry.scale != scale) {
        const pixels = try self.doc.imageSize(page, scale);
        entry.scale = scale;
        entry.pixels = .{ .width = pixels.width, .height = pixels.height };
    }
    return entry.pixels;
}

/// Sizes of the pages around the screen. A frame asks for each several
/// times, and each answer from MuPDF loads the page.
const SizeCache = struct {
    const capacity = 16;

    const Entry = struct {
        page: u32,
        points: Document.PageSize,
        /// The scale `pixels` is for; 0 before it is known.
        scale: f32 = 0,
        pixels: Viewport.Size = undefined,
    };

    entries: [capacity]Entry = undefined,
    len: usize = 0,
    /// The slot the next new page takes once the cache is full: the oldest.
    next: usize = 0,

    fn find(self: *SizeCache, page: u32) ?*Entry {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.page == page) return entry;
        }
        return null;
    }

    fn add(self: *SizeCache, page: u32, points: Document.PageSize) *Entry {
        assert(self.find(page) == null);
        const index = if (self.len < capacity) self.len else self.next;
        if (self.len < capacity) self.len += 1;
        self.next = (index + 1) % capacity;
        self.entries[index] = .{ .page = page, .points = points };
        return &self.entries[index];
    }
};

test SizeCache {
    var cache: SizeCache = .{};
    try std.testing.expectEqual(null, cache.find(3));
    const entry = cache.add(3, .{ .width = 10, .height = 20 });
    try std.testing.expectEqual(entry, cache.find(3).?);
    try std.testing.expectEqual(0, entry.scale);
    // Full, the oldest goes first, round robin.
    for (0..SizeCache.capacity) |page| _ = cache.add(@intCast(100 + page), .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(null, cache.find(3));
    try std.testing.expectEqual(SizeCache.capacity, cache.len);
    try std.testing.expect(cache.find(100 + SizeCache.capacity - 1) != null);
    _ = cache.add(7, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(null, cache.find(100));
    try std.testing.expect(cache.find(101) != null);
}

fn drawStatus(self: *App) Error!void {
    try self.out.print("\x1b[{d};1H\x1b[2K", .{self.size.rows});
    // Autowrap off: a character in the bottom-right cell must not scroll
    // the screen, which would move the images.
    try self.out.writeAll("\x1b[?7l");
    defer self.out.writeAll("\x1b[?7h") catch {}; // Flushed with the frame.
    var line: Line = .{ .out = self.out, .columns = self.size.cols };
    if (self.command_line) |*command_line| {
        // The end stays in view, since that is where typing happens. Each
        // column takes at least a byte, so this many bytes always fit.
        const room = line.columns -| 2; // The colon and the cursor.
        try line.write(":", line.columns);
        try line.write(tail(command_line.text(), room), room);
        try self.out.writeAll("\x1b[7m");
        try line.write(" ", line.columns);
        try self.out.writeAll("\x1b[27m");
        return;
    }
    var buffer: [256]u8 = undefined;
    var status: std.Io.Writer = .fixed(&buffer);
    // A title too long for the buffer is cut off, which the pane width
    // would do anyway.
    if (self.notice) |notice| switch (notice) {
        .text => |text| status.print(" {s}", .{text}) catch {},
        .copied => |count| status.print(" copied {d} character{s}", .{ count, if (count == 1) "" else "s" }) catch {},
    } else switch (self.mode) {
        .page => status.print(" {s}  {d} / {d}  {d:.0}%", .{
            self.title,
            self.viewport.current + 1,
            self.viewport.page_count,
            self.viewport.zoom * 100,
        }) catch {},
        .index => status.print(" {s}  contents", .{self.title}) catch {},
        .bookmarks => status.print(" {s}  bookmarks", .{self.title}) catch {},
    }
    // `Line` turns control characters into spaces: the title and SQLite's
    // messages come from outside rdr.
    try line.write(status.buffered(), line.columns);
}

/// The last `len` bytes of `text` at most, starting on a whole UTF-8
/// character.
fn tail(text: []const u8, len: usize) []const u8 {
    if (text.len <= len) return text;
    var start = text.len - len;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

test tail {
    try std.testing.expectEqualStrings("abc", tail("abc", 5));
    try std.testing.expectEqualStrings("bc", tail("abc", 2));
    try std.testing.expectEqualStrings("b", tail("\u{e9}b", 2));
    try std.testing.expectEqualStrings("\u{e9}b", tail("a\u{e9}b", 3));
    try std.testing.expectEqualStrings("", tail("abc", 0));
}

fn testLine(text: []const u8, cols: usize, label_len: usize) ![]const u8 {
    const state = struct {
        var buffer: [64]u8 = undefined;
    };
    var out: std.Io.Writer = .fixed(&state.buffer);
    var line: Line = .{ .out = &out, .columns = cols };
    try line.write(text, line.columns -| (label_len + 1));
    try line.padTo(label_len);
    return out.buffered();
}

test Line {
    try std.testing.expectEqualStrings("ab   ", try testLine("ab", 5, 0));
    try std.testing.expectEqualStrings("abc ", try testLine("abcdef", 5, 1));
    try std.testing.expectEqualStrings("a\u{e9}cd ", try testLine("a\u{e9}cdef", 5, 0));
    try std.testing.expectEqualStrings("a b c ", try testLine("a\x1bb\u{9b}c", 6, 0));
    try std.testing.expectEqualStrings("\u{fffd}x ", try testLine("\xffx", 3, 0));
    try std.testing.expectEqualStrings("", try testLine("abc", 0, 0));
    try std.testing.expectEqualStrings("", try testLine("abc", 2, 3));
}

test "Line keeps the characters after invalid UTF-8" {
    // 0xE9 is Latin-1 é and claims a 3-byte sequence here.
    try std.testing.expectEqualStrings("\u{fffd}ab ", try testLine("\xe9ab", 4, 0));
    try std.testing.expectEqualStrings("Caf\u{fffd} au ", try testLine("Caf\xe9 au lait", 8, 0));
    // A cut-short sequence is one replacement, not one per byte.
    try std.testing.expectEqualStrings("\u{fffd}x ", try testLine("\xe2\x82x", 3, 0));
    // So is a sequence cut off by the end of the text.
    try std.testing.expectEqualStrings("a\u{fffd}  ", try testLine("a\xe2\x82", 4, 0));
    // A stray continuation byte.
    try std.testing.expectEqualStrings("\u{fffd}\u{fffd}a ", try testLine("\x80\xbfa", 4, 0));
}

test "Line counts wide characters as two columns" {
    // Two columns each, so three fit in 6 and the pad is one space.
    try std.testing.expectEqualStrings("\u{7b2c}\u{4e00}\u{7ae0} ", try testLine("\u{7b2c}\u{4e00}\u{7ae0}\u{6982}", 7, 0));
    // A wide character never takes the last free column.
    try std.testing.expectEqualStrings("a\u{7b2c}  ", try testLine("a\u{7b2c}\u{4e00}", 5, 0));
    // The label's columns stay free.
    try std.testing.expectEqualStrings("\u{7b2c}\u{4e00} ", try testLine("\u{7b2c}\u{4e00}\u{7ae0}", 8, 3));
}

test columnWidth {
    try std.testing.expectEqual(1, columnWidth('a'));
    try std.testing.expectEqual(1, columnWidth(0xe9));
    try std.testing.expectEqual(1, columnWidth(0x25b8)); // The index marker.
    try std.testing.expectEqual(2, columnWidth(0x4e00));
    try std.testing.expectEqual(2, columnWidth(0xac00));
    try std.testing.expectEqual(2, columnWidth(0xff21)); // Fullwidth A.
    try std.testing.expectEqual(2, columnWidth(0x1f600)); // Grinning face.
    try std.testing.expectEqual(2, columnWidth(0x20000));
    try std.testing.expectEqual(1, columnWidth(0x10ffff));
}

test imageRect {
    const image: PageCache.Entry = .{ .id = @fromBackingInt(3), .page = 0, .scale = 2, .width = 100, .height = 50 };
    try std.testing.expectEqual(
        kitty.Rect{ .x = 2, .y = 4, .width = 9, .height = 7 },
        imageRect(.{ .x0 = 1.2, .y0 = 2, .x1 = 5.4, .y1 = 5.1 }, image),
    );
    // Clamped to the image, including an infinite product.
    try std.testing.expectEqual(
        kitty.Rect{ .x = 0, .y = 40, .width = 100, .height = 10 },
        imageRect(.{ .x0 = -3, .y0 = 20, .x1 = std.math.floatMax(f32), .y1 = 99 }, image),
    );
    try std.testing.expectEqual(
        kitty.Rect{ .x = 100, .y = 50, .width = 0, .height = 0 },
        imageRect(.{ .x0 = 60, .y0 = 30, .x1 = 70, .y1 = 40 }, image),
    );
}
