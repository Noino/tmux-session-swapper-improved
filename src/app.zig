const std = @import("std");
const match = @import("match.zig");
const snapshot = @import("snapshot.zig");
const attention = @import("attention.zig");
const layout = @import("layout.zig");

pub const Key = union(enum) { char: u21, backspace, up, down, enter, esc, page_up, page_down, end, ctrl: u8, alt: u8, focus: layout.Direction };

pub const SessionRef = struct { id: []const u8, name: []const u8 };

pub const Target = struct { session: SessionRef, window_id: []const u8, window_name: []const u8, pane_id: []const u8, agent: bool };

/// Session list order while the query is empty: tmux's own, or most recently worked first.
pub const Sort = enum { name, recent };

pub const Action = union(enum) { none, quit, switch_to: Target, rm: SessionRef, rm_force: SessionRef, kill: SessionRef, scroll_up, scroll_down, go_live, focus: layout.Direction, sort: Sort };

pub const RowKind = enum { header_needs, header_done, queue, separator, session };

/// Index points into queue() or sessionsView() by kind, positions are the matched byte offsets of its label
pub const Row = struct { kind: RowKind, index: usize, positions: []const u16 };

pub const PromptKind = enum { force_rm, kill };

pub const Prompt = struct { kind: PromptKind, session: SessionRef };

/// Queue rows match against `<session_name> › <window_name>`.
pub const queue_label_separator = " › ";

pub const Model = struct {
    gpa: std.mem.Allocator,
    current_session_id: []u8,
    // borrowed from the caller's snapshot
    pane_rows: []const snapshot.PaneRow = &.{},
    all_queue: []attention.QueueItem = &.{},
    all_sessions: []attention.SessionInfo = &.{},
    // rebuilt on every snapshot and query change
    view_arena: std.heap.ArenaAllocator,
    queue_view: []const attention.QueueItem = &.{},
    sessions_view: []const attention.SessionInfo = &.{},
    row_list: []const Row = &.{},
    selected: ?usize = null,
    // owned copies of the selection's pane or session id and its session id, so they outlive the snapshot
    selected_kind: RowKind = .session,
    selected_id: std.ArrayList(u8) = .empty,
    selected_session: std.ArrayList(u8) = .empty,
    // a refresh moved the selection to another session since the user last moved it
    jumped: bool = false,
    query_text: std.ArrayList(u8) = .empty,
    prompt_kind: ?PromptKind = null,
    prompt_id: std.ArrayList(u8) = .empty,
    prompt_name: std.ArrayList(u8) = .empty,
    status_text: std.ArrayList(u8) = .empty,
    sort: Sort = .name,

    pub fn init(gpa: std.mem.Allocator, current_session_id: []const u8) !Model {
        return .{
            .gpa = gpa,
            .current_session_id = try gpa.dupe(u8, current_session_id),
            .view_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Model) void {
        self.gpa.free(self.current_session_id);
        self.gpa.free(self.all_queue);
        attention.freeSessions(self.gpa, self.all_sessions);
        self.view_arena.deinit();
        self.selected_id.deinit(self.gpa);
        self.selected_session.deinit(self.gpa);
        self.query_text.deinit(self.gpa);
        self.prompt_id.deinit(self.gpa);
        self.prompt_name.deinit(self.gpa);
        self.status_text.deinit(self.gpa);
        self.* = undefined;
    }

    /// Borrows from snap until the next setSnapshot or deinit, and keeps the selected item when it still exists.
    /// A vanished agent row hands the selection to its session's row. On error the model holds no rows.
    pub fn setSnapshot(self: *Model, snap: *const snapshot.Snapshot) !void {
        // the caller frees snap when this fails, so nothing may keep pointing into it
        errdefer self.forgetSnapshot();
        {
            const new_queue = try attention.buildQueue(self.gpa, snap.rows);
            errdefer self.gpa.free(new_queue);
            const new_sessions = try attention.sessions(self.gpa, snap.rows);
            self.gpa.free(self.all_queue);
            attention.freeSessions(self.gpa, self.all_sessions);
            self.all_queue = new_queue;
            self.all_sessions = new_sessions;
            self.pane_rows = snap.rows;
        }

        const old = self.selected;
        try self.rebuild();
        const pos = old orelse return self.selectDefault();
        if (self.findSelected()) |i| return self.select(i);
        if (self.findSessionRow(self.selected_session.items)) |i| return self.select(i);
        const next = self.nearestSelectable(pos);
        const moved = if (next) |i| !std.mem.eql(u8, self.rowSession(self.row_list[i]), self.selected_session.items) else false;
        try self.select(next);
        if (moved) self.jumped = true;
    }

    /// Session refs and targets in the result stay valid until the next handleKey or setSnapshot.
    pub fn handleKey(self: *Model, key: Key) !Action {
        if (self.prompt_kind) |kind| {
            self.prompt_kind = null;
            const yes = switch (key) {
                .char => |c| c == 'y' or c == 'Y',
                else => false,
            };
            if (!yes) return .none;
            const ref: SessionRef = .{ .id = self.prompt_id.items, .name = self.prompt_name.items };
            return switch (kind) {
                .force_rm => .{ .rm_force = ref },
                .kill => .{ .kill = ref },
            };
        }
        switch (key) {
            .char => |c| try self.insert(c),
            .backspace => try self.backspace(),
            .up => try self.move(.up),
            .down => try self.move(.down),
            .enter => return if (self.target()) |t| .{ .switch_to = t } else .none,
            .esc => return .quit,
            .page_up => return .scroll_up,
            .page_down => return .scroll_down,
            .end => return .go_live,
            .focus => |d| return .{ .focus = d },
            .ctrl => |c| switch (std.ascii.toLower(c)) {
                'c', 'g' => return .quit,
                'u' => try self.setQueryLen(0),
                'w' => try self.setQueryLen(lastWordStart(self.query_text.items)),
                'p', 'k' => try self.move(.up),
                'n', 'j' => try self.move(.down),
                else => {},
            },
            .alt => |c| switch (c) {
                'd' => {
                    const t = self.target() orelse return .none;
                    if (!self.jumped) return .{ .rm = t.session };
                    // M-d has no prompt, so a press meant for the row that vanished must not hit its neighbour
                    self.jumped = false;
                    try self.setStatusParts(&.{ "selection moved to ", t.session.name, " · press M-d again to remove it" });
                },
                'D' => try self.openPrompt(.force_rm),
                'x' => try self.openPrompt(.kill),
                's' => {
                    try self.setSort(if (self.sort == .name) .recent else .name);
                    return .{ .sort = self.sort };
                },
                else => {},
            },
        }
        return .none;
    }

    /// Valid until the next handleKey or setSnapshot.
    pub fn rows(self: *const Model) []const Row {
        return self.row_list;
    }

    pub fn selectedRow(self: *const Model) ?usize {
        return self.selected;
    }

    /// The preview target of the selection.
    pub fn target(self: *const Model) ?Target {
        const row = self.row_list[self.selected orelse return null];
        return switch (row.kind) {
            .queue => targetOf(self.pane_rows[self.queue_view[row.index].row], true),
            .session => targetOf(self.activePane(self.sessions_view[row.index].session_id) orelse return null, false),
            .header_needs, .header_done, .separator => null,
        };
    }

    /// The queue items that match the query, in attention order.
    pub fn queue(self: *const Model) []const attention.QueueItem {
        return self.queue_view;
    }

    /// The sessions that match the query: in sort order when it is empty, best score first otherwise.
    pub fn sessionsView(self: *const Model) []const attention.SessionInfo {
        return self.sessions_view;
    }

    pub fn sessionTotal(self: *const Model) usize {
        return self.all_sessions.len;
    }

    pub fn query(self: *const Model) []const u8 {
        return self.query_text.items;
    }

    pub fn prompt(self: *const Model) ?Prompt {
        const kind = self.prompt_kind orelse return null;
        return .{ .kind = kind, .session = .{ .id = self.prompt_id.items, .name = self.prompt_name.items } };
    }

    /// Reorders the session rows and keeps the selected item.
    pub fn setSort(self: *Model, sort: Sort) !void {
        self.sort = sort;
        const had_selection = self.selected != null;
        try self.rebuild();
        if (had_selection) {
            if (self.findSelected()) |i| return self.select(i);
        }
        try self.selectDefault();
    }

    pub fn setStatus(self: *Model, msg: []const u8) !void {
        try self.setStatusParts(&.{msg});
    }

    pub fn setStatusParts(self: *Model, parts: []const []const u8) !void {
        self.status_text.clearRetainingCapacity();
        for (parts) |part| try self.status_text.appendSlice(self.gpa, part);
    }

    pub fn status(self: *const Model) []const u8 {
        return self.status_text.items;
    }

    fn rebuild(self: *Model) !void {
        // left empty if an allocation below fails
        self.row_list = &.{};
        self.queue_view = &.{};
        self.sessions_view = &.{};
        self.selected = null;
        _ = self.view_arena.reset(.retain_capacity);
        const a = self.view_arena.allocator();
        const q = self.query_text.items;
        var positions: [match.max_positions]u16 = undefined;

        var queue_items: std.ArrayList(attention.QueueItem) = .empty;
        var queue_positions: std.ArrayList([]const u16) = .empty;
        var label: std.ArrayList(u8) = .empty;
        for (self.all_queue) |item| {
            const pane = self.pane_rows[item.row];
            label.clearRetainingCapacity();
            try label.appendSlice(a, pane.session_name);
            try label.appendSlice(a, queue_label_separator);
            try label.appendSlice(a, pane.window_name);
            const r = match.match(q, label.items, &positions) orelse continue;
            try queue_items.append(a, item);
            try queue_positions.append(a, try a.dupe(u16, positions[0..r.n]));
        }

        var matches: std.ArrayList(SessionMatch) = .empty;
        for (self.all_sessions, 0..) |info, i| {
            const r = match.match(q, info.session_name, &positions) orelse continue;
            try matches.append(a, .{ .info = info, .score = r.score, .order = i, .positions = try a.dupe(u16, positions[0..r.n]) });
        }
        if (self.sort == .recent) {
            std.mem.sort(SessionMatch, matches.items, {}, SessionMatch.newer);
            // so equal scores keep the recent order while filtering
            for (matches.items, 0..) |*sm, i| sm.order = i;
        }
        if (q.len > 0) std.mem.sort(SessionMatch, matches.items, {}, SessionMatch.better);
        const sessions_view = try a.alloc(attention.SessionInfo, matches.items.len);
        for (matches.items, sessions_view) |sm, *info| info.* = sm.info;

        var row_list: std.ArrayList(Row) = .empty;
        var section: ?attention.State = null;
        for (queue_items.items, queue_positions.items, 0..) |item, pos, i| {
            if (section != item.state) {
                section = item.state;
                try row_list.append(a, .{ .kind = if (item.state == .needs) .header_needs else .header_done, .index = 0, .positions = &.{} });
            }
            try row_list.append(a, .{ .kind = .queue, .index = i, .positions = pos });
        }
        if (queue_items.items.len > 0 and matches.items.len > 0) {
            try row_list.append(a, .{ .kind = .separator, .index = 0, .positions = &.{} });
        }
        for (matches.items, 0..) |sm, i| {
            try row_list.append(a, .{ .kind = .session, .index = i, .positions = sm.positions });
        }

        self.queue_view = queue_items.items;
        self.sessions_view = sessions_view;
        self.row_list = row_list.items;
    }

    // the first queue row, else the current session while the query is empty, else the best match
    fn selectDefault(self: *Model) !void {
        if (self.query_text.items.len == 0 and self.queue_view.len == 0) {
            for (self.row_list, 0..) |row, i| {
                if (row.kind != .session) continue;
                if (std.mem.eql(u8, self.sessions_view[row.index].session_id, self.current_session_id)) return self.select(i);
            }
        }
        try self.select(self.nearestSelectable(0));
    }

    fn select(self: *Model, index: ?usize) !void {
        self.selected = null;
        const i = index orelse return;
        const row = self.row_list[i];
        self.selected_id.clearRetainingCapacity();
        try self.selected_id.appendSlice(self.gpa, self.rowId(row));
        self.selected_session.clearRetainingCapacity();
        try self.selected_session.appendSlice(self.gpa, self.rowSession(row));
        self.selected_kind = row.kind;
        self.selected = i;
    }

    fn rowId(self: *const Model, row: Row) []const u8 {
        return switch (row.kind) {
            .queue => self.pane_rows[self.queue_view[row.index].row].pane_id,
            .session => self.sessions_view[row.index].session_id,
            .header_needs, .header_done, .separator => "",
        };
    }

    fn rowSession(self: *const Model, row: Row) []const u8 {
        return switch (row.kind) {
            .queue => self.pane_rows[self.queue_view[row.index].row].session_id,
            .session => self.sessions_view[row.index].session_id,
            .header_needs, .header_done, .separator => "",
        };
    }

    fn findSessionRow(self: *const Model, session_id: []const u8) ?usize {
        for (self.row_list, 0..) |row, i| {
            if (row.kind == .session and std.mem.eql(u8, self.sessions_view[row.index].session_id, session_id)) return i;
        }
        return null;
    }

    fn forgetSnapshot(self: *Model) void {
        self.gpa.free(self.all_queue);
        attention.freeSessions(self.gpa, self.all_sessions);
        self.all_queue = &.{};
        self.all_sessions = &.{};
        self.pane_rows = &.{};
        self.row_list = &.{};
        self.queue_view = &.{};
        self.sessions_view = &.{};
        self.selected = null;
    }

    fn findSelected(self: *const Model) ?usize {
        for (self.row_list, 0..) |row, i| {
            if (row.kind == self.selected_kind and std.mem.eql(u8, self.rowId(row), self.selected_id.items)) return i;
        }
        return null;
    }

    // the first selectable row at or after pos (clamped), else the last one before it
    fn nearestSelectable(self: *const Model, pos: usize) ?usize {
        if (self.row_list.len == 0) return null;
        const start = @min(pos, self.row_list.len - 1);
        for (self.row_list[start..], start..) |row, i| {
            if (selectable(row)) return i;
        }
        var i = start;
        while (i > 0) {
            i -= 1;
            if (selectable(self.row_list[i])) return i;
        }
        return null;
    }

    fn move(self: *Model, dir: enum { up, down }) !void {
        self.jumped = false;
        var i = self.selected orelse return self.select(self.nearestSelectable(0));
        while (if (dir == .up) i > 0 else i + 1 < self.row_list.len) {
            i = if (dir == .up) i - 1 else i + 1;
            if (selectable(self.row_list[i])) return self.select(i);
        }
    }

    fn insert(self: *Model, c: u21) !void {
        if (c < 0x20 or (c >= 0x7f and c < 0xa0)) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch return;
        try self.query_text.appendSlice(self.gpa, buf[0..n]);
        try self.queryChanged();
    }

    fn backspace(self: *Model) !void {
        const text = self.query_text.items;
        if (text.len == 0) return;
        var n = text.len - 1;
        while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
        try self.setQueryLen(n);
    }

    fn setQueryLen(self: *Model, len: usize) !void {
        if (len == self.query_text.items.len) return;
        self.query_text.shrinkRetainingCapacity(len);
        try self.queryChanged();
    }

    fn queryChanged(self: *Model) !void {
        self.jumped = false;
        try self.rebuild();
        try self.selectDefault();
    }

    fn openPrompt(self: *Model, kind: PromptKind) !void {
        const t = self.target() orelse return;
        self.prompt_id.clearRetainingCapacity();
        self.prompt_name.clearRetainingCapacity();
        try self.prompt_id.appendSlice(self.gpa, t.session.id);
        try self.prompt_name.appendSlice(self.gpa, t.session.name);
        self.prompt_kind = kind;
    }

    fn activePane(self: *const Model, session_id: []const u8) ?snapshot.PaneRow {
        var best: ?snapshot.PaneRow = null;
        var best_rank: u2 = 0;
        for (self.pane_rows) |pane| {
            if (!std.mem.eql(u8, pane.session_id, session_id)) continue;
            const rank = @as(u2, @intFromBool(pane.window_active)) * 2 + @intFromBool(pane.pane_active);
            if (best == null or rank > best_rank) {
                best = pane;
                best_rank = rank;
            }
        }
        return best;
    }
};

const SessionMatch = struct {
    info: attention.SessionInfo,
    score: i32,
    order: usize,
    positions: []const u16,

    fn better(_: void, a: SessionMatch, b: SessionMatch) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.order < b.order;
    }

    fn newer(_: void, a: SessionMatch, b: SessionMatch) bool {
        if (a.info.last_worked != b.info.last_worked) return a.info.last_worked > b.info.last_worked;
        return a.order < b.order;
    }
};

fn selectable(row: Row) bool {
    return row.kind == .queue or row.kind == .session;
}

fn targetOf(pane: snapshot.PaneRow, agent: bool) Target {
    return .{
        .session = .{ .id = pane.session_id, .name = pane.session_name },
        .window_id = pane.window_id,
        .window_name = pane.window_name,
        .pane_id = pane.pane_id,
        .agent = agent,
    };
}

// readline's unix-word-rubout: trailing spaces, then the word before them
fn lastWordStart(text: []const u8) usize {
    var end = text.len;
    while (end > 0 and text[end - 1] == ' ') end -= 1;
    while (end > 0 and text[end - 1] != ' ') end -= 1;
    return end;
}

const testing = std.testing;

const Pane = struct {
    sid: []const u8,
    name: []const u8,
    wid: []const u8 = "@1",
    window: []const u8 = "main",
    window_active: bool = true,
    pid: []const u8,
    pane_active: bool = true,
    cmd: []const u8 = "bash",
    state: []const u8 = "",
    since: i64 = 0,
    activity: i64 = 0,
    last_worked: i64 = 0,
    restored_at: i64 = 0,
};

fn flag(b: bool) []const u8 {
    return if (b) "1" else "0";
}

fn fixture(panes: []const Pane) !snapshot.Snapshot {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (panes) |p| {
        try text.writer.print(
            "{s}\t{s}\t\t{s}\t0\t{s}\t{s}\t200\t50\t0\t{s}\t0\t{s}\t0\t0\t200\t50\t{s}\t{s}\t{d}\t{s}\t\t{d}\t{d}\t{d}\ttitle\n",
            .{
                p.sid, p.name,  p.wid,   p.window,                              flag(p.window_active), p.pid,         flag(p.pane_active),
                p.cmd, p.state, p.since, if (p.state.len > 0) "claude" else "", p.activity,            p.last_worked, p.restored_at,
            },
        );
    }
    return snapshot.parse(testing.allocator, text.written());
}

// no agents; beta still carries a needs option on a pane that is back at its shell
const plain = [_]Pane{
    .{ .sid = "$1", .name = "alpha", .pid = "%1" },
    .{ .sid = "$1", .name = "alpha", .wid = "@2", .window = "logs", .window_active = false, .pid = "%2" },
    .{ .sid = "$2", .name = "beta", .wid = "@3", .pid = "%3", .pane_active = false, .state = "needs", .since = 5 },
    .{ .sid = "$2", .name = "beta", .wid = "@3", .pid = "%4" },
    .{ .sid = "$3", .name = "v1.2", .wid = "@5", .window = "editor", .pid = "%5", .cmd = "nvim" },
};

// alpha needs you in a background window, beta is done, DEV-1234 is working
const agents = [_]Pane{
    .{ .sid = "$1", .name = "alpha", .pid = "%1" },
    .{ .sid = "$1", .name = "alpha", .wid = "@2", .window = "claude", .window_active = false, .pid = "%2", .cmd = "claude", .state = "needs", .since = 100 },
    .{ .sid = "$2", .name = "beta", .wid = "@3", .pid = "%3", .cmd = "opencode", .state = "done", .since = 50 },
    .{ .sid = "$3", .name = "v1.2", .wid = "@4", .pid = "%4" },
    .{ .sid = "$4", .name = "DEV-1234", .wid = "@5", .pid = "%5", .cmd = "claude", .state = "working", .since = 10 },
};

fn expectKinds(m: *const Model, expected: []const RowKind) !void {
    var buf: [32]RowKind = undefined;
    const got = m.rows();
    for (got, 0..) |row, i| buf[i] = row.kind;
    try testing.expectEqualSlices(RowKind, expected, buf[0..got.len]);
}

fn expectSelected(m: *const Model, row: ?usize) !void {
    try testing.expectEqual(row, m.selectedRow());
}

fn press(m: *Model, keys: []const Key) !void {
    for (keys) |k| try testing.expectEqual(Action.none, try m.handleKey(k));
}

fn typeText(m: *Model, text: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |c| _ = try m.handleKey(.{ .char = c });
}

fn expectSessionNames(m: *const Model, expected: []const []const u8) !void {
    const view = m.sessionsView();
    try testing.expectEqual(expected.len, view.len);
    for (expected, view) |name, info| try testing.expectEqualStrings(name, info.session_name);
}

test "no agents: only session rows and the current session is selected" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$2");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try expectKinds(&m, &.{ .session, .session, .session });
    try testing.expectEqual(0, m.queue().len);
    try expectSessionNames(&m, &.{ "alpha", "beta", "v1.2" });
    try expectSelected(&m, 1);
    const t = m.target().?;
    try testing.expectEqualStrings("$2", t.session.id);
    try testing.expectEqualStrings("beta", t.session.name);
    try testing.expectEqualStrings("@3", t.window_id);
    try testing.expectEqualStrings("main", t.window_name);
    try testing.expectEqualStrings("%4", t.pane_id);
    try testing.expect(!t.agent);
}

test "a session row targets its active window and active pane" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try expectSelected(&m, 0);
    try testing.expectEqualStrings("@1", m.target().?.window_id);
    try testing.expectEqualStrings("%1", m.target().?.pane_id);
    try press(&m, &.{ .down, .down });
    const t = m.target().?;
    try testing.expectEqualStrings("$3", t.session.id);
    try testing.expectEqualStrings("v1.2", t.session.name);
    try testing.expectEqualStrings("@5", t.window_id);
    try testing.expectEqualStrings("editor", t.window_name);
    try testing.expectEqualStrings("%5", t.pane_id);
}

test "needs and done agents get sections above the sessions" {
    var snap = try fixture(&agents);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try expectKinds(&m, &.{ .header_needs, .queue, .header_done, .queue, .separator, .session, .session, .session, .session });
    try testing.expectEqual(2, m.queue().len);
    try testing.expectEqualStrings("%2", snap.rows[m.queue()[0].row].pane_id);
    try testing.expectEqualStrings("%3", snap.rows[m.queue()[1].row].pane_id);
    try testing.expectEqual(0, m.rows()[1].index);
    try testing.expectEqual(1, m.rows()[3].index);
    try expectSessionNames(&m, &.{ "alpha", "beta", "v1.2", "DEV-1234" });
    for (m.rows()[5..], 0..) |row, i| try testing.expectEqual(i, row.index);

    try expectSelected(&m, 1);
    const t = m.target().?;
    try testing.expect(t.agent);
    try testing.expectEqualStrings("$1", t.session.id);
    try testing.expectEqualStrings("alpha", t.session.name);
    try testing.expectEqualStrings("@2", t.window_id);
    try testing.expectEqualStrings("claude", t.window_name);
    try testing.expectEqualStrings("%2", t.pane_id);
}

test "selection follows its session when the list reorders" {
    var first = try fixture(&.{
        .{ .sid = "$1", .name = "alpha", .pid = "%1" },
        .{ .sid = "$2", .name = "beta", .pid = "%2" },
        .{ .sid = "$3", .name = "misc", .pid = "%3" },
    });
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&first);
    try press(&m, &.{.down});
    try testing.expectEqualStrings("beta", m.target().?.session.name);

    // the old snapshot may already be gone when the next one arrives
    first.deinit();
    var second = try fixture(&.{
        .{ .sid = "$3", .name = "misc", .pid = "%3" },
        .{ .sid = "$1", .name = "alpha", .pid = "%1" },
        .{ .sid = "$2", .name = "beta", .pid = "%2" },
    });
    defer second.deinit();
    try m.setSnapshot(&second);
    try expectSelected(&m, 2);
    try testing.expectEqualStrings("$2", m.target().?.session.id);
}

const three_agents = [_]Pane{
    .{ .sid = "$1", .name = "alpha", .pid = "%1", .cmd = "claude", .state = "needs", .since = 10 },
    .{ .sid = "$2", .name = "beta", .pid = "%2", .cmd = "claude", .state = "done", .since = 20 },
    .{ .sid = "$3", .name = "misc", .pid = "%3" },
};

test "a vanished agent row hands the selection to its session's row" {
    var a = try fixture(&three_agents);
    defer a.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&a);
    try expectKinds(&m, &.{ .header_needs, .queue, .header_done, .queue, .separator, .session, .session, .session });
    try expectSelected(&m, 1);

    // the needs agent exited, its pane is back at the shell with stale options
    var b = try fixture(&.{
        .{ .sid = "$1", .name = "alpha", .pid = "%1", .state = "needs", .since = 10 },
        three_agents[1],
        three_agents[2],
    });
    defer b.deinit();
    try m.setSnapshot(&b);
    try expectKinds(&m, &.{ .header_done, .queue, .separator, .session, .session, .session });
    try expectSelected(&m, 3);
    try testing.expectEqualStrings("alpha", m.target().?.session.name);
    try testing.expect(!m.target().?.agent);
    // same session, so M-d still means what the user saw
    try expectRef("$1", "alpha", (try m.handleKey(.{ .alt = 'd' })).rm);

    try press(&m, &.{ .up, .up });
    try expectSelected(&m, 1);
    var c = try fixture(&.{
        .{ .sid = "$1", .name = "alpha", .pid = "%1", .state = "needs", .since = 10 },
        .{ .sid = "$2", .name = "beta", .pid = "%2", .cmd = "claude" },
        three_agents[2],
    });
    defer c.deinit();
    try m.setSnapshot(&c);
    try expectKinds(&m, &.{ .session, .session, .session });
    try expectSelected(&m, 1);
    try testing.expectEqualStrings("beta", m.target().?.session.name);
}

test "a vanished session moves the selection by position and M-d then asks twice" {
    var a = try fixture(&three_agents);
    defer a.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&a);
    try press(&m, &.{ .down, .down });
    try expectSelected(&m, 5);
    try testing.expectEqualStrings("alpha", m.target().?.session.name);

    // alpha was killed elsewhere, its agent row went with it
    var b = try fixture(three_agents[1..]);
    defer b.deinit();
    try m.setSnapshot(&b);
    try expectKinds(&m, &.{ .header_done, .queue, .separator, .session, .session });
    try expectSelected(&m, 4);
    try testing.expectEqualStrings("misc", m.target().?.session.name);
    try testing.expectEqual(Action.none, try m.handleKey(.{ .alt = 'd' }));
    try testing.expectEqualStrings("selection moved to misc · press M-d again to remove it", m.status());
    try expectRef("$3", "misc", (try m.handleKey(.{ .alt = 'd' })).rm);

    // moving the cursor yourself clears the guard
    var c = try fixture(&.{three_agents[1]});
    defer c.deinit();
    try m.setSnapshot(&c);
    try testing.expectEqualStrings("beta", m.target().?.session.name);
    try press(&m, &.{.up});
    try press(&m, &.{.down});
    try expectRef("$2", "beta", (try m.handleKey(.{ .alt = 'd' })).rm);
}

test "a vanished selection skips a separator and clamps to the end" {
    var a = try fixture(&three_agents);
    defer a.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&a);
    try press(&m, &.{.down});
    try expectSelected(&m, 3);

    // beta's done agent went back to working, so the selection falls to beta's session row
    var b = try fixture(&.{
        three_agents[0],
        .{ .sid = "$2", .name = "beta", .pid = "%2", .cmd = "claude" },
        .{ .sid = "$3", .name = "misc", .pid = "%3", .cmd = "claude", .state = "needs", .since = 30 },
    });
    defer b.deinit();
    try m.setSnapshot(&b);
    try expectKinds(&m, &.{ .header_needs, .queue, .queue, .separator, .session, .session, .session });
    try expectSelected(&m, 5);
    try testing.expectEqualStrings("beta", m.target().?.session.name);

    try press(&m, &.{ .down, .down, .down });
    try expectSelected(&m, 6);
    var c = try fixture(&.{
        .{ .sid = "$1", .name = "alpha", .pid = "%1" },
        .{ .sid = "$2", .name = "beta", .pid = "%2" },
    });
    defer c.deinit();
    try m.setSnapshot(&c);
    try expectSelected(&m, 1);
    try testing.expectEqualStrings("beta", m.target().?.session.name);
}

const scored = [_]Pane{
    .{ .sid = "$1", .name = "salp", .pid = "%1" },
    .{ .sid = "$2", .name = "beta", .pid = "%2", .cmd = "claude", .state = "done", .since = 5 },
    .{ .sid = "$3", .name = "alpha", .pid = "%3", .cmd = "claude", .state = "needs", .since = 5 },
    .{ .sid = "$4", .name = "misc", .pid = "%4" },
};

test "query filters queue and session rows and returns highlight positions" {
    var snap = try fixture(&scored);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$4");
    defer m.deinit();
    try m.setSnapshot(&snap);
    try expectSessionNames(&m, &.{ "salp", "beta", "alpha", "misc" });

    try typeText(&m, "alp");
    try testing.expectEqualStrings("alp", m.query());
    try expectKinds(&m, &.{ .header_needs, .queue, .separator, .session, .session });
    try testing.expectEqual(1, m.queue().len);
    try testing.expectEqualStrings("%3", snap.rows[m.queue()[0].row].pane_id);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, m.rows()[1].positions);
    try expectSessionNames(&m, &.{ "alpha", "salp" });
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, m.rows()[3].positions);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, m.rows()[4].positions);
    try testing.expectEqual(0, m.rows()[0].positions.len);
    try expectSelected(&m, 1);

    try press(&m, &.{.{ .ctrl = 'u' }});
    try testing.expectEqualStrings("", m.query());
    try expectSessionNames(&m, &.{ "salp", "beta", "alpha", "misc" });
    try expectKinds(&m, &.{ .header_needs, .queue, .header_done, .queue, .separator, .session, .session, .session, .session });
    for (m.rows()) |row| try testing.expectEqual(0, row.positions.len);
}

test "queue rows match across the session › window label" {
    var snap = try fixture(&scored);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$4");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try typeText(&m, "bm");
    try expectKinds(&m, &.{ .header_done, .queue });
    try testing.expectEqualStrings("%2", m.target().?.pane_id);
    // "beta › main": the m sits after the three-byte separator glyph
    try testing.expectEqualSlices(u16, &.{ 0, 9 }, m.rows()[1].positions);
}

test "C-w deletes the last word and backspace removes one character" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try typeText(&m, "alp x");
    try testing.expectEqualStrings("alp x", m.query());
    try testing.expectEqual(0, m.rows().len);
    try expectSelected(&m, null);
    try testing.expectEqual(null, m.target());
    try testing.expectEqual(Action.none, try m.handleKey(.enter));
    try press(&m, &.{.{ .ctrl = 'w' }});
    try testing.expectEqualStrings("alp ", m.query());
    try press(&m, &.{.{ .ctrl = 'w' }});
    try testing.expectEqualStrings("", m.query());

    try typeText(&m, "foo  bar  ");
    try press(&m, &.{.{ .ctrl = 'w' }});
    try testing.expectEqualStrings("foo  ", m.query());
    try press(&m, &.{ .{ .ctrl = 'u' }, .{ .char = 0xe4 } });
    try testing.expectEqualStrings("ä", m.query());
    try press(&m, &.{.backspace});
    try testing.expectEqualStrings("", m.query());
    try typeText(&m, "be");
    try press(&m, &.{.backspace});
    try testing.expectEqualStrings("b", m.query());
}

test "query edits on an empty query keep the selection" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&snap);
    try press(&m, &.{.down});
    try expectSelected(&m, 1);

    try press(&m, &.{ .backspace, .{ .ctrl = 'u' }, .{ .ctrl = 'w' } });
    try testing.expectEqualStrings("", m.query());
    try expectSelected(&m, 1);
}

test "session rows sort by score while typing and by list order otherwise" {
    var snap = try fixture(&scored);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$4");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try typeText(&m, "a");
    // alpha starts with the a, the others have it mid-word
    try expectSessionNames(&m, &.{ "alpha", "salp", "beta" });
    try press(&m, &.{.backspace});
    try expectSessionNames(&m, &.{ "salp", "beta", "alpha", "misc" });
    try expectSelected(&m, 1);
}

test "M-s sorts sessions by last worked, keeps the selection and breaks score ties by recency" {
    const panes = [_]Pane{
        .{ .sid = "$1", .name = "kat", .pid = "%1", .activity = 300 },
        .{ .sid = "$2", .name = "beta", .pid = "%2", .activity = 100, .cmd = "claude", .state = "working", .since = 900 },
        .{ .sid = "$3", .name = "mat", .pid = "%3", .activity = 500 },
        .{ .sid = "$4", .name = "misc", .pid = "%4", .activity = 200 },
    };
    var snap = try fixture(&panes);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$4");
    defer m.deinit();
    try m.setSnapshot(&snap);
    try expectSessionNames(&m, &.{ "kat", "beta", "mat", "misc" });
    try expectSelected(&m, 3);

    try testing.expectEqual(Action{ .sort = .recent }, try m.handleKey(.{ .alt = 's' }));
    // beta's agent started after every session's own activity
    try expectSessionNames(&m, &.{ "beta", "mat", "kat", "misc" });
    try expectSelected(&m, 3);

    try typeText(&m, "at");
    try expectSessionNames(&m, &.{ "mat", "kat" });
    try testing.expectEqual(Action{ .sort = .name }, try m.handleKey(.{ .alt = 's' }));
    try expectSessionNames(&m, &.{ "kat", "mat" });
}

test "up and down skip headers and the separator and stop at the ends" {
    var snap = try fixture(&agents);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try expectSelected(&m, 1);
    try press(&m, &.{.up});
    try expectSelected(&m, 1);
    try press(&m, &.{.down});
    try expectSelected(&m, 3);
    try press(&m, &.{.down});
    try expectSelected(&m, 5);
    try press(&m, &.{.up});
    try expectSelected(&m, 3);
    for (0..10) |_| try press(&m, &.{.down});
    try expectSelected(&m, 8);
    try press(&m, &.{.{ .ctrl = 'p' }});
    try expectSelected(&m, 7);
    try press(&m, &.{.{ .ctrl = 'k' }});
    try expectSelected(&m, 6);
    try press(&m, &.{.{ .ctrl = 'n' }});
    try expectSelected(&m, 7);
    try press(&m, &.{.{ .ctrl = 'j' }});
    try expectSelected(&m, 8);
}

test "enter switches to the selected target, esc C-c and C-g quit" {
    var snap = try fixture(&agents);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&snap);

    const agent = try m.handleKey(.enter);
    try testing.expectEqualDeep(Action{ .switch_to = m.target().? }, agent);
    try testing.expect(agent.switch_to.agent);
    try testing.expectEqualStrings("%2", agent.switch_to.pane_id);

    try press(&m, &.{ .down, .down, .down });
    const session = try m.handleKey(.enter);
    try testing.expect(!session.switch_to.agent);
    try testing.expectEqualStrings("$2", session.switch_to.session.id);

    try testing.expectEqual(Action.quit, try m.handleKey(.esc));
    try testing.expectEqual(Action.quit, try m.handleKey(.{ .ctrl = 'c' }));
    try testing.expectEqual(Action.quit, try m.handleKey(.{ .ctrl = 'g' }));
}

fn expectRef(expected_id: []const u8, expected_name: []const u8, ref: SessionRef) !void {
    try testing.expectEqualStrings(expected_id, ref.id);
    try testing.expectEqualStrings(expected_name, ref.name);
}

test "M-d removes the selection's session, M-D and M-x ask first" {
    var snap = try fixture(&agents);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try expectRef("$1", "alpha", (try m.handleKey(.{ .alt = 'd' })).rm);
    try testing.expectEqual(null, m.prompt());
    try press(&m, &.{.down});
    try expectRef("$2", "beta", (try m.handleKey(.{ .alt = 'd' })).rm);
    try press(&m, &.{ .down, .down });
    try testing.expectEqual(false, m.target().?.agent);

    try press(&m, &.{.{ .alt = 'D' }});
    const force = m.prompt().?;
    try testing.expectEqual(PromptKind.force_rm, force.kind);
    try expectRef("$2", "beta", force.session);
    try expectRef("$2", "beta", (try m.handleKey(.{ .char = 'y' })).rm_force);
    try testing.expectEqual(null, m.prompt());

    try press(&m, &.{.{ .alt = 'x' }});
    try testing.expectEqual(PromptKind.kill, m.prompt().?.kind);
    try press(&m, &.{.{ .char = 'n' }});
    try testing.expectEqual(null, m.prompt());
    try testing.expectEqualStrings("", m.query());

    try press(&m, &.{.{ .alt = 'x' }});
    try expectRef("$2", "beta", (try m.handleKey(.{ .char = 'Y' })).kill);
    try press(&m, &.{ .{ .alt = 'x' }, .enter });
    try testing.expectEqual(null, m.prompt());
}

test "an open prompt keeps its session across snapshots" {
    var first = try fixture(&agents);
    var m = try Model.init(testing.allocator, "$3");
    defer m.deinit();
    try m.setSnapshot(&first);
    try press(&m, &.{.{ .alt = 'x' }});

    first.deinit();
    var second = try fixture(agents[2..]);
    defer second.deinit();
    try m.setSnapshot(&second);
    try expectRef("$1", "alpha", m.prompt().?.session);
    try expectRef("$1", "alpha", (try m.handleKey(.{ .char = 'y' })).kill);
}

test "scroll keys, and typing during a prompt does not edit the query" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try testing.expectEqual(Action.scroll_up, try m.handleKey(.page_up));
    try testing.expectEqual(Action.scroll_down, try m.handleKey(.page_down));
    try testing.expectEqual(Action.go_live, try m.handleKey(.end));

    try press(&m, &.{ .{ .alt = 'x' }, .{ .char = 'a' } });
    try testing.expectEqualStrings("", m.query());
    try testing.expectEqual(null, m.prompt());
    try press(&m, &.{ .{ .alt = 'D' }, .backspace });
    try testing.expectEqual(null, m.prompt());
    try press(&m, &.{.{ .alt = 'D' }});
    try testing.expectEqual(Action.none, try m.handleKey(.esc));
    try testing.expectEqual(null, m.prompt());
}

test "status keeps the last message" {
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try testing.expectEqualStrings("", m.status());
    try m.setStatus("amux rm failed (exit 1)");
    try testing.expectEqualStrings("amux rm failed (exit 1)", m.status());
    try m.setStatus("");
    try testing.expectEqualStrings("", m.status());
}

test "keys before the first snapshot are safe" {
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try testing.expectEqual(0, m.rows().len);
    try testing.expectEqual(null, m.target());
    try press(&m, &.{ .enter, .down, .up, .{ .alt = 'd' }, .{ .alt = 'D' } });
    try testing.expectEqual(null, m.prompt());
    try press(&m, &.{.{ .char = 'a' }});
    try testing.expectEqualStrings("a", m.query());

    var snap = try fixture(&plain);
    defer snap.deinit();
    try m.setSnapshot(&snap);
    try press(&m, &.{.backspace});
    try expectSelected(&m, 0);
}

test "a failed setSnapshot keeps nothing that points into the snapshot" {
    var first = try fixture(&agents);
    defer first.deinit();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
        var m = try Model.init(failing.allocator(), "$3");
        defer m.deinit();
        try m.setSnapshot(&first);
        failing.fail_index = failing.alloc_index + fail_index;
        var second = try fixture(&three_agents);
        m.setSnapshot(&second) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            second.deinit();
            try testing.expectEqual(0, m.pane_rows.len);
            try testing.expectEqual(0, m.all_queue.len);
            try testing.expectEqual(0, m.all_sessions.len);
            try testing.expectEqual(0, m.rows().len);
            try testing.expectEqual(null, m.target());
            continue;
        };
        second.deinit();
        break;
    }
    try testing.expect(fail_index > 0);
}

fn exercise(gpa: std.mem.Allocator, first: *const snapshot.Snapshot, second: *const snapshot.Snapshot) !void {
    var m = try Model.init(gpa, "$3");
    defer m.deinit();
    try m.setSnapshot(first);
    _ = try m.handleKey(.{ .char = 'a' });
    _ = try m.handleKey(.down);
    _ = try m.handleKey(.{ .alt = 'D' });
    try m.setSnapshot(second);
    _ = try m.handleKey(.{ .char = 'y' });
    try m.setStatus("failed");
}

test "no leaks on allocation failure" {
    var first = try fixture(&agents);
    defer first.deinit();
    var second = try fixture(&three_agents);
    defer second.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, exercise, .{ &first, &second });
}

test "M-arrows move the preview focus, except while a prompt is open" {
    var snap = try fixture(&plain);
    defer snap.deinit();
    var m = try Model.init(testing.allocator, "$1");
    defer m.deinit();
    try m.setSnapshot(&snap);

    try testing.expectEqual(Action{ .focus = .right }, try m.handleKey(.{ .focus = .right }));
    try testing.expectEqual(Action{ .focus = .up }, try m.handleKey(.{ .focus = .up }));
    try testing.expectEqualStrings("", m.query());

    try press(&m, &.{.{ .alt = 'x' }});
    try testing.expectEqual(Action.none, try m.handleKey(.{ .focus = .left }));
    try testing.expectEqual(null, m.prompt());
}
