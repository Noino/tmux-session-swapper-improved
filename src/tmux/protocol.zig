const std = @import("std");

pub const Reply = struct {
    number: u64,
    ok: bool,
    body: []const u8,
    /// tmux flags 1: the control client sent this command. Hooks and the attach itself run with 0.
    from_client: bool = true,
};

pub const Notification = union(enum) {
    /// reason, empty when tmux gave none
    exit: []const u8,
    /// id (`$N`) of the session the control client moved to
    session_changed: []const u8,
    sessions_changed,
    other,
};

pub const Event = union(enum) {
    reply: Reply,
    notification: Notification,
};

pub const Parser = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// start of the first line not parsed yet
    pos: usize = 0,
    block: ?Block = null,

    const Block = struct { guard: Guard, body_start: usize };
    const Guard = struct { number: u64, from_client: bool };

    pub fn init(gpa: std.mem.Allocator) Parser {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Parser) void {
        self.buf.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn feed(self: *Parser, bytes: []const u8) !void {
        self.compact();
        try self.buf.appendSlice(self.gpa, bytes);
    }

    /// Slices in the event stay valid until the next feed or next call.
    pub fn next(self: *Parser) ?Event {
        while (std.mem.findScalarPos(u8, self.buf.items, self.pos, '\n')) |nl| {
            const start = self.pos;
            const line = self.buf.items[start..nl];
            self.pos = nl + 1;

            if (self.block) |b| {
                const ok = closes(line, b.guard.number) orelse continue;
                self.block = null;
                const body = if (start == b.body_start) "" else self.buf.items[b.body_start .. start - 1];
                return .{ .reply = .{ .number = b.guard.number, .ok = ok, .body = body, .from_client = b.guard.from_client } };
            }
            if (parseGuard(line, "%begin")) |g| {
                self.block = .{ .guard = g, .body_start = self.pos };
                continue;
            }
            // other lines outside a block are run-shell or hook output, not protocol
            if (std.mem.startsWith(u8, line, "%")) return .{ .notification = parseNotification(line) };
        }
        return null;
    }

    fn compact(self: *Parser) void {
        const keep = if (self.block) |b| b.body_start else self.pos;
        if (keep == 0) return;
        const rest = self.buf.items[keep..];
        std.mem.copyForwards(u8, self.buf.items[0..rest.len], rest);
        self.buf.shrinkRetainingCapacity(rest.len);
        self.pos -= keep;
        if (self.block) |*b| b.body_start = 0;
    }
};

// true for a matching %end, false for a matching %error, null for a body line
fn closes(line: []const u8, number: u64) ?bool {
    if (parseGuard(line, "%end")) |g| {
        if (g.number == number) return true;
    }
    if (parseGuard(line, "%error")) |g| {
        if (g.number == number) return false;
    }
    return null;
}

fn parseGuard(line: []const u8, comptime word: []const u8) ?Parser.Guard {
    if (!std.mem.startsWith(u8, line, word ++ " ")) return null;
    var it = std.mem.splitScalar(u8, line[word.len + 1 ..], ' ');
    var fields: [3]u64 = undefined;
    for (&fields) |*f| {
        f.* = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    }
    if (it.next() != null) return null;
    return .{ .number = fields[1], .from_client = fields[2] != 0 };
}

fn parseNotification(line: []const u8) Notification {
    const name, const rest = std.mem.cutScalar(u8, line, ' ') orelse .{ line, "" };
    if (std.mem.eql(u8, name, "%exit")) return .{ .exit = rest };
    if (std.mem.eql(u8, name, "%sessions-changed")) return .sessions_changed;
    if (std.mem.eql(u8, name, "%session-changed")) {
        const id, _ = std.mem.cutScalar(u8, rest, ' ') orelse .{ rest, "" };
        return .{ .session_changed = id };
    }
    return .other;
}

const testing = std.testing;

fn expectReply(ev: ?Event, number: u64, ok: bool, body: []const u8) !void {
    const e = ev orelse return error.TestExpectedEvent;
    try testing.expect(e == .reply);
    try testing.expectEqual(number, e.reply.number);
    try testing.expectEqual(ok, e.reply.ok);
    try testing.expectEqualStrings(body, e.reply.body);
}

fn expectNotification(ev: ?Event) !Notification {
    const e = ev orelse return error.TestExpectedEvent;
    try testing.expect(e == .notification);
    return e.notification;
}

test "a reply split at every byte yields one reply" {
    const input = "%begin 1 5 1\nx\ny\n%end 1 5 1\n";
    for (0..input.len + 1) |split| {
        var p = Parser.init(testing.allocator);
        defer p.deinit();
        try p.feed(input[0..split]);
        if (split < input.len) try testing.expect(p.next() == null);
        try p.feed(input[split..]);
        try expectReply(p.next(), 5, true, "x\ny");
        try testing.expect(p.next() == null);
    }
}

test "%error closes the block with ok false" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%begin 1 7 1\nparse error: unknown command: nope\n%error 1 7 1\n");
    try expectReply(p.next(), 7, false, "parse error: unknown command: nope");
    try testing.expect(p.next() == null);
}

test "an end line with another number stays in the body" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%begin 1 5 1\n%end 1 9 1\n%begin 1 5 1\n%end 1 5 1\n");
    try expectReply(p.next(), 5, true, "%end 1 9 1\n%begin 1 5 1");
    try testing.expect(p.next() == null);
}

test "empty body and empty lines inside the body" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%begin 1 3 1\n%end 1 3 1\n%begin 1 4 1\na\n\n%end 1 4 1\n");
    try expectReply(p.next(), 3, true, "");
    try expectReply(p.next(), 4, true, "a\n");
    try testing.expect(p.next() == null);
}

test "flags 0 marks a reply not sent by this client" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%begin 1 2 0\n%end 1 2 0\n%begin 1 3 1\n%end 1 3 1\n");
    const a = p.next().?;
    try testing.expect(!a.reply.from_client);
    const b = p.next().?;
    try testing.expect(b.reply.from_client);
}

test "%exit with and without a reason" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%exit reason\n");
    try testing.expectEqualStrings("reason", (try expectNotification(p.next())).exit);
    try p.feed("%exit\n");
    try testing.expectEqualStrings("", (try expectNotification(p.next())).exit);
    try testing.expect(p.next() == null);
}

test "%session-changed carries the session id" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%session-changed $1 v1.2\n");
    try testing.expectEqualStrings("$1", (try expectNotification(p.next())).session_changed);
}

test "%sessions-changed and unknown notifications" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%window-add @3\n%sessions-changed\n%session-changed-ish x\n");
    try testing.expect((try expectNotification(p.next())) == .other);
    try testing.expect((try expectNotification(p.next())) == .sessions_changed);
    try testing.expect((try expectNotification(p.next())) == .other);
    try testing.expect(p.next() == null);
}

test "hook output outside a block is skipped" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("hooked\n%begin 1 8 1\nkeep\n%end 1 8 1\n");
    try expectReply(p.next(), 8, true, "keep");
    try testing.expect(p.next() == null);
}

test "notifications and replies in order across feeds" {
    var p = Parser.init(testing.allocator);
    defer p.deinit();
    try p.feed("%begin 1 1 0\n%end 1 1 0\n%session-changed $0 keep\n%begin 1 2 1\nbig");
    try expectReply(p.next(), 1, true, "");
    try testing.expectEqualStrings("$0", (try expectNotification(p.next())).session_changed);
    try testing.expect(p.next() == null);
    try p.feed("ger\nline\n");
    try testing.expect(p.next() == null);
    try p.feed("%end 1 2 1\n%sessions-changed\n");
    try expectReply(p.next(), 2, true, "bigger\nline");
    try testing.expect((try expectNotification(p.next())) == .sessions_changed);
    try testing.expect(p.next() == null);
}
