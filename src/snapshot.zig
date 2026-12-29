const std = @import("std");

pub const list_format: []const u8 =
    "#{session_id}\t#{session_name}\t#{@role}\t" ++
    "#{window_id}\t#{window_index}\t#{window_name}\t#{window_active}\t#{window_width}\t#{window_height}\t#{window_zoomed_flag}\t" ++
    "#{pane_id}\t#{pane_index}\t#{pane_active}\t#{pane_left}\t#{pane_top}\t#{pane_width}\t#{pane_height}\t" ++
    "#{pane_current_command}\t#{@agent_state}\t#{@agent_since}\t#{@agent_kind}\t#{@agent_msg}\t" ++
    "#{session_activity}\t#{@last_worked}\t#{@restored_at}\t#{pane_title}";

pub const PaneRow = struct {
    session_id: []const u8,
    session_name: []const u8,
    session_role: []const u8,
    window_id: []const u8,
    window_index: u32,
    window_name: []const u8,
    window_active: bool,
    window_width: u16,
    window_height: u16,
    window_zoomed: bool,
    pane_id: []const u8,
    pane_index: u32,
    pane_active: bool,
    pane_left: u16,
    pane_top: u16,
    pane_width: u16,
    pane_height: u16,
    current_command: []const u8,
    agent_state: []const u8,
    agent_since: i64,
    agent_kind: []const u8,
    agent_msg: []const u8,
    session_activity: i64 = 0,
    last_worked: i64 = 0,
    restored_at: i64 = 0,
    pane_title: []const u8,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const PaneRow,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn parse(gpa: std.mem.Allocator, output: []const u8) !Snapshot {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // rows slice into this copy so they outlive the caller's output buffer
    const text = try a.dupe(u8, output);
    var rows: std.ArrayList(PaneRow) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (parseRow(line)) |row| try rows.append(a, row);
    }
    return .{ .arena = arena, .rows = rows.items };
}

fn parseRow(line: []const u8) ?PaneRow {
    const names = comptime std.meta.fieldNames(PaneRow);
    var row: PaneRow = undefined;
    var fields = std.mem.splitScalar(u8, line, '\t');
    inline for (names, 0..) |name, i| {
        const raw = if (i + 1 < names.len)
            fields.next() orelse return null
        else if (fields.index == null)
            return null
        else
            // pane_title is free text and may contain tabs
            fields.rest();
        const T = @FieldType(PaneRow, name);
        @field(row, name) = if (T == []const u8)
            raw
        else if (T == bool)
            std.mem.eql(u8, raw, "1")
        else
            std.fmt.parseInt(T, raw, 10) catch 0;
    }
    return row;
}

const testing = std.testing;

const row_dotted = "$1\tv1.2\t\t@1\t0\tmain\t1\t200\t50\t0\t%1\t0\t1\t0\t0\t100\t50\t" ++
    "claude\tneeds\t1700000000\tclaude\tClaude needs your permission to use Bash\t1700000500\t1699990000\t1700000100\t✳ fix login";
const row_quote = "$2\tit's\tT\t@2\t3\teditor\t0\t80\t24\t1\t%12\t1\t0\t41\t2\t39\t22\t" ++
    "bash\t\t\t\t\t\t\t\tbuild";

test "list_format has one tab-separated field per PaneRow field, pane_title last" {
    try testing.expectEqual(std.meta.fieldNames(PaneRow).len - 1, std.mem.count(u8, list_format, "\t"));
    try testing.expect(std.mem.startsWith(u8, list_format, "#{session_id}\t#{session_name}\t#{@role}\t"));
    try testing.expect(std.mem.endsWith(u8, list_format, "\t#{@agent_msg}\t#{session_activity}\t#{@last_worked}\t#{@restored_at}\t#{pane_title}"));
}

test "parse reads every field of dotted and quoted session names" {
    var snap = try parse(testing.allocator, row_dotted ++ "\n" ++ row_quote ++ "\n");
    defer snap.deinit();
    try testing.expectEqual(2, snap.rows.len);

    const a = snap.rows[0];
    try testing.expectEqualStrings("$1", a.session_id);
    try testing.expectEqualStrings("v1.2", a.session_name);
    try testing.expectEqualStrings("", a.session_role);
    try testing.expectEqualStrings("@1", a.window_id);
    try testing.expectEqual(0, a.window_index);
    try testing.expectEqualStrings("main", a.window_name);
    try testing.expectEqual(true, a.window_active);
    try testing.expectEqual(200, a.window_width);
    try testing.expectEqual(50, a.window_height);
    try testing.expectEqual(false, a.window_zoomed);
    try testing.expectEqualStrings("%1", a.pane_id);
    try testing.expectEqual(0, a.pane_index);
    try testing.expectEqual(true, a.pane_active);
    try testing.expectEqual(0, a.pane_left);
    try testing.expectEqual(0, a.pane_top);
    try testing.expectEqual(100, a.pane_width);
    try testing.expectEqual(50, a.pane_height);
    try testing.expectEqualStrings("claude", a.current_command);
    try testing.expectEqualStrings("needs", a.agent_state);
    try testing.expectEqual(1700000000, a.agent_since);
    try testing.expectEqualStrings("claude", a.agent_kind);
    try testing.expectEqualStrings("Claude needs your permission to use Bash", a.agent_msg);
    try testing.expectEqual(1700000500, a.session_activity);
    try testing.expectEqual(1699990000, a.last_worked);
    try testing.expectEqual(1700000100, a.restored_at);
    try testing.expectEqualStrings("✳ fix login", a.pane_title);

    const b = snap.rows[1];
    try testing.expectEqualStrings("$2", b.session_id);
    try testing.expectEqualStrings("it's", b.session_name);
    try testing.expectEqualStrings("T", b.session_role);
    try testing.expectEqualStrings("@2", b.window_id);
    try testing.expectEqual(3, b.window_index);
    try testing.expectEqualStrings("editor", b.window_name);
    try testing.expectEqual(false, b.window_active);
    try testing.expectEqual(80, b.window_width);
    try testing.expectEqual(24, b.window_height);
    try testing.expectEqual(true, b.window_zoomed);
    try testing.expectEqualStrings("%12", b.pane_id);
    try testing.expectEqual(1, b.pane_index);
    try testing.expectEqual(false, b.pane_active);
    try testing.expectEqual(41, b.pane_left);
    try testing.expectEqual(2, b.pane_top);
    try testing.expectEqual(39, b.pane_width);
    try testing.expectEqual(22, b.pane_height);
    try testing.expectEqualStrings("bash", b.current_command);
    try testing.expectEqualStrings("", b.agent_state);
    try testing.expectEqual(0, b.agent_since);
    try testing.expectEqualStrings("", b.agent_kind);
    try testing.expectEqualStrings("", b.agent_msg);
    try testing.expectEqual(0, b.session_activity);
    try testing.expectEqual(0, b.last_worked);
    try testing.expectEqual(0, b.restored_at);
    try testing.expectEqualStrings("build", b.pane_title);
}

test "parse keeps session names with spaces and non-ascii bytes" {
    var snap = try parse(testing.allocator, "$6\twith space\t\t@6\t0\tw\t1\t10\t10\t0\t%6\t0\t1\t0\t0\t10\t10\tbash\t\t\t\t\t\t\t\tt\n" ++
        "$7\tä\tM\t@7\t0\tw\t1\t10\t10\t0\t%7\t0\t1\t0\t0\t10\t10\tbash\t\t\t\t\t\t\t\tt\n");
    defer snap.deinit();
    try testing.expectEqual(2, snap.rows.len);
    try testing.expectEqualStrings("with space", snap.rows[0].session_name);
    try testing.expectEqualStrings("ä", snap.rows[1].session_name);
    try testing.expectEqualStrings("M", snap.rows[1].session_role);
}

test "parse keeps a pane_title containing tabs whole" {
    var snap = try parse(testing.allocator, row_quote ++ "\twatch\tmode\n");
    defer snap.deinit();
    try testing.expectEqual(1, snap.rows.len);
    try testing.expectEqualStrings("build\twatch\tmode", snap.rows[0].pane_title);
}

test "parse keeps an empty pane_title" {
    var snap = try parse(testing.allocator, "$3\talpha\tB\t@3\t1\tw\t1\t10\t10\t0\t%3\t0\t1\t0\t0\t10\t10\tzsh\t\t\t\t\t\t\t\t");
    defer snap.deinit();
    try testing.expectEqual(1, snap.rows.len);
    try testing.expectEqualStrings("", snap.rows[0].pane_title);
    try testing.expectEqualStrings("zsh", snap.rows[0].current_command);
}

test "parse skips short rows and blank lines" {
    const short_by_one = "$9\tbeta\t\t@9\t0\tw\t1\t10\t10\t0\t%9\t0\t1\t0\t0\t10\t10\tbash\t\t\t\t\t\t\t";
    var snap = try parse(testing.allocator, row_dotted ++ "\n\n" ++ short_by_one ++ "\n$5\tmisc\n" ++ row_quote);
    defer snap.deinit();
    try testing.expectEqual(2, snap.rows.len);
    try testing.expectEqualStrings("v1.2", snap.rows[0].session_name);
    try testing.expectEqualStrings("it's", snap.rows[1].session_name);
}

test "parse turns bad numbers into 0" {
    var snap = try parse(testing.allocator, "$4\tDEV-1234\tT\t@4\tx\tw\tyes\t99999\t-1\tyes\t%4\t\t1\t0\t0\t10\t10\tclaude\tworking\tabc\tclaude\t\tx\t\t\ttitle");
    defer snap.deinit();
    const r = snap.rows[0];
    try testing.expectEqual(0, r.agent_since);
    try testing.expectEqual(0, r.session_activity);
    try testing.expectEqual(0, r.window_index);
    try testing.expectEqual(false, r.window_active);
    try testing.expectEqual(0, r.window_width);
    try testing.expectEqual(0, r.window_height);
    try testing.expectEqual(false, r.window_zoomed);
    try testing.expectEqual(0, r.pane_index);
    try testing.expectEqualStrings("working", r.agent_state);
}

test "parse copies its input so rows outlive the output buffer" {
    var buf: [row_quote.len]u8 = row_quote.*;
    var snap = try parse(testing.allocator, &buf);
    defer snap.deinit();
    @memset(&buf, 'x');
    try testing.expectEqualStrings("it's", snap.rows[0].session_name);
}

test "parse of empty output has no rows" {
    var snap = try parse(testing.allocator, "");
    defer snap.deinit();
    try testing.expectEqual(0, snap.rows.len);
}
