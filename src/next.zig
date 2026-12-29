const std = @import("std");
const actions = @import("actions.zig");
const attention = @import("attention.zig");
const snapshot = @import("snapshot.zig");
const cli = @import("tmux/cli.zig");

pub const Options = struct { client: ?[]const u8 = null, socket: ?[]const u8 = null };

pub const empty_message = "no agents need you";

/// The pane to jump to from current_pane_id, borrowed from rows; null when no agent needs attention.
pub fn choose(gpa: std.mem.Allocator, rows: []const snapshot.PaneRow, current_pane_id: []const u8) !?snapshot.PaneRow {
    const queue = try attention.buildQueue(gpa, rows);
    defer gpa.free(queue);
    const i = attention.nextIndex(queue, rows, current_pane_id) orelse return null;
    return rows[queue[i].row];
}

/// Jumps the client to the next agent that needs attention, or tells it there is none.
pub fn run(gpa: std.mem.Allocator, io: std.Io, opts: Options, err: *std.Io.Writer) !u8 {
    const listed = try tmux(gpa, io, opts, err, &.{ "list-panes", "-a", "-F", snapshot.list_format }) orelse return 1;
    defer gpa.free(listed);
    var snap = try snapshot.parse(gpa, listed);
    defer snap.deinit();

    // display-message -c only picks where a message goes, its formats describe another client
    const current = try tmux(gpa, io, opts, err, if (opts.client == null)
        &.{ "display-message", "-p", "#{pane_id}" }
    else
        &.{ "list-clients", "-F", actions.clientFormat("#{pane_id}") }) orelse return 1;
    defer gpa.free(current);
    const pane = if (opts.client) |c| (actions.findClient(current, c) orelse {
        try err.print("tssi next: no client {s}\n", .{c});
        return 1;
    }).value else std.mem.trimEnd(u8, current, "\n");

    const client: []const []const u8 = if (opts.client) |c| &.{ "-c", c } else &.{};
    var argv: [5][]const u8 = undefined;
    var target_buf: [96]u8 = undefined;
    const out = if (try choose(gpa, snap.rows, std.mem.trimEnd(u8, pane, "\n"))) |row|
        // a bare pane id is ambiguous for a window linked into several sessions
        try tmux(gpa, io, opts, err, join(&argv, "switch-client", client, &.{ "-t", try std.fmt.bufPrint(&target_buf, "{s}:{s}.{s}", .{ row.session_id, row.window_id, row.pane_id }) }))
    else
        try tmux(gpa, io, opts, err, join(&argv, "display-message", client, &.{empty_message}));
    gpa.free(out orelse return 1);
    return 0;
}

fn join(buf: *[5][]const u8, name: []const u8, client: []const []const u8, rest: []const []const u8) []const []const u8 {
    buf[0] = name;
    @memcpy(buf[1..][0..client.len], client);
    @memcpy(buf[1 + client.len ..][0..rest.len], rest);
    return buf[0 .. 1 + client.len + rest.len];
}

// stdout of a tmux command, or null after reporting why it failed
fn tmux(gpa: std.mem.Allocator, io: std.Io, opts: Options, err: *std.Io.Writer, args: []const []const u8) !?[]u8 {
    const r = cli.run(gpa, io, opts.socket, args) catch |e| {
        try err.print("tssi next: tmux: {s}\n", .{@errorName(e)});
        return null;
    };
    defer gpa.free(r.stderr);
    if (r.code != 0) {
        defer gpa.free(r.stdout);
        try err.print("tssi next: {s} failed: {s}\n", .{ args[0], std.mem.trimEnd(u8, r.stderr, "\n") });
        return null;
    }
    return r.stdout;
}

const testing = std.testing;

fn fixture(text: []const u8) !snapshot.Snapshot {
    return snapshot.parse(testing.allocator, text);
}

fn line(comptime sid: []const u8, comptime name: []const u8, comptime pid: []const u8, comptime cmd: []const u8, comptime state: []const u8, comptime since: []const u8) []const u8 {
    return sid ++ "\t" ++ name ++ "\t\t@1\t0\tmain\t1\t80\t24\t0\t" ++ pid ++ "\t0\t1\t0\t0\t80\t24\t" ++ cmd ++ "\t" ++ state ++ "\t" ++ since ++ "\tclaude\t\t\t\t\ttitle\n";
}

const agents = line("$1", "alpha", "%1", "bash", "", "") ++
    line("$2", "v1.2", "%2", "claude", "done", "50") ++
    line("$2", "v1.2", "%3", "launch-agent", "needs", "100") ++
    line("$3", "beta", "%4", "opencode", "needs", "20") ++
    line("$3", "beta", "%5", "claude", "working", "5");

const stale = line("$1", "alpha", "%1", "bash", "needs", "5") ++ line("$2", "beta", "%2", "nvim", "", "");

test "no agents, or only stale ones on shell panes, gives nothing to jump to" {
    var snap = try fixture(stale);
    defer snap.deinit();
    try testing.expectEqual(null, try choose(testing.allocator, snap.rows, "%1"));
    try testing.expectEqual(null, try choose(testing.allocator, &.{}, "%1"));
}

test "from a pane outside the queue it jumps to the oldest needs" {
    var snap = try fixture(agents);
    defer snap.deinit();
    try testing.expectEqualStrings("%4", (try choose(testing.allocator, snap.rows, "%1")).?.pane_id);
    try testing.expectEqualStrings("%4", (try choose(testing.allocator, snap.rows, "%5")).?.pane_id);
    try testing.expectEqualStrings("%4", (try choose(testing.allocator, snap.rows, "")).?.pane_id);
}

test "from a queued pane it steps to the next one and wraps" {
    var snap = try fixture(agents);
    defer snap.deinit();
    try testing.expectEqualStrings("%3", (try choose(testing.allocator, snap.rows, "%4")).?.pane_id);
    try testing.expectEqualStrings("%2", (try choose(testing.allocator, snap.rows, "%3")).?.pane_id);
    try testing.expectEqualStrings("%4", (try choose(testing.allocator, snap.rows, "%2")).?.pane_id);
}

test "a pane of grouped sessions is one stop, so next moves on" {
    const grouped = comptime line("$1", "alpha", "%1", "claude", "needs", "5") ++
        line("$2", "beta", "%1", "claude", "needs", "5") ++
        line("$3", "misc", "%2", "claude", "done", "9");
    var snap = try fixture(grouped);
    defer snap.deinit();
    try testing.expectEqualStrings("%2", (try choose(testing.allocator, snap.rows, "%1")).?.pane_id);
    try testing.expectEqualStrings("%1", (try choose(testing.allocator, snap.rows, "%2")).?.pane_id);
}

test "run with no agents tells the server's client and exits 0" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    // no client is attached, so the message has nowhere to go but run still succeeds
    try testing.expectEqual(0, try run(testing.allocator, testing.io, .{ .socket = srv.name() }, &err.writer));
}

test "run reports a client that is not attached" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(1, try run(testing.allocator, testing.io, .{ .socket = srv.name(), .client = "/dev/pts/999" }, &err.writer));
    try testing.expectEqualStrings("tssi next: no client /dev/pts/999\n", err.written());
}

test "run reports an unreachable server" {
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(1, try run(testing.allocator, testing.io, .{ .socket = "tssi-test-no-such-server" }, &err.writer));
    try testing.expect(std.mem.startsWith(u8, err.written(), "tssi next: "));
}
