const std = @import("std");

pub const Result = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// Runs `tmux [-L socket_name] args...` to completion. Free the result with `deinit`.
pub fn run(gpa: std.mem.Allocator, io: std.Io, socket_name: ?[]const u8, args: []const []const u8) !Result {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "tmux");
    if (socket_name) |s| try argv.appendSlice(gpa, &.{ "-L", s });
    try argv.appendSlice(gpa, args);

    const r = try std.process.run(gpa, io, .{ .argv = argv.items });
    return .{ .code = exitCode(r.term), .stdout = r.stdout, .stderr = r.stderr };
}

pub fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal, .stopped => |sig| 128 +| @as(u8, @truncate(@backingInt(sig))),
        .unknown => 255,
    };
}

/// True when `tmux -V` output names at least major.minor; unknown spellings such as `tmux master` pass.
pub fn versionAtLeast(version_output: []const u8, major: u32, minor: u32) bool {
    const text = std.mem.trim(u8, version_output, " \n");
    const start = std.mem.indexOfAny(u8, text, "0123456789") orelse return true;
    var parts = std.mem.tokenizeAny(u8, text[start..], ".abcdefghijklmnopqrstuvwxyz-");
    const got_major = std.fmt.parseInt(u32, parts.next() orelse return true, 10) catch return true;
    const got_minor = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    return got_major > major or (got_major == major and got_minor >= minor);
}

/// The control client survives killing its own session only with `no-detach-on-destroy`, new in tmux 3.6.
pub const min_major = 3;
pub const min_minor = 6;

/// Throwaway tmux server on its own socket for integration tests, with one session `keep`.
pub const TestServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    socket_path: []u8 = &.{},

    var seq: std.atomic.Value(u32) = .init(0);

    pub fn start(gpa: std.mem.Allocator, io: std.Io) !TestServer {
        var self: TestServer = .{ .gpa = gpa, .io = io };
        const pid = std.os.linux.getpid();
        const n = seq.fetchAdd(1, .monotonic);
        self.name_len = (try std.fmt.bufPrint(&self.name_buf, "tssi-test-{d}-{d}", .{ pid, n })).len;

        const v = run(gpa, io, null, &.{"-V"}) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("skipping: tmux not found on PATH\n", .{});
                return error.SkipZigTest;
            },
            else => return err,
        };
        defer v.deinit(gpa);
        if (!versionAtLeast(v.stdout, min_major, min_minor)) {
            std.debug.print("skipping: tssi needs tmux {d}.{d} or newer, found {s}", .{ min_major, min_minor, v.stdout });
            return error.SkipZigTest;
        }

        const r = try run(gpa, io, self.name(), &.{ "-f", "/dev/null", "new-session", "-d", "-s", "keep" });
        defer r.deinit(gpa);
        if (r.code != 0) {
            std.debug.print("tmux new-session failed: {s}\n", .{r.stderr});
            return error.TestServerFailed;
        }
        errdefer self.stop();

        const p = try run(gpa, io, self.name(), &.{ "display", "-p", "#{socket_path}" });
        defer p.deinit(gpa);
        self.socket_path = try gpa.dupe(u8, std.mem.trimEnd(u8, p.stdout, "\n"));
        return self;
    }

    pub fn name(self: *const TestServer) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn stop(self: *TestServer) void {
        if (run(self.gpa, self.io, self.name(), &.{"kill-server"})) |r| r.deinit(self.gpa) else |_| {}
        // tmux leaves the socket file behind
        if (self.socket_path.len > 0) {
            std.Io.Dir.deleteFileAbsolute(self.io, self.socket_path) catch {};
            self.gpa.free(self.socket_path);
            self.socket_path = &.{};
        }
    }
};

const testing = std.testing;

test "versionAtLeast reads tmux -V output" {
    try testing.expect(versionAtLeast("tmux 3.8\n", 3, 6));
    try testing.expect(versionAtLeast("tmux 3.6a\n", 3, 6));
    try testing.expect(versionAtLeast("tmux 4.0", 3, 6));
    try testing.expect(versionAtLeast("tmux next-3.7", 3, 6));
    try testing.expect(versionAtLeast("tmux master", 3, 6));
    try testing.expect(!versionAtLeast("tmux 3.5a\n", 3, 6));
    try testing.expect(!versionAtLeast("tmux 3.4", 3, 6));
    try testing.expect(!versionAtLeast("tmux 2.9", 3, 6));
}

test "run returns stdout and exit code 0" {
    var srv = try TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    const r = try run(testing.allocator, testing.io, srv.name(), &.{ "display", "-p", "#{session_name}" });
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("keep\n", r.stdout);
}

test "run reports an unknown session target as exit code 1 with stderr" {
    var srv = try TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    // display-message ignores a missing -t target on tmux 3.8, list-windows does not
    const r = try run(testing.allocator, testing.io, srv.name(), &.{ "list-windows", "-t", "nosuch:" });
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(r.stderr.len > 0);
}

test "run passes odd session names through untouched" {
    var srv = try TestServer.start(testing.allocator, testing.io);
    defer srv.stop();
    const names = [_][]const u8{ "v1.2", "it's", "with space", "ä" };
    for (names) |n| {
        const r = try run(testing.allocator, testing.io, srv.name(), &.{ "new-session", "-d", "-s", n });
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    for (names) |n| {
        const target = try std.fmt.allocPrint(testing.allocator, "{s}:", .{n});
        defer testing.allocator.free(target);
        const r = try run(testing.allocator, testing.io, srv.name(), &.{ "display", "-p", "-t", target, "#{session_name}" });
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings(n, std.mem.trimEnd(u8, r.stdout, "\n"));
    }
}
