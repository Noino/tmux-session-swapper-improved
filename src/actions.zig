const std = @import("std");
const attention = @import("attention.zig");
const snapshot = @import("snapshot.zig");
const quote = @import("tmux/quote.zig");
const control = @import("tmux/control.zig");
const cli = @import("tmux/cli.zig");

pub const event_rm = "M-d amux-rm";
pub const event_rm_force = "M-D amux-rm-force";
pub const event_kill = "M-x raw-kill-session";

pub const log_name = "session-events.log";

/// ${XDG_STATE_HOME:-$HOME/.local/state}/amux, caller frees.
pub fn stateDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) return std.fs.path.join(gpa, &.{ xdg, "amux" });
    }
    const home = env.get("HOME") orelse "";
    if (home.len == 0) return error.NoStateDir;
    return std.fs.path.join(gpa, &.{ home, ".local", "state", "amux" });
}

/// True when amux's state dir exists; without amux there is no event log to keep.
pub fn eventLogRequired(io: std.Io, state_dir: ?[]const u8) bool {
    const dir = state_dir orelse return false;
    std.Io.Dir.cwd().access(io, dir, .{}) catch return false;
    return true;
}

/// Appends `<local time> picker:<action> session=<name>` to the event log, creating state_dir if missing.
pub fn logEvent(gpa: std.mem.Allocator, io: std.Io, state_dir: []const u8, action: []const u8, session_name: []const u8) !void {
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var ts_buf: [19]u8 = undefined;
    const ts = formatTimestamp(&ts_buf, now, localOffset(gpa, io, now));
    const line = try std.fmt.allocPrint(gpa, "{s} picker:{s} session={s}\n", .{ ts, action, session_name });
    defer gpa.free(line);

    try std.Io.Dir.cwd().createDirPath(io, state_dir);
    const path = try std.fs.path.join(gpa, &.{ state_dir, log_name });
    defer gpa.free(path);
    // O_APPEND keeps a single write atomic against amux appending to the same log
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    try file.writeStreamingAll(io, line);
}

/// The role letter amux recorded for the session, from <state_dir>/<name with / as ->/role.
pub fn roleFromStateFile(io: std.Io, state_dir: []const u8, session_name: []const u8) ?u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&path_buf);
    w.print("{s}/", .{state_dir}) catch return null;
    for (session_name) |c| w.writeByte(if (c == '/') '-' else c) catch return null;
    w.writeAll("/role") catch return null;
    var buf: [64]u8 = undefined;
    const raw = std.Io.Dir.cwd().readFile(io, w.buffered(), &buf) catch return null;
    return attention.roleLetter(raw);
}

/// `YYYY-MM-DDTHH:MM:SS` for epoch seconds shifted by a utc offset, clamped at the epoch.
pub fn formatTimestamp(buf: *[19]u8, epoch: i64, utc_offset: i32) []const u8 {
    const local: u64 = @intCast(@max(epoch +| utc_offset, 0));
    const es: std.time.epoch.EpochSeconds = .{ .secs = local };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        yd.year,              md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// The utc offset in effect at `epoch`: the last transition at or before it, else the first time type.
pub fn offsetAt(tz: std.tz.Tz, epoch: i64) i32 {
    var offset = if (tz.timetypes.len > 0) tz.timetypes[0].offset else 0;
    for (tz.transitions) |t| {
        if (t.ts > epoch) break;
        offset = t.timetype.offset;
    }
    return offset;
}

// past the last transition this keeps its offset, exact for the fat tzdata files distros ship
fn localOffset(gpa: std.mem.Allocator, io: std.Io, epoch: i64) i32 {
    const file = std.Io.Dir.openFileAbsolute(io, "/etc/localtime", .{}) catch return 0;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    var tz = std.tz.Tz.parse(gpa, &reader.interface) catch return 0;
    defer tz.deinit();
    return offsetAt(tz, epoch);
}

/// The first session in list order other than session_id, borrowed from rows.
pub fn firstOtherSession(rows: []const snapshot.PaneRow, session_id: []const u8) ?[]const u8 {
    for (rows) |r| {
        if (!std.mem.eql(u8, r.session_id, session_id)) return r.session_id;
    }
    return null;
}

/// `list-clients -F` format for findClient, ending with the field to look up.
pub fn clientFormat(comptime field: []const u8) []const u8 {
    return "#{client_tty}\t#{client_name}\t" ++ field;
}

pub const ClientInfo = struct { tty: []const u8, value: []const u8 };

/// The line of a clientFormat listing for a client given by tty or name, borrowed from listing.
pub fn findClient(listing: []const u8, client: []const u8) ?ClientInfo {
    if (client.len == 0) return null;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const tty = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        const value = fields.rest();
        if (std.mem.eql(u8, tty, client) or std.mem.eql(u8, name, client)) return .{ .tty = tty, .value = value };
    }
    return null;
}

/// Sets `@role` from the state file on sessions seen for the first time that have none.
pub const RoleFallback = struct {
    gpa: std.mem.Allocator,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(gpa: std.mem.Allocator) RoleFallback {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *RoleFallback) void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.deinit(self.gpa);
    }

    /// Returns true when it set a role, so the caller can take a fresh snapshot.
    pub fn apply(self: *RoleFallback, io: std.Io, ctl: *control.Control, state_dir: ?[]const u8, rows: []const snapshot.PaneRow) !bool {
        var changed = false;
        for (rows) |r| {
            if (self.seen.contains(r.session_id)) continue;
            const id = try self.gpa.dupe(u8, r.session_id);
            self.seen.put(self.gpa, id, {}) catch |e| {
                self.gpa.free(id);
                return e;
            };

            if (std.mem.trim(u8, r.session_role, &std.ascii.whitespace).len > 0) continue;
            const letter = roleFromStateFile(io, state_dir orelse continue, r.session_name) orelse continue;
            const line = try quote.join(self.gpa, &.{ "set-option", "-t", r.session_id, "@role", &.{letter} });
            defer self.gpa.free(line);
            const reply = try ctl.command(line);
            defer ctl.freeReply(reply);
            if (reply.ok) changed = true;
        }
        return changed;
    }
};

const testing = std.testing;

fn tmpPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

fn expectLogLine(line: []const u8, rest: []const u8) !void {
    try testing.expectEqual(19 + rest.len, line.len);
    for (line[0..19], "dddd-dd-ddTdd:dd:dd") |c, kind| {
        if (kind == 'd') try testing.expect(std.ascii.isDigit(c)) else try testing.expectEqual(kind, c);
    }
    try testing.expectEqualStrings(rest, line[19..]);
}

test "logEvent appends exact lines and creates the amux dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);
    const state_dir = try std.fs.path.join(testing.allocator, &.{ base, "state", "amux" });
    defer testing.allocator.free(state_dir);

    try logEvent(testing.allocator, testing.io, state_dir, event_rm, "alpha");
    try logEvent(testing.allocator, testing.io, state_dir, event_kill, "v1.2");
    try logEvent(testing.allocator, testing.io, state_dir, event_rm_force, "it's a/b");

    var content_buf: [512]u8 = undefined;
    const content = try tmp.dir.readFile(testing.io, "state/amux/" ++ log_name, &content_buf);
    var lines = std.mem.splitScalar(u8, content, '\n');
    try expectLogLine(lines.next().?, " picker:M-d amux-rm session=alpha");
    try expectLogLine(lines.next().?, " picker:M-x raw-kill-session session=v1.2");
    try expectLogLine(lines.next().?, " picker:M-D amux-rm-force session=it's a/b");
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expectEqual(null, lines.next());
}

test "the event log is required only where amux's state dir exists" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);
    const state_dir = try std.fs.path.join(testing.allocator, &.{ base, "amux" });
    defer testing.allocator.free(state_dir);

    try testing.expect(!eventLogRequired(testing.io, null));
    try testing.expect(!eventLogRequired(testing.io, state_dir));
    try tmp.dir.createDirPath(testing.io, "amux");
    try testing.expect(eventLogRequired(testing.io, state_dir));
}

test "formatTimestamp applies the offset" {
    var buf: [19]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00", formatTimestamp(&buf, 0, 0));
    try testing.expectEqualStrings("2023-11-14T22:13:20", formatTimestamp(&buf, 1700000000, 0));
    try testing.expectEqualStrings("2023-11-15T00:13:20", formatTimestamp(&buf, 1700000000, 7200));
    try testing.expectEqualStrings("2024-02-29T23:59:59", formatTimestamp(&buf, 1709251199, 0));
    try testing.expectEqualStrings("1970-01-01T00:00:00", formatTimestamp(&buf, 0, -5 * 3600));
}

test "offsetAt picks the last transition at or before the time" {
    var types = [_]std.tz.Timetype{
        .{ .offset = 3600, .flags = 0, .name_data = "CET\x00\x00\x00".* },
        .{ .offset = 7200, .flags = 1, .name_data = "CEST\x00\x00".* },
    };
    const transitions = [_]std.tz.Transition{
        .{ .ts = 1000, .timetype = &types[1] },
        .{ .ts = 2000, .timetype = &types[0] },
    };
    const tz: std.tz.Tz = .{ .allocator = testing.allocator, .transitions = &transitions, .timetypes = &types, .leapseconds = &.{}, .footer = null };
    try testing.expectEqual(3600, offsetAt(tz, 0));
    try testing.expectEqual(7200, offsetAt(tz, 1000));
    try testing.expectEqual(7200, offsetAt(tz, 1999));
    try testing.expectEqual(3600, offsetAt(tz, 2000));
    try testing.expectEqual(3600, offsetAt(tz, 99999));
    const fixed: std.tz.Tz = .{ .allocator = testing.allocator, .transitions = &.{}, .timetypes = types[1..], .leapseconds = &.{}, .footer = null };
    try testing.expectEqual(7200, offsetAt(fixed, 5));
}

test "roleFromStateFile reads the role word or letter" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);

    try tmp.dir.createDirPath(testing.io, "misc");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "misc/role", .data = "misc\n" });
    try tmp.dir.createDirPath(testing.io, "DEV-1234-alpha");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "DEV-1234-alpha/role", .data = "task" });
    try tmp.dir.createDirPath(testing.io, "beta");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "beta/role", .data = "nonsense\n" });

    try testing.expectEqual('M', roleFromStateFile(testing.io, base, "misc"));
    try testing.expectEqual('T', roleFromStateFile(testing.io, base, "DEV-1234/alpha"));
    try testing.expectEqual(null, roleFromStateFile(testing.io, base, "beta"));
    try testing.expectEqual(null, roleFromStateFile(testing.io, base, "v1.2"));
    try testing.expectEqual(null, roleFromStateFile(testing.io, "/nonexistent-tssi-dir", "misc"));
}

test "stateDir prefers XDG_STATE_HOME and falls back to HOME" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoStateDir, stateDir(testing.allocator, &env));

    try env.put("HOME", "/home/alpha");
    {
        const dir = try stateDir(testing.allocator, &env);
        defer testing.allocator.free(dir);
        try testing.expectEqualStrings("/home/alpha/.local/state/amux", dir);
    }
    try env.put("XDG_STATE_HOME", "");
    {
        const dir = try stateDir(testing.allocator, &env);
        defer testing.allocator.free(dir);
        try testing.expectEqualStrings("/home/alpha/.local/state/amux", dir);
    }
    try env.put("XDG_STATE_HOME", "/tmp/state");
    const dir = try stateDir(testing.allocator, &env);
    defer testing.allocator.free(dir);
    try testing.expectEqualStrings("/tmp/state/amux", dir);
}

fn row(session_id: []const u8, pane_id: []const u8) snapshot.PaneRow {
    return .{
        .session_id = session_id,
        .session_name = session_id,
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
        .current_command = "bash",
        .agent_state = "",
        .agent_since = 0,
        .agent_kind = "",
        .agent_msg = "",
        .pane_title = "",
    };
}

test "firstOtherSession takes list order and skips the removed session" {
    const rows = [_]snapshot.PaneRow{ row("$1", "%1"), row("$1", "%2"), row("$2", "%3"), row("$3", "%4") };
    try testing.expectEqualStrings("$2", firstOtherSession(&rows, "$1").?);
    try testing.expectEqualStrings("$1", firstOtherSession(&rows, "$2").?);
    try testing.expectEqualStrings("$1", firstOtherSession(&rows, "$9").?);
    try testing.expectEqual(null, firstOtherSession(rows[0..2], "$1"));
    try testing.expectEqual(null, firstOtherSession(&.{}, "$1"));
}

test "findClient matches the tty or the client name" {
    const listing = "/dev/pts/3\t/dev/pts/3\t$1\n\tclient-77\t$2\n/dev/pts/12\talpha-client\t$5";
    try testing.expectEqualDeep(ClientInfo{ .tty = "/dev/pts/3", .value = "$1" }, findClient(listing, "/dev/pts/3").?);
    try testing.expectEqualDeep(ClientInfo{ .tty = "/dev/pts/12", .value = "$5" }, findClient(listing, "alpha-client").?);
    try testing.expectEqualDeep(ClientInfo{ .tty = "", .value = "$2" }, findClient(listing, "client-77").?);
    try testing.expectEqual(null, findClient(listing, "/dev/pts/1"));
    try testing.expectEqual(null, findClient(listing, ""));
    try testing.expectEqual(null, findClient("", "/dev/pts/3"));
    try testing.expectEqualStrings("#{client_tty}\t#{client_name}\t#{pane_id}", clientFormat("#{pane_id}"));
}

fn showRole(srv: *cli.TestServer, target: []const u8) ![]u8 {
    const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "show-options", "-v", "-t", target, "@role" });
    defer testing.allocator.free(r.stderr);
    const out = std.mem.trimEnd(u8, r.stdout, "\n");
    std.mem.copyForwards(u8, r.stdout[0..out.len], out);
    return testing.allocator.realloc(r.stdout, out.len);
}

fn listRows(c: *control.Control) !snapshot.Snapshot {
    const line = try quote.join(testing.allocator, &.{ "list-panes", "-a", "-F", snapshot.list_format });
    defer testing.allocator.free(line);
    const r = try c.command(line);
    defer c.freeReply(r);
    try testing.expect(r.ok);
    return snapshot.parse(testing.allocator, r.body);
}

test "RoleFallback sets @role once per new session from the state file" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    for ([_][]const u8{ "v1.2", "beta", "misc" }) |n| {
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "new-session", "-d", "-s", n });
        r.deinit(testing.allocator);
    }
    {
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "set-option", "-t", "misc:", "@role", "B" });
        r.deinit(testing.allocator);
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);
    try tmp.dir.createDirPath(testing.io, "v1.2");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "v1.2/role", .data = "review\n" });
    try tmp.dir.createDirPath(testing.io, "misc");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "misc/role", .data = "misc\n" });

    var c = try control.Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    var fallback = RoleFallback.init(testing.allocator);
    defer fallback.deinit();

    {
        var snap = try listRows(&c);
        defer snap.deinit();
        try testing.expect(try fallback.apply(testing.io, &c, base, snap.rows));
    }
    {
        var snap = try listRows(&c);
        defer snap.deinit();
        try testing.expect(!try fallback.apply(testing.io, &c, base, snap.rows));
    }

    const dotted = try showRole(&srv, "v1.2:");
    defer testing.allocator.free(dotted);
    try testing.expectEqualStrings("R", dotted);
    const kept = try showRole(&srv, "misc:");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("B", kept);
    const none = try showRole(&srv, "beta:");
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);

    // a session that appears later still gets its role
    try tmp.dir.createDirPath(testing.io, "alpha");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "alpha/role", .data = "T" });
    {
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "new-session", "-d", "-s", "alpha" });
        r.deinit(testing.allocator);
    }
    var snap = try listRows(&c);
    defer snap.deinit();
    try testing.expect(try fallback.apply(testing.io, &c, base, snap.rows));
    const late = try showRole(&srv, "alpha:");
    defer testing.allocator.free(late);
    try testing.expectEqualStrings("T", late);
}

test "RoleFallback keeps a recorded session when setting its role fails" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);
    try tmp.dir.createDirPath(testing.io, "keep");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep/role", .data = "misc\n" });

    var c = try control.Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    var snap = try listRows(&c);
    defer snap.deinit();
    // the id and the map succeed, building the set-option line does not
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 2 });
    var fallback = RoleFallback.init(failing.allocator());
    defer fallback.deinit();
    try testing.expectError(error.OutOfMemory, fallback.apply(testing.io, &c, base, snap.rows));
    try testing.expect(fallback.seen.contains(snap.rows[0].session_id));
    try testing.expect(!try fallback.apply(testing.io, &c, base, snap.rows));
}

test "RoleFallback without a state dir only records sessions" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try control.Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    var fallback = RoleFallback.init(testing.allocator);
    defer fallback.deinit();
    var snap = try listRows(&c);
    defer snap.deinit();
    try testing.expect(!try fallback.apply(testing.io, &c, null, snap.rows));
    try testing.expectEqual(1, fallback.seen.count());
}
