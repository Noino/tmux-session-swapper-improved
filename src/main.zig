const std = @import("std");
const build_options = @import("build_options");
const vaxis = @import("vaxis");
const app = @import("app.zig");
const actions = @import("actions.zig");
const next = @import("next.zig");
const preview = @import("preview.zig");
const snapshot = @import("snapshot.zig");
const ui = @import("ui.zig");
const quote = @import("tmux/quote.zig");
const control = @import("tmux/control.zig");
const protocol = @import("tmux/protocol.zig");
const cli = @import("tmux/cli.zig");

pub const panic = vaxis.Panic;

// stderr is the picker's own terminal, so library log lines would draw over the ui
pub const std_options: std.Options = .{ .logFn = dropLog };

fn dropLog(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub const usage =
    \\usage: tssi [--client <tty>] [--socket <name>]
    \\       tssi next [--client <tty>] [--socket <name>]
    \\       tssi --version
    \\
;

pub const Options = next.Options;

const Command = union(enum) { exit: u8, picker: Options, next: Options };

fn dispatch(args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !Command {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try out.print("tssi {s}\n", .{build_options.version});
        return .{ .exit = 0 };
    }
    var rest = args[1..];
    const is_next = rest.len > 0 and std.mem.eql(u8, rest[0], "next");
    if (is_next) rest = rest[1..];
    const opts = parseOptions(rest) orelse {
        try err.writeAll(usage);
        return .{ .exit = 2 };
    };
    return if (is_next) .{ .next = opts } else .{ .picker = opts };
}

fn parseOptions(args: []const [:0]const u8) ?Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len or args[i + 1].len == 0) return null;
        const slot = if (std.mem.eql(u8, args[i], "--client"))
            &opts.client
        else if (std.mem.eql(u8, args[i], "--socket"))
            &opts.socket
        else
            return null;
        if (slot.* != null) return null;
        slot.* = args[i + 1];
    }
    return opts;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [256]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.File.Writer = .init(.stderr(), io, &err_buf);

    const code = switch (try dispatch(args, &out.interface, &err.interface)) {
        .exit => |c| c,
        .next => |opts| try next.run(init.gpa, io, opts, &err.interface),
        .picker => |opts| try runPicker(init, opts, &err.interface),
    };
    try out.interface.flush();
    try err.interface.flush();
    if (code != 0) std.process.exit(code);
}

const list_interval: std.Io.Duration = .fromMilliseconds(250);
const capture_interval: std.Io.Duration = .fromMilliseconds(200);
const tick_interval: std.Io.Duration = .fromMilliseconds(50);
const wheel_lines = 3;

const RmResult = struct {
    session_id: []u8,
    /// null when bash could not be started
    code: ?u8,
    stderr: []u8,

    fn destroy(r: *RmResult, gpa: std.mem.Allocator) void {
        gpa.free(r.session_id);
        gpa.free(r.stderr);
        gpa.destroy(r);
    }
};

const Removal = struct {
    id: []u8,
    name: []u8,

    fn init(gpa: std.mem.Allocator, ref: app.SessionRef) !Removal {
        const id = try gpa.dupe(u8, ref.id);
        errdefer gpa.free(id);
        return .{ .id = id, .name = try gpa.dupe(u8, ref.name) };
    }

    fn deinit(r: Removal, gpa: std.mem.Allocator) void {
        gpa.free(r.id);
        gpa.free(r.name);
    }
};

// runs amux rm $1 $4..., a failure goes to stderr or, once the picker has gone, to client $2 on server $3
const rm_script =
    \\name=$1 client=$2 socket=$3
    \\shift 3
    \\err=$(amux rm "$name" "$@" 2>&1 >/dev/null </dev/null)
    \\code=$?
    \\[ "$code" = 0 ] && exit 0
    \\trap '' PIPE
    \\exec 3>&2 2>/dev/null
    \\printf '%s\n' "$err" >&3 && exit "$code"
    \\msg="amux rm $name failed: ${err:-exit $code}"
    \\msg=${msg//$'\n'/ · }
    \\tmux=(tmux)
    \\[ -n "$socket" ] && tmux+=(-L "$socket")
    \\"${tmux[@]}" display-message -d 0 -c "$client" "${msg//"#"/"##"}"
    \\exit "$code"
;

// its own session keeps amux rm alive through the hangup when the popup closes
fn rmArgv(buf: *[10][]const u8, name: []const u8, client: []const u8, socket: ?[]const u8, force: bool) []const []const u8 {
    buf.* = .{ "setsid", "-w", "bash", "-lc", rm_script, "amux-rm", name, client, socket orelse "", "--force" };
    return if (force) buf[0..10] else buf[0..9];
}

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    tick,
    rm_done: *RmResult,
};

const Loop = vaxis.Loop(Event);

const Flow = enum { keep, quit };

const sort_option = "@tssi_sort";

const Context = struct {
    client_tty: []u8,
    session_id: []u8,

    fn deinit(c: Context, gpa: std.mem.Allocator) void {
        gpa.free(c.client_tty);
        gpa.free(c.session_id);
    }
};

// the client that opened the popup, or the one named by --client
fn startupContext(gpa: std.mem.Allocator, io: std.Io, opts: Options, err: *std.Io.Writer) !?Context {
    const args: []const []const u8 = if (opts.client == null)
        &.{ "display-message", "-p", "#{client_tty}\t#{session_id}" }
    else
        &.{ "list-clients", "-F", actions.clientFormat("#{session_id}") };
    const r = cli.run(gpa, io, opts.socket, args) catch |e| {
        try err.print("tssi: cannot run tmux: {s}\n", .{@errorName(e)});
        return null;
    };
    defer r.deinit(gpa);
    if (r.code != 0) {
        try err.print("tssi: {s}\n", .{std.mem.trimEnd(u8, r.stderr, "\n")});
        return null;
    }
    const out = std.mem.trimEnd(u8, r.stdout, "\n");
    const found: actions.ClientInfo = if (opts.client) |c|
        actions.findClient(out, c) orelse .{ .tty = "", .value = "" }
    else if (std.mem.cutScalar(u8, out, '\t')) |parts|
        .{ .tty = parts[0], .value = parts[1] }
    else
        .{ .tty = "", .value = "" };
    const client = if (found.tty.len > 0) found.tty else opts.client orelse "";
    const session = found.value;
    if (client.len == 0 or session.len == 0) {
        try err.writeAll("tssi: no tmux client to switch\n");
        return null;
    }
    const client_tty = try gpa.dupe(u8, client);
    errdefer gpa.free(client_tty);
    return .{ .client_tty = client_tty, .session_id = try gpa.dupe(u8, session) };
}

fn runPicker(init: std.process.Init, opts: Options, err: *std.Io.Writer) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    if ((init.environ_map.get("TMUX") orelse @as([]const u8, "")).len == 0) {
        try err.writeAll("tssi: not inside tmux\n");
        return 1;
    }
    const ctx = try startupContext(gpa, io, opts, err) orelse return 1;
    defer ctx.deinit(gpa);
    const state_dir: ?[]u8 = actions.stateDir(gpa, init.environ_map) catch null;
    defer if (state_dir) |d| gpa.free(d);

    var model: app.Model = try .init(gpa, ctx.session_id);
    const ctl = control.Control.connect(gpa, io, opts.socket, ctx.session_id) catch |e| {
        model.deinit();
        try err.print("tssi: cannot attach to tmux: {s}\n", .{@errorName(e)});
        return 1;
    };
    var p: Picker = .{
        .gpa = gpa,
        .io = io,
        .socket = opts.socket,
        .client = ctx.client_tty,
        .state_dir = state_dir,
        .ctl = ctl,
        .model = model,
        .preview = .init(gpa),
        .roles = .init(gpa),
    };
    defer p.deinit();
    p.guard(p.loadSort()) catch |e| return p.fail(err, e);
    p.guard(p.refreshList()) catch |e| return p.fail(err, e);
    p.guard(p.syncPreview(true)) catch |e| return p.fail(err, e);

    {
        var tty_buf: [4096]u8 = undefined;
        var tty = try vaxis.Tty.init(io, &tty_buf);
        defer tty.deinit();
        var vx = try vaxis.init(io, gpa, init.environ_map, .{});
        defer vx.deinit(gpa, tty.writer());
        p.loop_storage = .init(io, &tty, &vx);
        const loop = &p.loop_storage;
        p.loop = loop;
        try loop.installResizeHandler();
        defer loop.uninstallResizeHandler();
        try loop.start();
        defer loop.stop();
        try vx.enterAltScreen(tty.writer());
        try vx.queryTerminal(tty.writer(), .fromMilliseconds(250));
        try vx.setMouseMode(tty.writer(), true);

        var ticker = try io.concurrent(tickLoop, .{ io, loop, &p.tick_pending });
        defer ticker.cancel(io);

        p.run(&vx, &tty) catch |e| p.setFatal(e);
        // with nobody reading, a full queue would block an rm task's result post forever
        loop.stop();
    }
    if (p.rm_pending.load(.monotonic) > 0) {
        // amux rm runs in its own session and tells the client about a late failure itself
        const code = try p.report(err);
        try err.flush();
        std.process.exit(code);
    }
    p.drainRemovals();
    return p.report(err);
}

fn tickLoop(io: std.Io, loop: *Loop, pending: *std.atomic.Value(bool)) void {
    while (true) {
        io.sleep(tick_interval, .awake) catch return;
        // one queued tick is enough, a slow frame must not pile them up
        if (pending.swap(true, .acq_rel)) continue;
        const posted = loop.tryPostEvent(.tick) catch return;
        if (!posted) pending.store(false, .release);
    }
}

fn rmTask(gpa: std.mem.Allocator, io: std.Io, loop: *Loop, job: Removal, client: []const u8, socket: ?[]const u8, force: bool, pending: *std.atomic.Value(u32)) void {
    defer _ = pending.fetchSub(1, .monotonic);
    defer gpa.free(job.name);
    const result = gpa.create(RmResult) catch return gpa.free(job.id);
    result.* = .{ .session_id = job.id, .code = null, .stderr = &.{} };
    var argv: [10][]const u8 = undefined;
    if (std.process.run(gpa, io, .{ .argv = rmArgv(&argv, job.name, client, socket, force) })) |r| {
        gpa.free(r.stdout);
        result.stderr = r.stderr;
        result.code = cli.exitCode(r.term);
    } else |_| {}
    loop.postEvent(.{ .rm_done = result }) catch result.destroy(gpa);
}

const Picker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    socket: ?[]const u8,
    client: []const u8,
    state_dir: ?[]const u8,
    ctl: ?control.Control,
    model: app.Model,
    snap: ?snapshot.Snapshot = null,
    preview: preview.Preview,
    roles: actions.RoleFallback,
    ui_state: ui.State = .{},
    layout: ui.Layout = ui.computeLayout(0, 0),
    loop_storage: Loop = undefined,
    loop: ?*Loop = null,
    selected_kind: ?app.RowKind = null,
    spinner: usize = 0,
    last_list: std.Io.Timestamp = .zero,
    last_capture: std.Io.Timestamp = .zero,
    tick_pending: std.atomic.Value(bool) = .init(false),
    rm_group: std.Io.Group = .init,
    rm_pending: std.atomic.Value(u32) = .init(0),
    removing: std.ArrayList(Removal) = .empty,
    // the status shows removal progress, so a finished rm may replace it
    status_progress: bool = false,
    reconnected: bool = false,
    exit_reason: std.ArrayList(u8) = .empty,
    fatal: std.ArrayList(u8) = .empty,

    fn deinit(p: *Picker) void {
        p.rm_group.await(p.io) catch {};
        if (p.ctl) |*c| c.close();
        p.preview.deinit();
        p.model.deinit();
        if (p.snap) |*s| s.deinit();
        p.roles.deinit();
        for (p.removing.items) |r| r.deinit(p.gpa);
        p.removing.deinit(p.gpa);
        p.exit_reason.deinit(p.gpa);
        p.fatal.deinit(p.gpa);
    }

    fn run(p: *Picker, vx: *vaxis.Vaxis, tty: *vaxis.Tty) !void {
        var sized = false;
        while (true) {
            const ev = p.loop.?.nextEvent() catch |e| switch (e) {
                error.Closed, error.EndOfStream => return,
                else => return e,
            };
            var dirty = true;
            const flow: Flow = switch (ev) {
                .winsize => |ws| blk: {
                    try vx.resize(p.gpa, tty.writer(), ws);
                    p.layout = ui.computeLayout(ws.cols, ws.rows);
                    sized = true;
                    break :blk .keep;
                },
                .key_press => |k| blk: {
                    const was_reconnected = p.reconnected;
                    const flow = try p.guard(p.onKey(k));
                    // the key's action may have been cut off by the reset
                    if (p.reconnected and !was_reconnected) try p.setStatus("the tmux connection was reset · press the key again if it did nothing");
                    break :blk flow;
                },
                .mouse => |m| blk: {
                    dirty = try p.guard(p.onMouse(m));
                    break :blk .keep;
                },
                .tick => blk: {
                    dirty = try p.guard(p.onTick());
                    break :blk .keep;
                },
                .rm_done => |r| try p.guard(p.onRmDone(r)),
            };
            if (flow == .quit) return;
            if (dirty and sized) try p.render(vx, tty);
        }
    }

    fn render(p: *Picker, vx: *vaxis.Vaxis, tty: *vaxis.Tty) !void {
        ui.draw(vx.window(), &p.ui_state, .{
            .model = &p.model,
            .preview = &p.preview,
            .now = std.Io.Timestamp.now(p.io, .real).toSeconds(),
            .spinner = p.spinner,
            .version = build_options.version,
        });
        try vx.render(tty.writer());
    }

    /// Passes a handler's result through, turning one lost tmux connection into a reconnect.
    fn guard(p: *Picker, result: anytype) anyerror!@typeInfo(@TypeOf(result)).error_union.payload {
        return result catch |e| {
            if (e != error.Disconnected) return e;
            if (!p.reconnect()) return e;
            try p.refreshList();
            return switch (@typeInfo(@typeInfo(@TypeOf(result)).error_union.payload)) {
                .bool => true,
                .void => {},
                else => .keep,
            };
        };
    }

    fn reconnect(p: *Picker) bool {
        p.noteExit();
        if (p.reconnected) return false;
        p.reconnected = true;
        if (p.ctl) |*c| c.close();
        p.ctl = null;
        const r = cli.run(p.gpa, p.io, p.socket, &.{ "list-clients", "-F", actions.clientFormat("#{session_id}") }) catch return false;
        defer r.deinit(p.gpa);
        if (r.code != 0) return false;
        const session = (actions.findClient(std.mem.trimEnd(u8, r.stdout, "\n"), p.client) orelse return false).value;
        if (session.len == 0) return false;
        p.ctl = control.Control.connect(p.gpa, p.io, p.socket, session) catch return false;
        p.exit_reason.clearRetainingCapacity();
        return true;
    }

    fn noteExit(p: *Picker) void {
        const c = if (p.ctl) |*c| c else return;
        while (c.takeNotification()) |n| switch (n) {
            .exit => |reason| {
                p.exit_reason.clearRetainingCapacity();
                p.exit_reason.appendSlice(p.gpa, reason) catch {};
            },
            else => {},
        };
    }

    fn setFatal(p: *Picker, e: anyerror) void {
        p.fatal.clearRetainingCapacity();
        if (e == error.Disconnected) {
            const reason = if (p.exit_reason.items.len > 0) p.exit_reason.items else "connection closed";
            p.fatal.print(p.gpa, "lost the tmux connection: {s}", .{reason}) catch {};
        } else p.fatal.print(p.gpa, "{s}", .{@errorName(e)}) catch {};
    }

    fn fail(p: *Picker, err: *std.Io.Writer, e: anyerror) !u8 {
        p.setFatal(e);
        return p.report(err);
    }

    /// Prints the fatal error, if any, and returns the exit code.
    fn report(p: *Picker, err: *std.Io.Writer) !u8 {
        if (p.fatal.items.len == 0) return 0;
        try err.print("tssi: {s}\n", .{p.fatal.items});
        return 1;
    }

    /// Frees results posted before the loop stopped; call once no rm task is left.
    fn drainRemovals(p: *Picker) void {
        p.rm_group.await(p.io) catch {};
        while (p.loop.?.tryEvent() catch null) |ev| switch (ev) {
            .rm_done => |r| r.destroy(p.gpa),
            else => {},
        };
    }

    fn setStatus(p: *Picker, msg: []const u8) !void {
        try p.model.setStatus(msg);
        p.status_progress = false;
    }

    /// Replaces the status with the removals still running, or clears it.
    fn showProgress(p: *Picker) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(p.gpa);
        for (p.removing.items, 0..) |r, i| {
            try text.appendSlice(p.gpa, if (i == 0) "removing " else ", ");
            try text.appendSlice(p.gpa, r.name);
        }
        if (p.removing.items.len > 0) try text.appendSlice(p.gpa, "…");
        try p.model.setStatus(text.items);
        p.status_progress = true;
    }

    fn isRemoving(p: *const Picker, session_id: []const u8) bool {
        for (p.removing.items) |r| {
            if (std.mem.eql(u8, r.id, session_id)) return true;
        }
        return false;
    }

    fn forgetRemoval(p: *Picker, session_id: []const u8) void {
        for (p.removing.items, 0..) |r, i| {
            if (!std.mem.eql(u8, r.id, session_id)) continue;
            p.removing.orderedRemove(i).deinit(p.gpa);
            return;
        }
    }

    fn command(p: *Picker, args: []const []const u8) !protocol.Reply {
        const line = try quote.join(p.gpa, args);
        defer p.gpa.free(line);
        return p.ctl.?.command(line);
    }

    /// Runs a tmux command; on failure shows tmux's message and returns false.
    fn exec(p: *Picker, args: []const []const u8) !bool {
        const r = try p.command(args);
        defer p.ctl.?.freeReply(r);
        if (!r.ok) try p.setStatus(std.mem.trim(u8, r.body, " \n"));
        return r.ok;
    }

    // M-s stores the order in a global option, so the next popup opens with it
    fn loadSort(p: *Picker) !void {
        const r = try p.command(&.{ "show-options", "-gqv", sort_option });
        defer p.ctl.?.freeReply(r);
        if (!r.ok) return;
        p.model.sort = std.meta.stringToEnum(app.Sort, std.mem.trim(u8, r.body, " \n")) orelse .name;
    }

    fn fetchSnapshot(p: *Picker) !snapshot.Snapshot {
        const r = try p.command(&.{ "list-panes", "-a", "-F", snapshot.list_format });
        defer p.ctl.?.freeReply(r);
        if (!r.ok) return error.ListPanesFailed;
        return snapshot.parse(p.gpa, r.body);
    }

    fn refreshList(p: *Picker) !void {
        var snap = try p.fetchSnapshot();
        const set_role = p.roles.apply(p.io, &p.ctl.?, p.state_dir, snap.rows) catch |e| {
            snap.deinit();
            return e;
        };
        if (set_role) {
            snap.deinit();
            snap = try p.fetchSnapshot();
        }
        errdefer snap.deinit();
        try p.model.setSnapshot(&snap);
        if (p.snap) |*old| old.deinit();
        p.snap = snap;
        p.spinner +%= 1;
        p.last_list = .now(p.io, .awake);
        p.noteExit();
    }

    fn source(p: *Picker) preview.ControlSource {
        return .{ .ctl = &p.ctl.? };
    }

    /// Points the preview at the selection; a new selection goes live and captures at once, force only captures.
    fn syncPreview(p: *Picker, force: bool) !void {
        const t = p.model.target();
        var changed = try p.preview.setTarget(if (t) |x| x.window_id else null, if (t) |x| x.pane_id else "");
        // a queue row and its session's row can show the same pane
        const kind = if (p.model.selectedRow()) |i| p.model.rows()[i].kind else null;
        if (kind != p.selected_kind) {
            p.selected_kind = kind;
            p.preview.goLive();
            changed = true;
        }
        if (changed or force) try p.capture();
    }

    fn capture(p: *Picker) !void {
        p.last_capture = .now(p.io, .awake);
        const rows = if (p.snap) |s| s.rows else &.{};
        // a pane can close between the list refresh and its capture
        p.preview.refreshLive(p.source(), rows) catch |e| if (e != error.CaptureFailed) return e;
    }

    fn onTick(p: *Picker) !bool {
        p.tick_pending.store(false, .release);
        const now: std.Io.Timestamp = .now(p.io, .awake);
        var dirty = false;
        if (p.last_list.durationTo(now).nanoseconds >= list_interval.nanoseconds) {
            try p.refreshList();
            try p.syncPreview(false);
            dirty = true;
        }
        if (p.preview.mode() == .live and p.last_capture.durationTo(now).nanoseconds >= capture_interval.nanoseconds) {
            try p.capture();
            dirty = true;
        }
        return dirty;
    }

    fn onKey(p: *Picker, key: vaxis.Key) !Flow {
        var buf: [16]app.Key = undefined;
        for (ui.translateKey(key, &buf)) |k| {
            if (try p.perform(try p.model.handleKey(k)) == .quit) return .quit;
        }
        try p.syncPreview(false);
        return .keep;
    }

    /// Returns true when a press over the preview scrolled it or moved its focus.
    fn onMouse(p: *Picker, m: vaxis.Mouse) !bool {
        if (m.type != .press or !ui.contains(p.layout.preview, m.col, m.row)) return false;
        // the wheel and a click act on the pane under the pointer
        const refocused = if (ui.previewPaneAt(p.layout, &p.preview, m.col, m.row)) |i|
            try p.preview.focusPane(p.preview.panes()[i].pane_id)
        else
            false;
        switch (m.button) {
            .wheel_up => try p.scrollUp(wheel_lines),
            .wheel_down => try p.scrollDown(wheel_lines),
            else => return refocused,
        }
        return true;
    }

    fn onRmDone(p: *Picker, r: *RmResult) !Flow {
        defer r.destroy(p.gpa);
        p.forgetRemoval(r.session_id);
        if (r.code != 0) {
            var buf: [512]u8 = undefined;
            try p.setStatus(rmFailure(&buf, r.code, r.stderr));
        } else if (p.status_progress) try p.showProgress();
        try p.refreshList();
        try p.syncPreview(false);
        return .keep;
    }

    fn pageLines(p: *const Picker) usize {
        return @max(1, p.layout.previewInner().h / 2);
    }

    fn scrollUp(p: *Picker, lines: usize) !void {
        p.preview.scrollUp(p.source(), lines, p.layout.previewInner().h) catch |e| if (e != error.CaptureFailed) return e;
        if (p.preview.mode() == .live) try p.capture();
    }

    fn scrollDown(p: *Picker, lines: usize) !void {
        if (p.preview.mode() == .live) return;
        p.preview.scrollDown(lines);
        if (p.preview.mode() == .live) try p.capture();
    }

    fn perform(p: *Picker, action: app.Action) !Flow {
        switch (action) {
            .none => {},
            .quit => return .quit,
            .switch_to => |t| {
                // a pane focused in the preview wins over the row's own target
                const target = if (p.preview.focusOverridden()) p.preview.focusId() else if (t.agent) t.pane_id else t.session.id;
                if (try p.exec(&.{ "switch-client", "-c", p.client, "-t", target })) return .quit;
                try p.refreshList();
            },
            .rm => |ref| try p.remove(ref, false),
            .rm_force => |ref| try p.remove(ref, true),
            .kill => |ref| try p.kill(ref),
            .scroll_up => try p.scrollUp(p.pageLines()),
            .scroll_down => try p.scrollDown(p.pageLines()),
            .focus => |d| if (try p.preview.focusDirection(d)) try p.capture(),
            .sort => |s| _ = try p.exec(&.{ "set-option", "-g", sort_option, @tagName(s) }),
            .go_live => if (p.preview.mode() == .frozen) {
                p.preview.goLive();
                try p.capture();
            },
        }
        return .keep;
    }

    fn remove(p: *Picker, ref: app.SessionRef, force: bool) !void {
        if (p.isRemoving(ref.id)) return p.model.setStatusParts(&.{ "already removing ", ref.name });
        try p.showProgress();
        const entry: Removal = try .init(p.gpa, ref);
        var entry_kept = false;
        defer if (!entry_kept) entry.deinit(p.gpa);
        if (!try p.writeEventLog(if (force) actions.event_rm_force else actions.event_rm, entry.name)) return;
        try p.switchAway(entry.id);

        try p.removing.ensureUnusedCapacity(p.gpa, 1);
        const job: Removal = try .init(p.gpa, .{ .id = entry.id, .name = entry.name });
        _ = p.rm_pending.fetchAdd(1, .monotonic);
        if (p.rm_group.concurrent(p.io, rmTask, .{ p.gpa, p.io, p.loop.?, job, p.client, p.socket, force, &p.rm_pending })) |_| {
            p.removing.appendAssumeCapacity(entry);
            entry_kept = true;
            try p.showProgress();
        } else |_| {
            job.deinit(p.gpa);
            _ = p.rm_pending.fetchSub(1, .monotonic);
            try p.setStatus("cannot start amux rm");
        }
        try p.refreshList();
    }

    fn kill(p: *Picker, ref: app.SessionRef) !void {
        try p.showProgress();
        const id = try p.gpa.dupe(u8, ref.id);
        defer p.gpa.free(id);
        if (!try p.writeEventLog(actions.event_kill, ref.name)) return;
        try p.switchAway(id);
        _ = try p.exec(&.{ "kill-session", "-t", id });
        try p.refreshList();
    }

    /// Writes the event log line; without it the destructive action does not run.
    fn writeEventLog(p: *Picker, event: []const u8, name: []const u8) !bool {
        const dir = p.state_dir orelse {
            try p.setStatus("not removing: no state dir for the event log");
            return false;
        };
        actions.logEvent(p.gpa, p.io, dir, event, name) catch |e| {
            var buf: [256]u8 = undefined;
            try p.setStatus(std.fmt.bufPrint(&buf, "not removing: cannot write the event log ({s})", .{@errorName(e)}) catch "not removing: cannot write the event log");
            return false;
        };
        return true;
    }

    // the client must not be left on a session that is about to go away
    fn switchAway(p: *Picker, session_id: []const u8) !void {
        const r = try p.command(&.{ "list-clients", "-F", actions.clientFormat("#{session_id}") });
        defer p.ctl.?.freeReply(r);
        if (!r.ok) return;
        const current = actions.findClient(r.body, p.client) orelse return;
        if (!std.mem.eql(u8, current.value, session_id)) return;
        const rows = if (p.snap) |s| s.rows else &.{};
        const other = actions.firstOtherSession(rows, session_id) orelse return;
        _ = try p.exec(&.{ "switch-client", "-c", p.client, "-t", other });
    }
};

/// One status line for a failed amux rm: its stderr, else the exit code.
fn rmFailure(buf: []u8, code: ?u8, stderr: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var lines = std.mem.tokenizeAny(u8, stderr, "\r\n");
    var first = true;
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0) continue;
        if (!first) w.writeAll(" · ") catch break;
        w.writeAll(t) catch break;
        first = false;
    }
    if (first) {
        if (code) |c| w.print("amux rm failed (exit {d})", .{c}) catch {} else w.writeAll("amux rm failed to start") catch {};
    }
    return w.buffered();
}

const Captured = struct {
    result: Command,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn deinit(c: *Captured) void {
        c.out.deinit();
        c.err.deinit();
    }
};

fn capture(args: []const [:0]const u8) !Captured {
    var c: Captured = .{
        .result = undefined,
        .out = .init(std.testing.allocator),
        .err = .init(std.testing.allocator),
    };
    errdefer c.deinit();
    c.result = try dispatch(args, &c.out.writer, &c.err.writer);
    return c;
}

test {
    _ = @import("match.zig");
    _ = @import("ansi.zig");
    _ = @import("layout.zig");
    _ = @import("snapshot.zig");
    _ = @import("attention.zig");
    _ = @import("app.zig");
    _ = @import("preview.zig");
    _ = @import("actions.zig");
    _ = @import("next.zig");
    _ = @import("ui.zig");
    _ = @import("tmux/quote.zig");
    _ = @import("tmux/protocol.zig");
    _ = @import("tmux/control.zig");
    _ = @import("tmux/cli.zig");
}

test "--version prints the baked-in version and exits 0" {
    var c = try capture(&.{ "tssi", "--version" });
    defer c.deinit();
    try std.testing.expectEqual(Command{ .exit = 0 }, c.result);
    try std.testing.expectEqualStrings("tssi " ++ build_options.version ++ "\n", c.out.written());
    try std.testing.expectEqualStrings("", c.err.written());
}

test "no arguments opens the picker, flags pick the client and socket" {
    var c = try capture(&.{"tssi"});
    defer c.deinit();
    try std.testing.expectEqualDeep(Command{ .picker = .{} }, c.result);

    var d = try capture(&.{ "tssi", "--client", "/dev/pts/3", "--socket", "tssi-int-1" });
    defer d.deinit();
    try std.testing.expectEqualDeep(Command{ .picker = .{ .client = "/dev/pts/3", .socket = "tssi-int-1" } }, d.result);
    try std.testing.expectEqualStrings("", d.err.written());
}

test "next takes the same flags" {
    var c = try capture(&.{ "tssi", "next" });
    defer c.deinit();
    try std.testing.expectEqualDeep(Command{ .next = .{} }, c.result);

    var d = try capture(&.{ "tssi", "next", "--socket", "s", "--client", "/dev/pts/7" });
    defer d.deinit();
    try std.testing.expectEqualDeep(Command{ .next = .{ .client = "/dev/pts/7", .socket = "s" } }, d.result);
}

test "anything else prints usage to stderr and exits 2" {
    const cases = [_][]const [:0]const u8{
        &.{ "tssi", "bogus" },
        &.{ "tssi", "next", "extra" },
        &.{ "tssi", "--version", "extra" },
        &.{ "tssi", "--client" },
        &.{ "tssi", "--client", "" },
        &.{ "tssi", "--client", "a", "--client", "b" },
        &.{ "tssi", "next", "--socket" },
        &.{ "tssi", "--socket", "s", "next" },
    };
    for (cases) |args| {
        var c = try capture(args);
        defer c.deinit();
        try std.testing.expectEqual(Command{ .exit = 2 }, c.result);
        try std.testing.expectEqualStrings("", c.out.written());
        try std.testing.expectEqualStrings(usage, c.err.written());
    }
}

test "rmFailure prefers stderr and joins its lines" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("amux rm failed (exit 3)", rmFailure(&buf, 3, ""));
    try std.testing.expectEqualStrings("amux rm failed (exit 1)", rmFailure(&buf, 1, " \n\n"));
    try std.testing.expectEqualStrings("amux rm failed to start", rmFailure(&buf, null, ""));
    try std.testing.expectEqualStrings("refused: dirty worktree · see alpha", rmFailure(&buf, 1, "refused: dirty worktree\n  see alpha\n"));
    var small: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abcdefgh", rmFailure(&small, 1, "abcdefghij"));
}

test "rmArgv runs the rm script in its own session and passes --force only when asked" {
    var buf: [10][]const u8 = undefined;
    const plain = rmArgv(&buf, "v1.2", "/dev/pts/3", null, false);
    try std.testing.expectEqual(9, plain.len);
    try std.testing.expectEqualStrings("setsid", plain[0]);
    try std.testing.expectEqualStrings("-lc", plain[3]);
    try std.testing.expectEqualStrings("v1.2", plain[6]);
    try std.testing.expectEqualStrings("/dev/pts/3", plain[7]);
    try std.testing.expectEqualStrings("", plain[8]);
    const force = rmArgv(&buf, "alpha", "/dev/pts/3", "tssi-int-1", true);
    try std.testing.expectEqual(10, force.len);
    try std.testing.expectEqualStrings("tssi-int-1", force[8]);
    try std.testing.expectEqualStrings("--force", force[9]);
}
