const std = @import("std");
const snapshot = @import("snapshot.zig");

/// Declaration order is urgency, most urgent first.
pub const State = enum { needs, done, working, idle };

pub fn parseState(s: []const u8) ?State {
    return std.meta.stringToEnum(State, s);
}

const shells = [_][]const u8{ "bash", "zsh", "fish", "sh", "dash" };

pub fn isShell(cmd: []const u8) bool {
    // tolerate login-shell and full-path spellings like -bash and /usr/bin/zsh
    var name = std.mem.trimStart(u8, cmd, "-");
    if (std.mem.findScalarLast(u8, name, '/')) |slash| name = name[slash + 1 ..];
    for (shells) |shell| {
        if (std.mem.eql(u8, name, shell)) return true;
    }
    return false;
}

pub fn agentState(row: snapshot.PaneRow) ?State {
    // a pane back at its shell still carries the options of the agent that exited
    if (isShell(row.current_command)) return null;
    return parseState(row.agent_state);
}

pub const QueueItem = struct { row: usize, state: State, since: i64 };

/// Needs before done, oldest since first, then by pane id, each pane once. Caller frees the slice.
pub fn buildQueue(gpa: std.mem.Allocator, rows: []const snapshot.PaneRow) ![]QueueItem {
    var items: std.ArrayList(QueueItem) = .empty;
    errdefer items.deinit(gpa);
    rows: for (rows, 0..) |row, i| {
        const state = agentState(row) orelse continue;
        if (state != .needs and state != .done) continue;
        // grouped sessions and linked windows list a pane once per session, the first one wins
        for (items.items) |item| {
            if (std.mem.eql(u8, rows[item.row].pane_id, row.pane_id)) continue :rows;
        }
        try items.append(gpa, .{ .row = i, .state = state, .since = row.agent_since });
    }
    std.mem.sort(QueueItem, items.items, rows, queueLess);
    return items.toOwnedSlice(gpa);
}

fn queueLess(rows: []const snapshot.PaneRow, a: QueueItem, b: QueueItem) bool {
    if (a.state != b.state) return @backingInt(a.state) < @backingInt(b.state);
    if (a.since != b.since) return a.since < b.since;
    return paneIdLess(rows[a.row].pane_id, rows[b.row].pane_id);
}

// numeric so %9 sorts before %10
fn paneIdLess(a: []const u8, b: []const u8) bool {
    const na = paneNumber(a) orelse return std.mem.lessThan(u8, a, b);
    const nb = paneNumber(b) orelse return std.mem.lessThan(u8, a, b);
    return na < nb;
}

fn paneNumber(id: []const u8) ?u64 {
    if (id.len < 2 or id[0] != '%') return null;
    return std.fmt.parseInt(u64, id[1..], 10) catch null;
}

pub const SessionInfo = struct {
    session_id: []const u8,
    session_name: []const u8,
    role: ?u8,
    glyphs: []const State,
    working_since: ?i64,
    /// Epoch seconds of the latest user or agent activity, 0 when unknown.
    last_worked: i64 = 0,
};

/// One entry per session in first-appearance order, strings borrowed from rows. Free with freeSessions.
pub fn sessions(gpa: std.mem.Allocator, rows: []const snapshot.PaneRow) ![]SessionInfo {
    const Tally = struct { first_row: usize, needs: usize = 0, done: usize = 0, working: usize = 0, working_since: i64 = 0, agent_latest: i64 = 0 };
    var tallies: std.ArrayList(Tally) = .empty;
    defer tallies.deinit(gpa);
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_id.deinit(gpa);

    for (rows, 0..) |row, i| {
        const slot = try by_id.getOrPut(gpa, row.session_id);
        if (!slot.found_existing) {
            slot.value_ptr.* = tallies.items.len;
            try tallies.append(gpa, .{ .first_row = i });
        }
        const tally = &tallies.items[slot.value_ptr.*];
        const state = agentState(row) orelse continue;
        // idle is left out: an agent restarted by a restore comes back idle
        if (state != .idle) tally.agent_latest = @max(tally.agent_latest, row.agent_since);
        switch (state) {
            .needs => tally.needs += 1,
            .done => tally.done += 1,
            .working => {
                tally.working += 1;
                tally.working_since = row.agent_since;
            },
            .idle => {},
        }
    }

    const infos = try gpa.alloc(SessionInfo, tallies.items.len);
    var filled: usize = 0;
    errdefer {
        for (infos[0..filled]) |info| gpa.free(info.glyphs);
        gpa.free(infos);
    }
    for (tallies.items) |tally| {
        const glyphs = try gpa.alloc(State, tally.needs + tally.done + tally.working);
        @memset(glyphs[0..tally.needs], .needs);
        @memset(glyphs[tally.needs..][0..tally.done], .done);
        @memset(glyphs[tally.needs + tally.done ..], .working);
        const first = rows[tally.first_row];
        infos[filled] = .{
            .session_id = first.session_id,
            .session_name = first.session_name,
            .role = roleLetter(first.session_role),
            .glyphs = glyphs,
            // idle agents have no glyph, so the age stays unambiguous next to a lone working one
            .working_since = if (glyphs.len == 1 and tally.working == 1) tally.working_since else null,
            .last_worked = @max(userActivity(first), tally.agent_latest),
        };
        filled += 1;
    }
    return infos;
}

// a restore resets session_activity, so the saved time stands in until the session is used again
fn userActivity(row: snapshot.PaneRow) i64 {
    if (row.last_worked > 0 and row.session_activity <= row.restored_at) return row.last_worked;
    return row.session_activity;
}

pub fn freeSessions(gpa: std.mem.Allocator, infos: []SessionInfo) void {
    for (infos) |info| gpa.free(info.glyphs);
    gpa.free(infos);
}

const role_words = [_][]const u8{ "base", "task", "review", "support", "private", "misc" };

pub fn roleLetter(raw: []const u8) ?u8 {
    const role = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (role.len == 0) return null;
    for (role_words) |word| {
        const letter = std.ascii.toUpper(word[0]);
        if (std.ascii.eqlIgnoreCase(role, word)) return letter;
        if (role.len == 1 and std.ascii.toUpper(role[0]) == letter) return letter;
    }
    return null;
}

pub fn formatAge(now: i64, since: i64, buf: *[8]u8) []const u8 {
    const secs = @max(now -| since, 0);
    if (secs < 60) return printAge(buf, secs, 's');
    if (secs < 60 * 60) return printAge(buf, @divTrunc(secs, 60), 'm');
    if (secs < 24 * 60 * 60) return printAge(buf, @divTrunc(secs, 60 * 60), 'h');
    // clamped so digits and unit fit the 8-byte buffer
    return printAge(buf, @min(@divTrunc(secs, 24 * 60 * 60), 9_999_999), 'd');
}

fn printAge(buf: *[8]u8, value: i64, unit: u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}{c}", .{ value, unit }) catch unreachable;
}

pub const Counts = struct { needs: u32, done: u32 };

pub fn counts(rows: []const snapshot.PaneRow) Counts {
    var c: Counts = .{ .needs = 0, .done = 0 };
    for (rows) |row| switch (agentState(row) orelse continue) {
        .needs => c.needs += 1,
        .done => c.done += 1,
        .working, .idle => {},
    };
    return c;
}

/// The queue position after the current pane, wrapping, or 0 when the current pane is not queued.
pub fn nextIndex(queue: []const QueueItem, rows: []const snapshot.PaneRow, current_pane_id: []const u8) ?usize {
    if (queue.len == 0) return null;
    for (queue, 0..) |item, i| {
        if (std.mem.eql(u8, rows[item.row].pane_id, current_pane_id)) return (i + 1) % queue.len;
    }
    return 0;
}

const testing = std.testing;

fn testRow(session: []const u8, pane_id: []const u8, cmd: []const u8, state: []const u8, since: i64) snapshot.PaneRow {
    return .{
        .session_id = session,
        .session_name = session,
        .session_role = "",
        .window_id = "@1",
        .window_index = 0,
        .window_name = "main",
        .window_active = true,
        .window_width = 80,
        .window_height = 24,
        .window_zoomed = false,
        .pane_id = pane_id,
        .pane_index = 0,
        .pane_active = true,
        .pane_left = 0,
        .pane_top = 0,
        .pane_width = 80,
        .pane_height = 24,
        .current_command = cmd,
        .agent_state = state,
        .agent_since = since,
        .agent_kind = if (state.len == 0) "" else "claude",
        .agent_msg = "",
        .pane_title = "",
    };
}

test "parseState accepts the four states only" {
    try testing.expectEqual(State.needs, parseState("needs"));
    try testing.expectEqual(State.done, parseState("done"));
    try testing.expectEqual(State.working, parseState("working"));
    try testing.expectEqual(State.idle, parseState("idle"));
    try testing.expectEqual(null, parseState(""));
    try testing.expectEqual(null, parseState("Needs"));
    try testing.expectEqual(null, parseState("bogus"));
}

test "isShell knows the five shells" {
    for ([_][]const u8{ "bash", "zsh", "fish", "sh", "dash", "-bash", "/usr/bin/zsh" }) |cmd| {
        try testing.expect(isShell(cmd));
    }
    for ([_][]const u8{ "claude", "opencode", "node", "nvim", "", "bashful", "ssh" }) |cmd| {
        try testing.expect(!isShell(cmd));
    }
}

test "agentState ignores stale options on a pane back at its shell" {
    try testing.expectEqual(null, agentState(testRow("alpha", "%1", "bash", "needs", 5)));
    try testing.expectEqual(State.needs, agentState(testRow("alpha", "%1", "claude", "needs", 5)));
    try testing.expectEqual(null, agentState(testRow("alpha", "%1", "claude", "", 0)));
    try testing.expectEqual(null, agentState(testRow("alpha", "%1", "claude", "bogus", 5)));
}

test "buildQueue puts needs before done, oldest first, and skips working and idle" {
    const rows = [_]snapshot.PaneRow{
        testRow("alpha", "%1", "claude", "done", 50),
        testRow("alpha", "%2", "claude", "needs", 100),
        testRow("beta", "%3", "claude", "working", 10),
        testRow("beta", "%4", "claude", "needs", 20),
        testRow("misc", "%5", "claude", "idle", 1),
    };
    const queue = try buildQueue(testing.allocator, &rows);
    defer testing.allocator.free(queue);
    try testing.expectEqualSlices(QueueItem, &.{
        .{ .row = 3, .state = .needs, .since = 20 },
        .{ .row = 1, .state = .needs, .since = 100 },
        .{ .row = 0, .state = .done, .since = 50 },
    }, queue);
}

test "buildQueue skips shell panes and breaks ties by pane id number" {
    const rows = [_]snapshot.PaneRow{
        testRow("alpha", "%10", "claude", "needs", 5),
        testRow("alpha", "%9", "opencode", "needs", 5),
        testRow("beta", "%2", "bash", "needs", 1),
        testRow("beta", "%3", "zsh", "done", 1),
    };
    const queue = try buildQueue(testing.allocator, &rows);
    defer testing.allocator.free(queue);
    try testing.expectEqual(2, queue.len);
    try testing.expectEqualStrings("%9", rows[queue[0].row].pane_id);
    try testing.expectEqualStrings("%10", rows[queue[1].row].pane_id);
}

test "buildQueue lists a pane of grouped sessions once, under the first session" {
    var rows = [_]snapshot.PaneRow{
        testRow("$1", "%1", "claude", "needs", 5),
        testRow("$1", "%2", "claude", "needs", 9),
        testRow("$2", "%1", "claude", "needs", 5),
        testRow("$2", "%2", "claude", "needs", 9),
        testRow("$3", "%3", "claude", "done", 1),
    };
    rows[0].session_name = "alpha";
    rows[1].session_name = "alpha";
    rows[2].session_name = "beta";
    rows[3].session_name = "beta";
    const queue = try buildQueue(testing.allocator, &rows);
    defer testing.allocator.free(queue);
    try testing.expectEqualSlices(QueueItem, &.{
        .{ .row = 0, .state = .needs, .since = 5 },
        .{ .row = 1, .state = .needs, .since = 9 },
        .{ .row = 4, .state = .done, .since = 1 },
    }, queue);
    // next steps from %1 to %2 instead of back to %1 in the other session
    try testing.expectEqual(1, nextIndex(queue, &rows, "%1"));
    try testing.expectEqual(2, nextIndex(queue, &rows, "%2"));
}

test "buildQueue with no agents is empty" {
    const rows = [_]snapshot.PaneRow{testRow("alpha", "%1", "bash", "", 0)};
    const queue = try buildQueue(testing.allocator, &rows);
    defer testing.allocator.free(queue);
    try testing.expectEqual(0, queue.len);
}

test "sessions groups panes in first-appearance order with worst-first glyphs" {
    var rows = [_]snapshot.PaneRow{
        testRow("$2", "%1", "claude", "working", 40),
        testRow("$5", "%2", "claude", "working", 30),
        testRow("$2", "%3", "claude", "needs", 20),
        testRow("$7", "%4", "claude", "working", 10),
        testRow("$2", "%5", "opencode", "done", 10),
        testRow("$7", "%6", "claude", "working", 12),
        testRow("$9", "%7", "bash", "needs", 12),
        testRow("$5", "%8", "nvim", "", 0),
    };
    rows[0].session_name = "alpha";
    rows[2].session_name = "alpha";
    rows[4].session_name = "alpha";
    rows[1].session_name = "beta";
    rows[7].session_name = "beta";
    rows[1].session_role = "task";
    rows[7].session_role = "task";
    rows[3].session_name = "DEV-1234";
    rows[5].session_name = "DEV-1234";
    rows[3].session_role = "T";
    rows[5].session_role = "T";
    rows[6].session_name = "misc";

    const infos = try sessions(testing.allocator, &rows);
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqual(4, infos.len);

    try testing.expectEqualStrings("$2", infos[0].session_id);
    try testing.expectEqualStrings("alpha", infos[0].session_name);
    try testing.expectEqual(null, infos[0].role);
    try testing.expectEqualSlices(State, &.{ .needs, .done, .working }, infos[0].glyphs);
    try testing.expectEqual(null, infos[0].working_since);

    try testing.expectEqualStrings("beta", infos[1].session_name);
    try testing.expectEqual('T', infos[1].role);
    try testing.expectEqualSlices(State, &.{.working}, infos[1].glyphs);
    try testing.expectEqual(30, infos[1].working_since);

    try testing.expectEqualStrings("DEV-1234", infos[2].session_name);
    try testing.expectEqualSlices(State, &.{ .working, .working }, infos[2].glyphs);
    try testing.expectEqual(null, infos[2].working_since);

    try testing.expectEqualStrings("misc", infos[3].session_name);
    try testing.expectEqual(0, infos[3].glyphs.len);
    try testing.expectEqual(null, infos[3].working_since);
}

test "sessions shows no glyph for idle agents and keeps the lone working age" {
    const rows = [_]snapshot.PaneRow{
        testRow("$1", "%1", "claude", "idle", 5),
        testRow("$1", "%2", "claude", "working", 30),
    };
    const infos = try sessions(testing.allocator, &rows);
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqualSlices(State, &.{.working}, infos[0].glyphs);
    try testing.expectEqual(30, infos[0].working_since);
}

test "sessions gives no age when the working agent is not alone" {
    const rows = [_]snapshot.PaneRow{
        testRow("$1", "%1", "claude", "done", 5),
        testRow("$1", "%2", "claude", "working", 30),
    };
    const infos = try sessions(testing.allocator, &rows);
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqualSlices(State, &.{ .done, .working }, infos[0].glyphs);
    try testing.expectEqual(null, infos[0].working_since);
}

test "sessions takes the latest of session activity and agent state changes, skipping idle and shells" {
    var rows = [_]snapshot.PaneRow{
        testRow("$1", "%1", "claude", "done", 500),
        testRow("$1", "%2", "claude", "idle", 900),
        testRow("$1", "%3", "bash", "working", 950),
        testRow("$2", "%4", "bash", "", 0),
        testRow("$3", "%5", "claude", "working", 100),
    };
    rows[0].session_activity = 300;
    rows[3].session_activity = 700;
    rows[4].session_activity = 200;
    const infos = try sessions(testing.allocator, &rows);
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqual(500, infos[0].last_worked);
    try testing.expectEqual(700, infos[1].last_worked);
    try testing.expectEqual(200, infos[2].last_worked);
}

test "sessions uses the saved time until the session is used after a restore" {
    var rows = [_]snapshot.PaneRow{
        testRow("$1", "%1", "bash", "", 0),
        testRow("$2", "%2", "bash", "", 0),
        testRow("$3", "%3", "bash", "", 0),
        testRow("$4", "%4", "bash", "", 0),
    };
    // untouched since the restore at 1000
    rows[0].session_activity = 990;
    rows[0].last_worked = 400;
    rows[0].restored_at = 1000;
    // used after the restore
    rows[1].session_activity = 1200;
    rows[1].last_worked = 400;
    rows[1].restored_at = 1000;
    // restored without a saved time
    rows[2].session_activity = 990;
    rows[2].restored_at = 1000;
    // no restore recorded, so the saved time is ignored
    rows[3].session_activity = 50;
    rows[3].last_worked = 400;
    const infos = try sessions(testing.allocator, &rows);
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqual(400, infos[0].last_worked);
    try testing.expectEqual(1200, infos[1].last_worked);
    try testing.expectEqual(990, infos[2].last_worked);
    try testing.expectEqual(50, infos[3].last_worked);
}

test "sessions of no rows is empty" {
    const infos = try sessions(testing.allocator, &.{});
    defer freeSessions(testing.allocator, infos);
    try testing.expectEqual(0, infos.len);
}

test "roleLetter maps letters and role words" {
    try testing.expectEqual('T', roleLetter("T"));
    try testing.expectEqual('T', roleLetter("task"));
    try testing.expectEqual('R', roleLetter("review"));
    try testing.expectEqual('B', roleLetter("base"));
    try testing.expectEqual('S', roleLetter("support"));
    try testing.expectEqual('P', roleLetter("private"));
    try testing.expectEqual('M', roleLetter("misc"));
    try testing.expectEqual('B', roleLetter("B"));
    try testing.expectEqual('M', roleLetter("M"));
    try testing.expectEqual('R', roleLetter("Review"));
    try testing.expectEqual('S', roleLetter("support\n"));
    try testing.expectEqual(null, roleLetter(""));
    try testing.expectEqual(null, roleLetter("zz"));
    try testing.expectEqual(null, roleLetter("X"));
    try testing.expectEqual(null, roleLetter("tasks"));
}

test "formatAge picks the largest whole unit" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("10s", formatAge(1000, 990, &buf));
    try testing.expectEqualStrings("5m", formatAge(1000, 700, &buf));
    try testing.expectEqualStrings("2h", formatAge(100000, 100000 - 7200, &buf));
    try testing.expectEqualStrings("11d", formatAge(1000000, 0, &buf));
    try testing.expectEqualStrings("0s", formatAge(10, 20, &buf));
    try testing.expectEqualStrings("0s", formatAge(10, 10, &buf));
    try testing.expectEqualStrings("59s", formatAge(59, 0, &buf));
    try testing.expectEqualStrings("1m", formatAge(60, 0, &buf));
    try testing.expectEqualStrings("59m", formatAge(3599, 0, &buf));
    try testing.expectEqualStrings("1h", formatAge(3600, 0, &buf));
    try testing.expectEqualStrings("23h", formatAge(86399, 0, &buf));
    try testing.expectEqualStrings("1d", formatAge(86400, 0, &buf));
}

test "formatAge fits the buffer for extreme inputs" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("9999999d", formatAge(std.math.maxInt(i64), std.math.minInt(i64), &buf));
    try testing.expectEqualStrings("0s", formatAge(std.math.minInt(i64), std.math.maxInt(i64), &buf));
}

test "counts ignores shell panes" {
    const rows = [_]snapshot.PaneRow{
        testRow("alpha", "%1", "claude", "needs", 1),
        testRow("alpha", "%2", "bash", "needs", 1),
        testRow("beta", "%3", "claude", "done", 1),
        testRow("beta", "%4", "opencode", "done", 1),
        testRow("beta", "%5", "fish", "done", 1),
        testRow("misc", "%6", "claude", "working", 1),
        testRow("misc", "%7", "claude", "idle", 1),
    };
    try testing.expectEqual(Counts{ .needs = 1, .done = 2 }, counts(&rows));
}

test "nextIndex steps past the current pane and wraps" {
    const rows = [_]snapshot.PaneRow{
        testRow("alpha", "%1", "claude", "needs", 1),
        testRow("beta", "%2", "claude", "done", 2),
        testRow("misc", "%3", "bash", "", 0),
    };
    const queue = [_]QueueItem{
        .{ .row = 0, .state = .needs, .since = 1 },
        .{ .row = 1, .state = .done, .since = 2 },
    };
    try testing.expectEqual(null, nextIndex(&.{}, &rows, "%1"));
    try testing.expectEqual(0, nextIndex(&queue, &rows, "%3"));
    try testing.expectEqual(0, nextIndex(&queue, &rows, ""));
    try testing.expectEqual(0, nextIndex(&queue, &rows, "%2"));
    try testing.expectEqual(1, nextIndex(&queue, &rows, "%1"));
    try testing.expectEqual(0, nextIndex(queue[0..1], &rows, "%1"));
}
