const std = @import("std");
const ansi = @import("ansi.zig");
const layout = @import("layout.zig");
const snapshot = @import("snapshot.zig");
const quote = @import("tmux/quote.zig");
const control = @import("tmux/control.zig");
const cli = @import("tmux/cli.zig");

pub const PaneView = struct { pane_id: []const u8, geom: layout.PaneGeom, content: ansi.Parsed, focus: bool };

pub const Mode = enum { live, frozen };

pub const history_lines = 5000;

// panes a preview draws and moves focus between
pub const max_views = 64;

/// Captures pane text over a control connection.
pub const ControlSource = struct {
    ctl: *control.Control,

    /// Caller frees. With history, includes up to `history_lines` lines above the visible area.
    pub fn capture(self: ControlSource, gpa: std.mem.Allocator, pane_id: []const u8, history: bool) ![]u8 {
        const start = std.fmt.comptimePrint("-{d}", .{history_lines});
        const args: []const []const u8 = if (history)
            &.{ "capture-pane", "-e", "-p", "-S", start, "-t", pane_id }
        else
            &.{ "capture-pane", "-e", "-p", "-t", pane_id };
        const line = try quote.join(gpa, args);
        defer gpa.free(line);
        const r = try self.ctl.command(line);
        defer self.ctl.freeReply(r);
        if (!r.ok) return error.CaptureFailed;
        return gpa.dupe(u8, r.body);
    }
};

/// Live panes of the target window, or one frozen capture of its focus pane scrolled up by `offset` lines.
pub const Preview = struct {
    gpa: std.mem.Allocator,
    has_target: bool = false,
    window_id: std.ArrayList(u8) = .empty,
    focus_id: std.ArrayList(u8) = .empty,
    // the selected row's pane; focus_id moves off it with M-arrows or the mouse
    row_focus_id: std.ArrayList(u8) = .empty,
    window_w: u16 = 0,
    window_h: u16 = 0,
    views: std.ArrayList(PaneView) = .empty,
    // pane ids of the views, so they outlive the snapshot they came from
    ids: std.heap.ArenaAllocator,
    frozen: ?ansi.Parsed = null,
    scrolled: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Preview {
        return .{ .gpa = gpa, .ids = .init(gpa) };
    }

    pub fn deinit(self: *Preview) void {
        self.clearViews();
        self.views.deinit(self.gpa);
        self.ids.deinit();
        self.goLive();
        self.window_id.deinit(self.gpa);
        self.focus_id.deinit(self.gpa);
        self.row_focus_id.deinit(self.gpa);
        self.* = undefined;
    }

    /// Returns true when the target changed, which drops the panes, any frozen capture and any moved focus.
    pub fn setTarget(self: *Preview, window_id: ?[]const u8, focus_pane_id: []const u8) !bool {
        if (window_id) |w| {
            if (self.has_target and std.mem.eql(u8, w, self.window_id.items) and std.mem.eql(u8, focus_pane_id, self.row_focus_id.items)) return false;
        } else if (!self.has_target) return false;

        self.clearViews();
        self.goLive();
        self.has_target = false;
        self.window_id.clearRetainingCapacity();
        self.focus_id.clearRetainingCapacity();
        self.row_focus_id.clearRetainingCapacity();
        const w = window_id orelse return true;
        try self.window_id.appendSlice(self.gpa, w);
        try self.focus_id.appendSlice(self.gpa, focus_pane_id);
        try self.row_focus_id.appendSlice(self.gpa, focus_pane_id);
        self.has_target = true;
        return true;
    }

    pub fn focusId(self: *const Preview) []const u8 {
        return self.focus_id.items;
    }

    /// True after the focus moved off the selected row's own pane.
    pub fn focusOverridden(self: *const Preview) bool {
        return !std.mem.eql(u8, self.focus_id.items, self.row_focus_id.items);
    }

    /// Focuses a shown pane, going live; false when it is already focused or not shown.
    pub fn focusPane(self: *Preview, pane_id: []const u8) !bool {
        if (std.mem.eql(u8, pane_id, self.focus_id.items) or !self.hasView(pane_id)) return false;
        try self.setFocus(pane_id);
        self.goLive();
        return true;
    }

    /// Focuses the shown pane next to the focused one, going live; false when there is none.
    pub fn focusDirection(self: *Preview, dir: layout.Direction) !bool {
        var geoms: [max_views]layout.PaneGeom = undefined;
        const views = self.views.items[0..@min(self.views.items.len, max_views)];
        var from: ?usize = null;
        for (views, geoms[0..views.len], 0..) |v, *g, i| {
            g.* = v.geom;
            if (v.focus) from = i;
        }
        const next = layout.neighbor(geoms[0..views.len], from orelse return false, dir) orelse return false;
        return self.focusPane(views[next].pane_id);
    }

    fn setFocus(self: *Preview, pane_id: []const u8) !void {
        self.focus_id.clearRetainingCapacity();
        try self.focus_id.appendSlice(self.gpa, pane_id);
        for (self.views.items) |*v| v.focus = std.mem.eql(u8, v.pane_id, pane_id);
    }

    pub fn mode(self: *const Preview) Mode {
        return if (self.frozen == null) .live else .frozen;
    }

    pub fn panes(self: *const Preview) []const PaneView {
        return self.views.items;
    }

    pub fn windowSize(self: *const Preview) struct { w: u16, h: u16 } {
        return .{ .w = self.window_w, .h = self.window_h };
    }

    /// Lines of the frozen capture, oldest first.
    pub fn frozenLines(self: *const Preview) []const ansi.Line {
        const f = self.frozen orelse return &.{};
        return f.lines;
    }

    /// Lines scrolled up from the bottom of the frozen capture.
    pub fn offset(self: *const Preview) usize {
        return self.scrolled;
    }

    /// Recaptures every visible pane of the target window; does nothing while frozen.
    pub fn refreshLive(self: *Preview, source: anytype, rows: []const snapshot.PaneRow) !void {
        if (self.frozen != null) return;
        self.clearViews();
        if (!self.has_target) return;
        const a = self.ids.allocator();
        for (rows) |r| {
            if (!std.mem.eql(u8, r.window_id, self.window_id.items)) continue;
            // tmux still lists the panes a zoom hides, at their old geometry
            if (r.window_zoomed and !r.pane_active) continue;
            // a window linked into several sessions is listed once per session
            if (self.hasView(r.pane_id)) continue;
            const bytes = try source.capture(self.gpa, r.pane_id, false);
            defer self.gpa.free(bytes);
            var content = try ansi.parse(self.gpa, bytes);
            errdefer content.deinit();
            try self.views.append(self.gpa, .{
                .pane_id = try a.dupe(u8, r.pane_id),
                .geom = if (r.window_zoomed)
                    .{ .left = 0, .top = 0, .width = r.window_width, .height = r.window_height }
                else
                    .{ .left = r.pane_left, .top = r.pane_top, .width = r.pane_width, .height = r.pane_height },
                .content = content,
                .focus = std.mem.eql(u8, r.pane_id, self.focus_id.items),
            });
            self.window_w = r.window_width;
            self.window_h = r.window_height;
        }
        // a moved focus whose pane closed falls back to the row's pane
        if (self.focusOverridden() and !self.hasView(self.focus_id.items)) {
            const row_focus = try self.gpa.dupe(u8, self.row_focus_id.items);
            defer self.gpa.free(row_focus);
            try self.setFocus(row_focus);
        }
    }

    /// Scrolls up, freezing a history capture of the focus pane first when live.
    pub fn scrollUp(self: *Preview, source: anytype, lines: usize, view_rows: u16) !void {
        if (self.frozen == null) {
            if (!self.has_target) return;
            const bytes = try source.capture(self.gpa, self.focus_id.items, true);
            defer self.gpa.free(bytes);
            self.frozen = try ansi.parse(self.gpa, bytes);
            self.scrolled = 0;
        }
        const max = self.frozenLines().len -| view_rows;
        self.scrolled = @min(self.scrolled +| lines, max);
        if (self.scrolled == 0) self.goLive();
    }

    /// Scrolls down, going live at the bottom.
    pub fn scrollDown(self: *Preview, lines: usize) void {
        self.scrolled -|= lines;
        if (self.scrolled == 0) self.goLive();
    }

    pub fn goLive(self: *Preview) void {
        if (self.frozen) |*f| f.deinit();
        self.frozen = null;
        self.scrolled = 0;
    }

    fn hasView(self: *const Preview, pane_id: []const u8) bool {
        for (self.views.items) |v| {
            if (std.mem.eql(u8, v.pane_id, pane_id)) return true;
        }
        return false;
    }

    fn clearViews(self: *Preview) void {
        for (self.views.items) |*v| v.content.deinit();
        self.views.clearRetainingCapacity();
        _ = self.ids.reset(.retain_capacity);
    }
};

const testing = std.testing;

fn testRow(window_id: []const u8, pane_id: []const u8, left: u16, width: u16) snapshot.PaneRow {
    return .{
        .session_id = "$1",
        .session_name = "alpha",
        .session_role = "",
        .window_id = window_id,
        .window_index = 0,
        .window_name = "main",
        .window_active = true,
        .window_width = 81,
        .window_height = 24,
        .window_zoomed = false,
        .pane_id = pane_id,
        .pane_index = 0,
        .pane_active = true,
        .pane_left = left,
        .pane_top = 0,
        .pane_width = width,
        .pane_height = 24,
        .current_command = "bash",
        .agent_state = "",
        .agent_since = 0,
        .agent_kind = "",
        .agent_msg = "",
        .pane_title = "",
    };
}

/// Answers captures with numbered lines and records what was asked.
const FakeSource = struct {
    visible: usize = 3,
    history: usize = 100,
    calls: [8]struct { pane: [8]u8, len: usize, history: bool } = undefined,
    n: usize = 0,

    fn capture(self: *FakeSource, gpa: std.mem.Allocator, pane_id: []const u8, history: bool) ![]u8 {
        self.calls[self.n] = .{ .pane = undefined, .len = pane_id.len, .history = history };
        @memcpy(self.calls[self.n].pane[0..pane_id.len], pane_id);
        self.n += 1;
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const count = if (history) self.history else self.visible;
        for (0..count) |i| try out.writer.print("{s} line {d}\n", .{ pane_id, i });
        return out.toOwnedSlice();
    }

    fn call(self: *const FakeSource, i: usize) []const u8 {
        return self.calls[i].pane[0..self.calls[i].len];
    }
};

fn firstText(line: ansi.Line) []const u8 {
    return if (line.runs.len == 0) "" else line.runs[0].text;
}

const fixture_rows = [_]snapshot.PaneRow{
    testRow("@1", "%1", 0, 40),
    testRow("@2", "%5", 0, 81),
    testRow("@1", "%2", 41, 40),
};

test "refreshLive captures every pane of the target window" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    try testing.expect(try p.setTarget("@1", "%2"));
    try p.refreshLive(&src, &fixture_rows);

    try testing.expectEqual(2, src.n);
    try testing.expectEqualStrings("%1", src.call(0));
    try testing.expectEqualStrings("%2", src.call(1));
    try testing.expect(!src.calls[0].history);

    const views = p.panes();
    try testing.expectEqual(2, views.len);
    try testing.expectEqualStrings("%1", views[0].pane_id);
    try testing.expect(!views[0].focus);
    try testing.expectEqual(layout.PaneGeom{ .left = 41, .top = 0, .width = 40, .height = 24 }, views[1].geom);
    try testing.expect(views[1].focus);
    try testing.expectEqual(3, views[1].content.lines.len);
    try testing.expectEqualStrings("%2 line 2", firstText(views[1].content.lines[2]));
    try testing.expectEqual(81, p.windowSize().w);
    try testing.expectEqual(24, p.windowSize().h);

    // the next refresh replaces the views
    src.visible = 1;
    try p.refreshLive(&src, &fixture_rows);
    try testing.expectEqual(1, p.panes()[0].content.lines.len);
}

fn zoomedRow(pane_id: []const u8, active: bool, left: u16, width: u16) snapshot.PaneRow {
    var r = testRow("@3", pane_id, left, width);
    r.window_zoomed = true;
    r.pane_active = active;
    r.pane_height = if (active) 24 else 12;
    return r;
}

// as tmux 3.8 lists it: the zoomed pane at full size, the hidden ones where they were before the zoom
const zoomed_rows = [_]snapshot.PaneRow{
    zoomedRow("%6", false, 0, 40),
    zoomedRow("%7", true, 0, 81),
    zoomedRow("%8", false, 41, 40),
};

test "a zoomed window shows only its active pane, at full window size" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@3", "%7");
    try p.refreshLive(&src, &zoomed_rows);
    try testing.expectEqual(1, src.n);
    try testing.expectEqualStrings("%7", src.call(0));
    try testing.expectEqual(1, p.panes().len);
    try testing.expectEqual(layout.PaneGeom{ .left = 0, .top = 0, .width = 81, .height = 24 }, p.panes()[0].geom);
    try testing.expect(p.panes()[0].focus);

    // an agent hidden behind the zoom is not drawn, but scrolling still freezes its history
    _ = try p.setTarget("@3", "%8");
    try p.refreshLive(&src, &zoomed_rows);
    try testing.expectEqual(1, p.panes().len);
    try testing.expectEqualStrings("%7", p.panes()[0].pane_id);
    try testing.expect(!p.panes()[0].focus);
    try p.scrollUp(&src, 5, 10);
    try testing.expectEqualStrings("%8", src.call(src.n - 1));
}

test "a window listed under two sessions is captured once" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    var grouped = fixture_rows ++ fixture_rows;
    for (grouped[fixture_rows.len..]) |*r| r.session_id = "$2";
    _ = try p.setTarget("@1", "%2");
    try p.refreshLive(&src, &grouped);
    try testing.expectEqual(2, src.n);
    try testing.expectEqual(2, p.panes().len);
}

test "no target means no panes" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    try testing.expect(try p.setTarget(null, ""));
    try p.refreshLive(&src, &fixture_rows);
    try testing.expectEqual(0, p.panes().len);
    try testing.expectEqual(2, src.n);
}

test "scrolling up freezes the focus pane's history and clamps the offset" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%2");
    try p.scrollUp(&src, 30, 20);
    try testing.expectEqual(Mode.frozen, p.mode());
    try testing.expectEqualStrings("%2", src.call(0));
    try testing.expect(src.calls[0].history);
    try testing.expectEqual(100, p.frozenLines().len);
    try testing.expectEqual(30, p.offset());

    try p.scrollUp(&src, 1000, 20);
    try testing.expectEqual(80, p.offset());
    try testing.expectEqual(1, src.n);

    // a smaller view leaves more history above it
    try p.scrollUp(&src, 1000, 10);
    try testing.expectEqual(90, p.offset());

    p.scrollDown(40);
    try testing.expectEqual(Mode.frozen, p.mode());
    try testing.expectEqual(50, p.offset());

    // live refreshes stop while frozen
    try p.refreshLive(&src, &fixture_rows);
    try testing.expectEqual(1, src.n);

    p.scrollDown(100);
    try testing.expectEqual(Mode.live, p.mode());
    try testing.expectEqual(0, p.offset());
    try testing.expectEqual(0, p.frozenLines().len);
}

test "history no taller than the view stays live" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{ .history = 20 };
    _ = try p.setTarget("@1", "%1");
    try p.scrollUp(&src, 5, 20);
    try testing.expectEqual(Mode.live, p.mode());
    try testing.expectEqual(0, p.offset());
}

test "End and a new selection return to live" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.scrollUp(&src, 5, 20);
    p.goLive();
    try testing.expectEqual(Mode.live, p.mode());

    try p.scrollUp(&src, 5, 20);
    try testing.expect(!try p.setTarget("@1", "%1"));
    try testing.expectEqual(Mode.frozen, p.mode());
    try testing.expect(try p.setTarget("@1", "%2"));
    try testing.expectEqual(Mode.live, p.mode());

    try p.scrollUp(&src, 5, 20);
    try testing.expect(try p.setTarget("@2", "%5"));
    try testing.expectEqual(Mode.live, p.mode());
    try testing.expectEqual(0, p.offset());
}

test "a target change drops the old window's panes" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    try testing.expect(try p.setTarget("@2", "%5"));
    try testing.expectEqual(0, p.panes().len);
    try p.refreshLive(&src, &fixture_rows);
    try testing.expectEqual(1, p.panes().len);
    try testing.expectEqualStrings("%5", p.panes()[0].pane_id);
}

test "ControlSource captures visible text and history from tmux" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    {
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "new-session", "-d", "-s", "v1.2", "-x", "40", "-y", "5", "printf 'l%d\\n' $(seq 1 30); sleep 100" });
        r.deinit(testing.allocator);
    }
    var c = try control.Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    const src: ControlSource = .{ .ctl = &c };

    const id_reply = try c.command("display -p -t 'v1.2:' '#{pane_id}'");
    defer c.freeReply(id_reply);
    var visible: []u8 = &.{};
    defer testing.allocator.free(visible);
    for (0..50) |_| {
        testing.allocator.free(visible);
        visible = try src.capture(testing.allocator, id_reply.body, false);
        if (std.mem.indexOf(u8, visible, "l30") != null) break;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    // the reply body drops the newline after the last row
    try testing.expectEqual(5, std.mem.count(u8, visible, "\n") + 1);
    try testing.expect(std.mem.indexOf(u8, visible, "l30") != null);
    try testing.expect(std.mem.indexOf(u8, visible, "l1\n") == null);

    const all = try src.capture(testing.allocator, id_reply.body, true);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.startsWith(u8, all, "l1\n"));

    try testing.expectError(error.CaptureFailed, src.capture(testing.allocator, "%999", false));
}

test "focus moves to a neighbouring pane and survives list refreshes" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    try testing.expect(!p.focusOverridden());

    try testing.expect(try p.focusDirection(.right));
    try testing.expectEqualStrings("%2", p.focusId());
    try testing.expect(p.focusOverridden());
    try testing.expect(!p.panes()[0].focus);
    try testing.expect(p.panes()[1].focus);
    // nothing further right
    try testing.expect(!try p.focusDirection(.right));

    // the list refresh re-sets the same target every tick
    try testing.expect(!try p.setTarget("@1", "%1"));
    try p.refreshLive(&src, &fixture_rows);
    try testing.expectEqualStrings("%2", p.focusId());
    try testing.expect(p.panes()[1].focus);

    try p.scrollUp(&src, 5, 10);
    try testing.expectEqualStrings("%2", src.call(src.n - 1));
    try testing.expect(src.calls[src.n - 1].history);
}

test "focusPane picks a shown pane and ignores the focused or unknown ones" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    try testing.expect(!try p.focusPane("%1"));
    try testing.expect(!try p.focusPane("%5"));
    try testing.expect(try p.focusPane("%2"));
    try testing.expectEqualStrings("%2", p.focusId());
    // focusing the row's own pane again clears the override
    try testing.expect(try p.focusPane("%1"));
    try testing.expect(!p.focusOverridden());
}

test "focusing another pane while frozen goes live" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    try p.scrollUp(&src, 5, 10);
    try testing.expectEqual(Mode.frozen, p.mode());
    try testing.expect(try p.focusPane("%2"));
    try testing.expectEqual(Mode.live, p.mode());
}

test "a new target or a closed pane drops the focus override" {
    var p = Preview.init(testing.allocator);
    defer p.deinit();
    var src: FakeSource = .{};
    _ = try p.setTarget("@1", "%1");
    try p.refreshLive(&src, &fixture_rows);
    _ = try p.focusPane("%2");

    const without_2 = [_]snapshot.PaneRow{ fixture_rows[0], fixture_rows[1] };
    try p.refreshLive(&src, &without_2);
    try testing.expectEqualStrings("%1", p.focusId());
    try testing.expect(!p.focusOverridden());
    try testing.expect(p.panes()[0].focus);

    try p.refreshLive(&src, &fixture_rows);
    _ = try p.focusPane("%2");
    try testing.expect(try p.setTarget("@2", "%5"));
    try testing.expectEqualStrings("%5", p.focusId());
    try testing.expect(!p.focusOverridden());
}
