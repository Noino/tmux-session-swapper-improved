const std = @import("std");
const protocol = @import("protocol.zig");
const quote = @import("quote.zig");
const cli = @import("cli.zig");

pub const Control = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    parser: protocol.Parser,
    queue: std.Deque(protocol.Notification) = .empty,
    taken: ?protocol.Notification = null,
    connected: bool = true,

    // bounds memory when the caller never takes notifications
    const max_queued = 1024;

    pub fn connect(gpa: std.mem.Allocator, io: std.Io, socket_name: ?[]const u8, session_target: []const u8) !Control {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "tmux");
        if (socket_name) |s| try argv.appendSlice(gpa, &.{ "-L", s });
        // -E: the session keeps its environment, tssi's own may be stale
        try argv.appendSlice(gpa, &.{ "-C", "attach-session", "-E", "-t", session_target, "-f", "no-output,ignore-size,no-detach-on-destroy" });

        var self: Control = .{
            .gpa = gpa,
            .io = io,
            .child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }),
            .parser = .init(gpa),
        };
        errdefer self.close();

        const r = self.awaitReply(false) catch |err| switch (err) {
            error.Disconnected => return error.AttachFailed,
            else => return err,
        };
        defer self.freeReply(r);
        if (!r.ok) return error.AttachFailed;
        try self.queueBuffered();
        return self;
    }

    /// Sends one tmux command and waits for its reply, freed with `freeReply`.
    /// A second `;`-separated command on the same line would answer the next call instead.
    pub fn command(self: *Control, line: []const u8) !protocol.Reply {
        if (!isCommandLine(line)) return error.InvalidCommand;
        if (!self.connected) return error.Disconnected;
        self.send(line) catch |err| switch (err) {
            error.BrokenPipe => {
                self.connected = false;
                self.drainToEof();
                return error.Disconnected;
            },
            else => return err,
        };
        const r = try self.awaitReply(true);
        errdefer self.freeReply(r);
        try self.queueBuffered();
        return r;
    }

    pub fn freeReply(self: *Control, r: protocol.Reply) void {
        self.gpa.free(r.body);
    }

    /// Strings in the result stay valid until the next takeNotification or close.
    pub fn takeNotification(self: *Control) ?protocol.Notification {
        if (self.taken) |t| self.freeNotification(t);
        self.taken = self.queue.popFront();
        return self.taken;
    }

    pub fn close(self: *Control) void {
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        self.child.kill(self.io);
        if (self.taken) |t| self.freeNotification(t);
        while (self.queue.popFront()) |n| self.freeNotification(n);
        self.queue.deinit(self.gpa);
        self.parser.deinit();
        self.* = undefined;
    }

    fn send(self: *Control, line: []const u8) !void {
        const stdin = self.child.stdin.?;
        try stdin.writeStreamingAll(self.io, line);
        try stdin.writeStreamingAll(self.io, "\n");
    }

    fn awaitReply(self: *Control, from_client_only: bool) !protocol.Reply {
        while (true) {
            while (self.parser.next()) |ev| switch (ev) {
                .reply => |r| {
                    if (from_client_only and !r.from_client) continue;
                    return .{ .number = r.number, .ok = r.ok, .body = try self.gpa.dupe(u8, r.body), .from_client = r.from_client };
                },
                .notification => |n| {
                    try self.enqueue(n);
                    if (n == .exit) {
                        self.connected = false;
                        return error.Disconnected;
                    }
                },
            };
            try self.readMore();
        }
    }

    // replies left over here come from hooks or a second command on one line, so they are dropped
    fn queueBuffered(self: *Control) !void {
        while (self.parser.next()) |ev| switch (ev) {
            .reply => {},
            .notification => |n| {
                try self.enqueue(n);
                if (n == .exit) self.connected = false;
            },
        };
    }

    fn drainToEof(self: *Control) void {
        while (true) {
            self.queueBuffered() catch return;
            self.readMore() catch return;
        }
    }

    fn readMore(self: *Control) !void {
        var buf: [16 * 1024]u8 = undefined;
        const n = self.child.stdout.?.readStreaming(self.io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => {
                self.connected = false;
                return error.Disconnected;
            },
            else => return err,
        };
        try self.parser.feed(buf[0..n]);
    }

    fn enqueue(self: *Control, n: protocol.Notification) !void {
        if (self.queue.len >= max_queued) {
            if (self.queue.popFront()) |old| self.freeNotification(old);
        }
        const owned: protocol.Notification = switch (n) {
            .exit => |s| .{ .exit = try self.gpa.dupe(u8, s) },
            .session_changed => |s| .{ .session_changed = try self.gpa.dupe(u8, s) },
            .sessions_changed, .other => n,
        };
        errdefer self.freeNotification(owned);
        try self.queue.pushBack(self.gpa, owned);
    }

    fn freeNotification(self: *Control, n: protocol.Notification) void {
        switch (n) {
            .exit, .session_changed => |s| self.gpa.free(s),
            .sessions_changed, .other => {},
        }
    }
};

// tmux detaches on an empty line and never answers a blank or comment-only one
fn isCommandLine(line: []const u8) bool {
    if (std.mem.findScalar(u8, line, '\n') != null) return false;
    const t = std.mem.trim(u8, line, " \t");
    return t.len > 0 and t[0] != '#';
}

const testing = std.testing;

fn expectBody(c: *Control, line: []const u8, want: []const u8) !void {
    const r = try c.command(line);
    defer c.freeReply(r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings(want, r.body);
}

fn runLine(c: *Control, args: []const []const u8) !protocol.Reply {
    const line = try quote.join(testing.allocator, args);
    defer testing.allocator.free(line);
    return c.command(line);
}

test "command returns the reply body" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    try expectBody(&c, "display -p '#{session_name}'", "keep");
    try expectBody(&c, "display -p '#{session_name}'", "keep");
}

test "dotted and quoted session names list and kill by id" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();

    for ([_][]const u8{ "v1.2", "it's" }) |n| {
        const r = try runLine(&c, &.{ "new-session", "-d", "-s", n });
        defer c.freeReply(r);
        try testing.expect(r.ok);
    }

    {
        const r = try c.command("list-sessions -F '#{session_name}'");
        defer c.freeReply(r);
        try testing.expect(r.ok);
        try testing.expect(hasLine(r.body, "v1.2"));
        try testing.expect(hasLine(r.body, "it's"));
    }

    const id_reply = try runLine(&c, &.{ "display", "-p", "-t", "v1.2:", "#{session_id}" });
    const id = try testing.allocator.dupe(u8, id_reply.body);
    defer testing.allocator.free(id);
    c.freeReply(id_reply);
    try testing.expect(id.len > 1 and id[0] == '$');

    {
        const qid = try quote.quote(testing.allocator, id);
        defer testing.allocator.free(qid);
        const line = try std.fmt.allocPrint(testing.allocator, "kill-session -t {s}", .{qid});
        defer testing.allocator.free(line);
        const r = try c.command(line);
        defer c.freeReply(r);
        try testing.expect(r.ok);
    }

    const r = try c.command("list-sessions -F '#{session_name}'");
    defer c.freeReply(r);
    try testing.expect(!hasLine(r.body, "v1.2"));
    try testing.expect(hasLine(r.body, "it's"));
    try testing.expect(hasLine(r.body, "keep"));
}

test "control client survives killing its own session" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    {
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "new-session", "-d", "-s", "a" });
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "a:");
    defer c.close();
    try expectBody(&c, "display -p '#{session_name}'", "a");
    while (c.takeNotification()) |_| {}

    {
        const r = try c.command("kill-session -t a:");
        defer c.freeReply(r);
        try testing.expect(r.ok);
    }
    try expectBody(&c, "display -p '#{session_name}'", "keep");

    var saw_change = false;
    while (c.takeNotification()) |n| {
        if (n == .session_changed) saw_change = true;
        try testing.expect(n != .exit);
    }
    try testing.expect(saw_change);
}

test "error replies come back with ok false" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    const r = try c.command("no-such-command");
    defer c.freeReply(r);
    try testing.expect(!r.ok);
    try testing.expect(r.body.len > 0);
    try expectBody(&c, "display -p ok", "ok");
}

test "hook command output does not answer the next command" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    {
        // the delay makes the hook's reply block arrive after new-window's own reply
        const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "set-hook", "-g", "after-new-window", "if-shell 'sleep 0.3' 'display -p hooked'" });
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    {
        const r = try c.command("new-window -d");
        defer c.freeReply(r);
        try testing.expect(r.ok);
    }
    try expectBody(&c, "display -p next", "next");
}

test "blank and multi-line command lines are refused" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    try testing.expectError(error.InvalidCommand, c.command(""));
    try testing.expectError(error.InvalidCommand, c.command("  "));
    try testing.expectError(error.InvalidCommand, c.command("# just a comment"));
    try testing.expectError(error.InvalidCommand, c.command("display -p a\ndisplay -p b"));
    try expectBody(&c, "display -p still", "still");
}

test "attaching leaves the session's environment alone" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    // SSH_AUTH_SOCK is in tmux's default update-environment, an attach would copy the test's own value over it
    const set = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "set-environment", "-t", "keep", "SSH_AUTH_SOCK", "/session/agent.sock" });
    set.deinit(testing.allocator);
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep");
    defer c.close();
    const r = try cli.run(testing.allocator, testing.io, srv.name(), &.{ "show-environment", "-t", "keep", "SSH_AUTH_SOCK" });
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("SSH_AUTH_SOCK=/session/agent.sock\n", r.stdout);
}

test "connect to a missing session fails" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    try testing.expectError(error.AttachFailed, Control.connect(testing.allocator, testing.io, srv.name(), "nosuch:"));
}

test "exit ends the connection" {
    var srv = try cli.TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    var c = try Control.connect(testing.allocator, testing.io, srv.name(), "keep:");
    defer c.close();
    {
        const r = try c.command("detach-client");
        defer c.freeReply(r);
        try testing.expect(r.ok);
    }
    try testing.expectError(error.Disconnected, c.command("display -p x"));
    var saw_exit = false;
    while (c.takeNotification()) |n| {
        if (n == .exit) saw_exit = true;
    }
    try testing.expect(saw_exit);
    try testing.expectError(error.Disconnected, c.command("display -p y"));
}

fn hasLine(body: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (std.mem.eql(u8, l, want)) return true;
    }
    return false;
}
