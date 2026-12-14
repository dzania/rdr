//! Runs the viewer: applies commands to the viewport and keeps the terminal
//! showing the right crop of the right page image, the table of contents,
//! or the bookmark list.
const App = @This();

const std = @import("std");
const Bookmarks = @import("Bookmarks.zig");
const CommandLine = @import("CommandLine.zig");
const Document = @import("Document.zig");
const Index = @import("Index.zig");
const Line = @import("Line.zig");
const ListView = @import("ListView.zig");
const PageCache = @import("PageCache.zig");
const Source = @import("Source.zig");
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
/// Owned by the caller, which closes whichever document it holds at the
/// end. `reload` swaps a new one in.
doc: *Document,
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
/// The file shown, for bookmarks and live reload. Null if it could not be
/// opened a second time, which leaves both unavailable. Owned by the
/// caller.
source: ?*Source,
/// When the file changed on disk, the time to reload it, from
/// `monotonicNs`. Each change moves it, so a write in parts reloads once.
reload: ?Reload = null,
/// Images of the document before a reload that were on screen. Deleted
/// once `drawPages` has placed their replacements, so a reload does not
/// flash an empty pane.
retired: PageCache.Evicted = .{},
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
/// Highlight placements on screen, numbered from 1.
highlight_placed: u32 = 0,
/// The selection's rectangles in page points, for `selection_rects_of`.
/// MuPDF walks the page's text to find them, so they are kept until the
/// selection changes instead of being found again on every glide frame.
selection_rects: [highlight_rects_max]Document.Rect = undefined,
selection_rects_len: usize = 0,
selection_rects_of: ?Selection = null,
/// Something changed since the last `draw`. `readInput` draws once per
/// read, or leaves it to the next glide frame.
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

const Reload = struct {
    due_ns: u64,
    /// The file was still being written: a reload that fails then says
    /// nothing, and the next change tries again.
    quiet: bool,
};

/// The bookmark database and this document's bookmarks.
const Library = struct {
    store: Store,
    document: Store.DocumentId,
    /// The file was reloaded since `document` was found, so it is
    /// fingerprinted and looked up again before the next use.
    stale: bool = false,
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

/// How long a file other than a PDF must be quiet before it is reloaded.
/// Editors save in one burst well under this, so a save that truncates and
/// then writes reloads once, with the whole text.
const reload_quiet_ms = 5;
/// How long a PDF without its closing `%%EOF` must be quiet before it is
/// reloaded anyway. A PDF that ends in `%%EOF` reloads at once, which is
/// what a finished LaTeX run leaves; this covers writers that add bytes
/// after it.
const reload_incomplete_ms = 1000;

pub const Error = Document.Error || kitty.Error;

/// Probes the terminal, so the tty must already be in the alternate screen.
pub fn init(
    tty: Tty,
    out: *std.Io.Writer,
    doc: *Document,
    title: []const u8,
    source: ?*Source,
    first_page: u32,
    resume_session: ?program_resume.Session,
) Error!App {
    const size = try tty.size();
    const medium: kitty.Medium = try .probe(tty, out);
    const mouse_units = try tty.probeMouseUnits();
    if (source) |file| {
        // Live reload is a convenience: without the watch the viewer runs
        // as before, and `R` still reloads.
        tty.watch(file.kq) catch {};
    }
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
    for (self.retired.slice()) |id| {
        kitty.delete(self.out, id) catch {};
        self.medium.remove(id);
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
        const reload_ms = try self.reloadDue();
        // Ticks run on a deadline, not only on a quiet timeout: a trackpad
        // can report faster than the frame rate and would otherwise stall
        // the glide until the swipe ends.
        const glide_ms: ?u32 = if (self.gliding()) try self.frameDue() else null;
        const timeout_ms = earliest(glide_ms, reload_ms);
        // Idle: render the pages next to the screen now, so scrolling onto
        // them later does not stall a frame.
        if (timeout_ms == null and self.prefetch_due) try self.prefetch();
        // Once per settled scroll, not once per glide frame.
        if (timeout_ms == null) {
            if (self.resume_session) |*session| try session.update(self.out, self.viewport.page);
        }
        const events = try self.tty.wait(timeout_ms);
        if (events.quit) return .interrupted;
        if (events.resize) {
            try self.resize();
            try self.draw();
        }
        if (events.watched) self.sourceChanged();
        if (events.input) {
            if (try self.readInput()) |exit| return exit;
        }
    }
}

fn earliest(a: ?u32, b: ?u32) ?u32 {
    const first = a orelse return b;
    return @min(first, b orelse first);
}

/// Schedules a reload for a change on disk: at once for a finished PDF,
/// after `reload_quiet_ms` for other files, and later for a PDF still
/// being written.
fn sourceChanged(self: *App) void {
    const source = self.source orelse return;
    switch (source.poll()) {
        .none => return,
        .modified => {},
        // Watching the new file matters more than reloading it: without
        // the watch, its next change would go unseen.
        .replaced => source.reopen() catch return,
    }
    const delay_ms: u64, const quiet = switch (source.completeness()) {
        .complete => .{ 0, false },
        .unknown => .{ reload_quiet_ms, false },
        .incomplete => .{ reload_incomplete_ms, true },
    };
    self.reload = .{ .due_ns = monotonicNs() + delay_ms * std.time.ns_per_ms, .quiet = quiet };
}

/// Reloads if one is due. Returns the milliseconds until a pending one is.
fn reloadDue(self: *App) Error!?u32 {
    const pending = self.reload orelse return null;
    const now = monotonicNs();
    if (now < pending.due_ns) {
        // Rounded up, so the wait does not end just short of the deadline.
        return @intCast(std.math.divCeil(u64, pending.due_ns - now, std.time.ns_per_ms) catch unreachable);
    }
    self.reload = null;
    try self.reloadDocument(pending.quiet);
    return null;
}

/// Opens the file again and shows the new version where the old one was,
/// at the same zoom. On failure keeps the old version, with a notice
/// unless `quiet`.
fn reloadDocument(self: *App, quiet: bool) Error!void {
    const source = self.source orelse {
        if (!quiet) self.notice = .{ .text = "cannot reload: the file could not be opened a second time" };
        return;
    };
    var message: [notice_len_max]u8 = undefined;
    const doc = Document.open(source.path, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpenFailed => {
            if (quiet) return;
            self.say("cannot reload: {s}", .{std.mem.sliceTo(&message, 0)});
            return self.draw();
        },
    };
    const top = self.screenTop();
    // Any notice was about the old version, such as a failed reload.
    self.notice = null;
    // The index's entries and the selection point into the old document.
    if (self.mode == .index) try self.closeOverlay();
    self.index = null;
    self.selection = null;
    self.selection_rects_of = null;
    self.doc.close();
    self.doc.* = doc;
    self.sizes = .{};
    try self.retireImages();
    if (self.library) |*library| library.stale = true;

    self.viewport.page_count = doc.page_count;
    const page = @min(top.page, doc.page_count - 1);
    // A page that shrank past the position keeps its end in view: `layout`
    // clamps it.
    if (!try self.jumpTo(page, if (page == top.page) top.y else 0, "cannot open the page after reloading")) {
        self.viewport.jump(0, 0);
    }
    try self.draw();
}

/// Takes the old document's images out of the cache. Those on screen go to
/// `retired`; the rest are deleted now.
fn retireImages(self: *App) Error!void {
    for (self.retired.slice()) |id| try kitty.delete(self.out, id);
    self.retired = .{};
    const old = self.cache.clear();
    for (old.slice()) |id| {
        if (self.shownImage(id)) self.retired.append(id) else try kitty.delete(self.out, id);
    }
}

fn shownImage(self: *const App, id: kitty.ImageId) bool {
    return showsImage(self.shown[0..self.shown_len], id);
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
    // Room for a burst of mouse reports, about 12 bytes each, in one read.
    var buffer: [4096]u8 = undefined;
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
    // Drawn once per read, not once per key or report: a drag reports every
    // pixel moved and a trackpad many wheel steps. During a glide the next
    // frame draws anyway, and a frame now would show the old position.
    if (self.redraw and !self.gliding()) try self.draw();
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
    self.redraw = true;
}

fn mouse(self: *App, event: input.Mouse) Error!void {
    switch (event.action) {
        .wheel_up, .wheel_down => self.wheel(event.action == .wheel_up),
        .press, .drag, .release => try self.selectText(event),
    }
}

/// Scrolls the page in small steps, or moves the index or list selection.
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
/// extends it within that page, and the release copies its text.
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
    defer text.deinit(self.doc.*);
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
        // Draws by itself.
        .reload => {
            self.reload = null;
            try self.reloadDocument(false);
            return .run;
        },
        else => self.viewport.apply(command),
    }
    self.redraw = true;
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
    self.redraw = true;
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
    const size = self.pageSize(page) catch |err| switch (err) {
        error.PageFailed => {
            self.notice = .{ .text = failed };
            return false;
        },
        else => return err,
    };
    // `draw` gets the same scale for this page, so the offset matches its
    // image. Bounded by the image height, so it fits in a u32.
    const scale = self.viewport.scale(size);
    const y_clamped = @min(y_pt, size.height());
    self.viewport.jump(page, @intFromFloat(y_clamped * scale));
    return true;
}

/// Edits the command line, or runs it on Enter. Only ever sets `redraw`:
/// clearing it would drop a change an earlier key in the same read made.
fn lineKey(self: *App, byte: u8) Error!Next {
    const line = &self.command_line.?;
    switch (input.lineKey(byte)) {
        .ignore => return .run,
        .insert => |printable| if (!line.insert(printable)) return .run,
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
            self.redraw = true;
            return self.runCommand(typed.text());
        },
    }
    self.redraw = true;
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
    if (library.stale) {
        library.document = self.identify(&library.store) orelse return null;
        library.stale = false;
    }
    library.store.load(library.document, &library.bookmarks) catch {
        self.say("cannot read bookmarks: {s}", .{library.store.errorMessage()});
        return null;
    };
    return library;
}

/// Opens the database and finds the document in it.
fn connect(self: *App) ?Library {
    if (self.source == null) {
        self.notice = .{ .text = "bookmarks unavailable: cannot open the file a second time" };
        return null;
    }
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = Store.defaultPath(&path_buffer) catch |err| {
        self.say("bookmarks unavailable: {s}", .{describePathError(err)});
        return null;
    };
    var message: [notice_len_max]u8 = undefined;
    var store = Store.open(path, &message) catch {
        self.say("bookmarks unavailable: {s}", .{std.mem.sliceTo(&message, 0)});
        return null;
    };
    const document = self.identify(&store) orelse {
        store.close();
        return null;
    };
    return .{ .store = store, .document = document };
}

/// Fingerprints the file and finds its document in `store`.
fn identify(self: *App, store: *Store) ?Store.DocumentId {
    const source = self.source.?;
    const print = fingerprint.ofFile(source.fd) catch {
        self.notice = .{ .text = "bookmarks unavailable: cannot read the file" };
        return null;
    };
    return store.resolve(&print, source.path) catch {
        self.say("bookmarks unavailable: {s}", .{store.errorMessage()});
        return null;
    };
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
    self.redraw = true;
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
        // Layout measured the page with `measure`, which also sized its
        // image, so the crop lies within it.
        assert(placement.rect.x + placement.rect.width <= image.width);
        assert(placement.rect.y + placement.rect.height <= image.height);
        try self.out.print("\x1b[{d};{d}H", .{ placement.pane_y / cell.height + 1, placement.pane_x / cell.width + 1 });
        // Placement 1 again, so the terminal moves the image's earlier
        // placement instead of adding one.
        try kitty.place(self.out, image.id, 1, placement.rect, .{ .x = 0, .y = placement.pane_y % cell.height, .z = 0 });
    }
    for (self.shown[0..self.shown_len]) |old| {
        if (!showsImage(next[0..laid.len], old.image.id)) try kitty.unplace(self.out, old.image.id, 1);
    }
    // The new document's pages are placed, so the old ones can go.
    for (self.retired.slice()) |id| try kitty.delete(self.out, id);
    self.retired = .{};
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

/// Covers the selected text, if its page is on screen. The last frame's
/// placements are moved rather than removed and added again, and only the
/// ones left over are removed.
fn drawHighlight(self: *App) Error!void {
    const selection = self.selection orelse return self.clearHighlight();
    const shown = self.shownPage(selection.page) orelse return self.clearHighlight();
    const rects = self.selectionRects(selection) catch |err| switch (err) {
        error.TextFailed => {
            self.selection = null;
            self.notice = .{ .text = text_failed };
            return self.clearHighlight();
        },
    };
    var placement: u32 = 1;
    for (rects) |rect| {
        const pane = shown.placement.paneRect(imageRect(rect, shown.image)) orelse continue;
        if (!self.highlight_sent) {
            try highlight.transmit(self.out, self.medium);
            self.highlight_sent = true;
        }
        placement = try highlight.place(self.out, pane, self.viewport.cell.width, self.viewport.cell.height, placement);
    }
    if (placement == 1) return self.clearHighlight();
    var stale = self.highlight_placed;
    while (stale >= placement) : (stale -= 1) try kitty.unplace(self.out, .highlight, stale);
    self.highlight_placed = placement - 1;
}

fn clearHighlight(self: *App) Error!void {
    if (self.highlight_placed == 0) return;
    try kitty.unplaceAll(self.out, .highlight);
    self.highlight_placed = 0;
}

/// `selection`'s rectangles, from `selection_rects` while it has not
/// changed since they were found.
fn selectionRects(self: *App, selection: Selection) Document.TextError![]const Document.Rect {
    if (self.selection_rects_of) |cached| {
        if (cached.page == selection.page and
            std.meta.eql(cached.anchor, selection.anchor) and
            std.meta.eql(cached.head, selection.head))
        {
            return self.selection_rects[0..self.selection_rects_len];
        }
    }
    self.selection_rects_of = null;
    const found = try self.doc.highlight(selection.page, selection.anchor, selection.head, &self.selection_rects);
    self.selection_rects_len = found.len;
    self.selection_rects_of = selection;
    return found;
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
    for (self.shown[0..self.shown_len]) |shown| try kitty.unplace(self.out, shown.image.id, 1);
    self.shown_len = 0;
}

/// One entry per row above the status line.
fn drawIndex(self: *App) Error!void {
    const index = &self.index.?;
    const rows = try self.beginOverlay();
    index.scrollIntoView(rows);
    var entry: ?usize = index.top;
    for (1..rows + 1) |row| {
        try self.out.print("\x1b[{d};1H\x1b[2K", .{row});
        const current = entry orelse continue;
        const item = index.items[current];
        const marker = if (!index.hasChildren(current)) "  " else if (index.isExpanded(current)) "\u{25be} " else "\u{25b8} ";
        const page: ?u32 = if (item.page < 0) null else @intCast(item.page);
        try self.drawRow(current == index.selected, @intCast(item.depth), marker, std.mem.span(item.title), page);
        entry = index.nextVisible(current);
    }
    try self.out.writeAll("\x1b[?7h");
}

/// One bookmark per row above the status line.
fn drawList(self: *App) Error!void {
    const items = self.library.?.bookmarks.slice();
    const rows = try self.beginOverlay();
    self.list.scrollIntoView(rows);
    for (1..rows + 1) |row| {
        try self.out.print("\x1b[{d};1H\x1b[2K", .{row});
        const index = self.list.top + row - 1;
        if (index >= items.len) continue;
        try self.drawRow(index == self.list.selected, 0, "  ", items[index].name(), items[index].page);
    }
    try self.out.writeAll("\x1b[?7h");
}

/// Hides the page for the index or the bookmark list, and turns autowrap
/// off so a title with wide characters cannot spill onto the next row.
/// The caller turns it back on. Returns the rows above the status line.
fn beginOverlay(self: *App) Error!usize {
    try self.hidePage();
    try self.out.writeAll("\x1b[?7l");
    return self.size.rows - 1;
}

/// An overlay row: `depth` two-column indents, `marker`, `text`, and the
/// 1-based number of `page` at the right edge. Reverse video if selected.
fn drawRow(self: *App, selected: bool, depth: usize, marker: []const u8, text: []const u8, page: ?u32) Error!void {
    var label_buffer: [16]u8 = undefined;
    const label = if (page) |index| std.fmt.bufPrint(&label_buffer, "{d}", .{@as(u64, index) + 1}) catch
        unreachable // A u32 has at most 10 digits.
    else "";
    var line: Line = .{ .out = self.out, .columns = self.size.cols };
    if (selected) try self.out.writeAll("\x1b[7m");
    for (0..depth) |_| try line.write("  ", line.columns);
    try line.write(marker, line.columns);
    // One column stays free between the text and the page number.
    try line.write(text, line.columns -| (label.len + 1));
    try line.padTo(label.len);
    try line.write(label, line.columns);
    if (selected) try self.out.writeAll("\x1b[27m");
}

/// `page`'s image at the current zoom, rendered and transmitted first if
/// the terminal does not have it.
fn pageImage(self: *App, page: u32) Error!PageCache.Entry {
    const measured = try self.measure(page, self.viewport.zoom);
    if (self.cache.get(page, measured.scale)) |entry| return entry;

    const size = measured.size;
    // MuPDF draws straight into the object the terminal reads.
    var upload: kitty.Upload = try .begin(self.medium, self.cache.newId(), size.width, size.height, .rgb);
    errdefer upload.cancel();
    try self.doc.render(page, measured.scale, upload.pixels, size);
    const entry, const evicted = self.cache.insert(upload.id, page, measured.scale, size.width, size.height);
    // An evicted image that was on screen is either placed again this
    // frame or unplaced after it; unplacing a deleted image is harmless.
    for (evicted.slice()) |id| try kitty.delete(self.out, id);
    try upload.send(self.out, .quiet);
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
    const measured = self.measure(page, self.viewport.zoom) catch |err| switch (err) {
        error.PageFailed => return,
        else => return err,
    };
    if (self.cache.contains(page, measured.scale)) return;
    if (!self.cache.canHold(measured.size.bytes())) return;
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
        return (try self.app.measure(page, self.zoom)).size;
    }
};

fn pageSizes(self: *App) PageSizes {
    return .{ .app = self, .zoom = self.viewport.zoom };
}

/// A page's render scale and the size of its image at that scale.
const Measured = struct {
    scale: f32,
    size: Viewport.Size,
};

/// `page`'s render scale at `zoom`, and its image size at that scale,
/// without rendering it.
fn measure(self: *App, page: u32, zoom: f32) Error!Measured {
    const entry = try self.sizeEntry(page);
    const scale = Viewport.scaleOf(zoom, self.viewport.area.width, entry.points);
    if (entry.scale != scale) {
        entry.pixels = try Document.imageSize(entry.points, scale);
        entry.scale = scale;
    }
    return .{ .scale = scale, .size = entry.pixels };
}

fn pageSize(self: *App, page: u32) Error!Document.PageSize {
    return (try self.sizeEntry(page)).points;
}

fn sizeEntry(self: *App, page: u32) Error!*SizeCache.Entry {
    return self.sizes.find(page) orelse self.sizes.add(page, try self.doc.pageSize(page));
}

/// Sizes of the pages around the screen. A frame asks for each several
/// times, and MuPDF loads the page to measure it.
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
    const entry = cache.add(3, .init(10, 20));
    try std.testing.expectEqual(entry, cache.find(3).?);
    try std.testing.expectEqual(0, entry.scale);
    // Full, the oldest goes first, round robin.
    for (0..SizeCache.capacity) |page| _ = cache.add(@intCast(100 + page), .init(1, 1));
    try std.testing.expectEqual(null, cache.find(3));
    try std.testing.expectEqual(SizeCache.capacity, cache.len);
    try std.testing.expect(cache.find(100 + SizeCache.capacity - 1) != null);
    _ = cache.add(7, .init(1, 1));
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
        try line.write(Line.tail(command_line.text(), room), room);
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
