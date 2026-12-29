const std = @import("std");

pub const Color = union(enum) { default, index: u8, rgb: [3]u8 };

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    strikethrough: bool = false,
};

// utf-8, no escapes
pub const Run = struct { style: Style, text: []const u8 };

pub const Line = struct { runs: []const Run };

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    lines: []const Line,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

const esc = 0x1b;

pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) !Parsed {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var b: Builder = .{ .gpa = gpa, .arena = arena.allocator() };
    defer b.deinit();

    var i: usize = 0;
    while (i < bytes.len) {
        switch (bytes[i]) {
            '\n' => {
                try b.endLine();
                i += 1;
            },
            '\t' => {
                try b.emit("        "[0 .. 8 - b.col % 8]);
                i += 1;
            },
            esc => i = b.escape(bytes, i + 1),
            // tmux marks line-drawing cells with SO and SI in a capture
            0x0e, 0x0f => {
                b.line_drawing = bytes[i] == 0x0e;
                i += 1;
            },
            0x20...0x7e => if (b.line_drawing) {
                try b.emit(decGraphic(bytes[i]) orelse bytes[i .. i + 1]);
                i += 1;
            } else {
                const start = i;
                while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x7e) i += 1;
                try b.emit(bytes[start..i]);
            },
            0x80...0xff => i += try b.utf8(bytes[i..]),
            else => i += 1,
        }
    }
    // a trailing newline or escape-only tail adds no line
    if (b.text.items.len > 0) try b.endLine();

    const lines = try b.arena.dupe(Line, b.lines.items);
    return .{ .arena = arena, .lines = lines };
}

/// The DEC special graphics character for `c`, as tmux draws it.
fn decGraphic(c: u8) ?[]const u8 {
    return switch (c) {
        '+' => "→",
        ',' => "←",
        '-' => "↑",
        '.' => "↓",
        '0' => "▮",
        '`' => "◆",
        'a' => "▒",
        'f' => "°",
        'g' => "±",
        'j' => "┘",
        'k' => "┐",
        'l' => "┌",
        'm' => "└",
        'n' => "┼",
        'o' => "⎺",
        'p' => "⎻",
        'q' => "─",
        'r' => "⎼",
        's' => "⎽",
        't' => "├",
        'u' => "┤",
        'v' => "┴",
        'w' => "┬",
        'x' => "│",
        'y' => "≤",
        'z' => "≥",
        '{' => "π",
        '|' => "≠",
        '}' => "£",
        '~' => "·",
        else => null,
    };
}

const Span = struct { style: Style, start: usize, end: usize };

const Builder = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    style: Style = .{},
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    lines: std.ArrayList(Line) = .empty,
    // codepoints on the current line, for tab stops
    col: usize = 0,
    // between SO and SI, carried across lines like tmux does
    line_drawing: bool = false,

    fn deinit(self: *Builder) void {
        self.text.deinit(self.gpa);
        self.spans.deinit(self.gpa);
        self.lines.deinit(self.gpa);
    }

    fn emit(self: *Builder, bytes: []const u8) !void {
        const start = self.text.items.len;
        try self.text.appendSlice(self.gpa, bytes);
        for (bytes) |c| {
            if (c & 0xc0 != 0x80) self.col += 1;
        }
        if (self.spans.items.len > 0) {
            const last = &self.spans.items[self.spans.items.len - 1];
            if (std.meta.eql(last.style, self.style)) {
                last.end = self.text.items.len;
                return;
            }
        }
        try self.spans.append(self.gpa, .{ .style = self.style, .start = start, .end = self.text.items.len });
    }

    fn endLine(self: *Builder) !void {
        const text = try self.arena.dupe(u8, self.text.items);
        const runs = try self.arena.alloc(Run, self.spans.items.len);
        for (self.spans.items, runs) |s, *r| r.* = .{ .style = s.style, .text = text[s.start..s.end] };
        try self.lines.append(self.gpa, .{ .runs = runs });
        self.text.clearRetainingCapacity();
        self.spans.clearRetainingCapacity();
        self.col = 0;
    }

    // returns the bytes consumed, emitting U+FFFD for one invalid byte
    fn utf8(self: *Builder, bytes: []const u8) !usize {
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 0;
        if (len < 2 or len > bytes.len) {
            try self.emit(&std.unicode.replacement_character_utf8);
            return 1;
        }
        const cp = switch (len) {
            2 => std.unicode.utf8Decode2(bytes[0..2].*),
            3 => std.unicode.utf8Decode3(bytes[0..3].*),
            else => std.unicode.utf8Decode4(bytes[0..4].*),
        } catch {
            try self.emit(&std.unicode.replacement_character_utf8);
            return 1;
        };
        // drop c1 controls like c0
        if (cp >= 0xa0) try self.emit(bytes[0..len]);
        return len;
    }

    // `start` is just past the ESC, the result is where parsing resumes
    fn escape(self: *Builder, bytes: []const u8, start: usize) usize {
        if (start >= bytes.len) return start;
        const c = bytes[start];
        if (c == '[') return self.csi(bytes, start + 1);
        if (std.mem.indexOfScalar(u8, "]PX^_", c) != null) return skipString(bytes, start + 1);
        return switch (c) {
            0x20...0x2f => skipNf(bytes, start),
            0x30...0x7e => start + 1,
            else => start,
        };
    }

    fn csi(self: *Builder, bytes: []const u8, start: usize) usize {
        var i = start;
        var plain = true;
        while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x3f) : (i += 1) {
            switch (bytes[i]) {
                '0'...'9', ';', ':' => {},
                else => plain = false,
            }
        }
        if (i >= bytes.len) return i;
        // a control byte aborts the sequence and is processed as itself
        if (bytes[i] < 0x40 or bytes[i] > 0x7e) return i;
        if (bytes[i] == 'm' and plain) self.sgr(bytes[start..i]);
        return i + 1;
    }

    fn sgr(self: *Builder, params: []const u8) void {
        const s = &self.style;
        var groups = std.mem.splitScalar(u8, params, ';');
        while (groups.next()) |group| {
            var subs = std.mem.splitScalar(u8, group, ':');
            const code = num(subs.first()) orelse continue;
            switch (code) {
                0 => s.* = .{},
                1 => s.bold = true,
                2 => s.dim = true,
                3 => s.italic = true,
                4 => s.underline = if (subs.next()) |kind| (num(kind) orelse 0) != 0 else true,
                7 => s.reverse = true,
                9 => s.strikethrough = true,
                21 => s.underline = true,
                22 => {
                    s.bold = false;
                    s.dim = false;
                },
                23 => s.italic = false,
                24 => s.underline = false,
                27 => s.reverse = false,
                29 => s.strikethrough = false,
                30...37 => s.fg = .{ .index = @intCast(code - 30) },
                39 => s.fg = .default,
                40...47 => s.bg = .{ .index = @intCast(code - 40) },
                49 => s.bg = .default,
                90...97 => s.fg = .{ .index = @intCast(code - 90 + 8) },
                100...107 => s.bg = .{ .index = @intCast(code - 100 + 8) },
                38, 48, 58 => {
                    const colon = std.mem.indexOfScalar(u8, group, ':') != null;
                    const color = (if (colon) colonColor(&subs) else semicolonColor(&groups)) orelse continue;
                    switch (code) {
                        38 => s.fg = color,
                        48 => s.bg = color,
                        else => {},
                    }
                },
                else => {},
            }
        }
    }
};

// osc, dcs, sos, pm and apc end at BEL or ST, or early at a newline or a new ESC
fn skipString(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len) : (i += 1) {
        switch (bytes[i]) {
            0x07 => return i + 1,
            '\n' => return i,
            esc => return if (i + 1 < bytes.len and bytes[i + 1] == '\\') i + 2 else i,
            else => {},
        }
    }
    return i;
}

// ESC, intermediates 0x20-0x2f, one final byte (charset designation and friends)
fn skipNf(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) i += 1;
    if (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x7e) i += 1;
    return i;
}

fn num(s: []const u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v *| 10 +| (c - '0');
    }
    return v;
}

fn byte(s: ?[]const u8) ?u8 {
    return std.math.cast(u8, num(s orelse return null) orelse return null);
}

// 38;5;N and 38;2;R;G;B: the arguments are the following groups
fn semicolonColor(groups: anytype) ?Color {
    switch (num(groups.next() orelse return null) orelse return null) {
        5 => return .{ .index = byte(groups.next()) orelse return null },
        2 => {
            const r = byte(groups.next());
            const g = byte(groups.next());
            const b = byte(groups.next());
            return .{ .rgb = .{ r orelse return null, g orelse return null, b orelse return null } };
        },
        else => return null,
    }
}

// 38:5:N, 38:2:CS:R:G:B and the common 38:2:R:G:B without the colour space slot
fn colonColor(subs: anytype) ?Color {
    switch (num(subs.next() orelse return null) orelse return null) {
        5 => return .{ .index = byte(subs.next()) orelse return null },
        2 => {
            var rest: [4]?u8 = undefined;
            var n: usize = 0;
            while (subs.next()) |v| : (n += 1) {
                if (n < rest.len) rest[n] = byte(v);
            }
            const rgb = switch (n) {
                3 => rest[0..3],
                0...2 => return null,
                else => rest[1..4],
            };
            return .{ .rgb = .{ rgb[0] orelse return null, rgb[1] orelse return null, rgb[2] orelse return null } };
        },
        else => return null,
    }
}

const testing = std.testing;

fn lineText(buf: []u8, line: Line) []const u8 {
    var n: usize = 0;
    for (line.runs) |r| {
        @memcpy(buf[n..][0..r.text.len], r.text);
        n += r.text.len;
    }
    return buf[0..n];
}

fn expectRun(run: Run, text: []const u8, style: Style) !void {
    try testing.expectEqualStrings(text, run.text);
    try testing.expectEqualDeep(style, run.style);
}

fn parseOne(bytes: []const u8) !Parsed {
    const p = try parse(testing.allocator, bytes);
    errdefer {
        var q = p;
        q.deinit();
    }
    try testing.expectEqual(@as(usize, 1), p.lines.len);
    return p;
}

fn styleOf(bytes: []const u8) !Style {
    var p = try parseOne(bytes);
    defer p.deinit();
    const runs = p.lines[0].runs;
    try testing.expect(runs.len > 0);
    return runs[runs.len - 1].style;
}

test "sgr colour splits runs" {
    var p = try parseOne("a\x1b[31mb\x1b[0mc");
    defer p.deinit();
    const runs = p.lines[0].runs;
    try testing.expectEqual(@as(usize, 3), runs.len);
    try expectRun(runs[0], "a", .{});
    try expectRun(runs[1], "b", .{ .fg = .{ .index = 1 } });
    try expectRun(runs[2], "c", .{});
}

test "line-drawing cells between SO and SI become box characters, across lines too" {
    // what capture-pane -e gives for a box drawn with ESC ( 0
    var p = try parse(testing.allocator, "\x0elqqk\x0f ok\n\x0ex\x0f mid \x0ex\nmq\x0fj\n");
    defer p.deinit();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("┌──┐ ok", lineText(&buf, p.lines[0]));
    try testing.expectEqualStrings("│ mid │", lineText(&buf, p.lines[1]));
    try testing.expectEqualStrings("└─j", lineText(&buf, p.lines[2]));
}

test "trailing newline adds no line" {
    var p = try parse(testing.allocator, "x\ny\n");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines.len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("x", lineText(&buf, p.lines[0]));
    try testing.expectEqualStrings("y", lineText(&buf, p.lines[1]));
}

test "empty middle line is kept" {
    var p = try parse(testing.allocator, "x\n\ny");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 3), p.lines.len);
    try testing.expectEqual(@as(usize, 0), p.lines[1].runs.len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("y", lineText(&buf, p.lines[2]));
}

test "empty input has no lines" {
    var p = try parse(testing.allocator, "");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 0), p.lines.len);
}

test "escape-only tail after last newline adds no line" {
    var p = try parse(testing.allocator, "x\n\x1b[0m");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.lines.len);
}

test "style carries across lines" {
    var p = try parse(testing.allocator, "\x1b[1mA\nB");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines.len);
    try expectRun(p.lines[0].runs[0], "A", .{ .bold = true });
    try expectRun(p.lines[1].runs[0], "B", .{ .bold = true });
}

test "256 and truecolour" {
    try testing.expectEqualDeep(Style{ .fg = .{ .index = 208 } }, try styleOf("\x1b[38;5;208mx"));
    try testing.expectEqualDeep(Style{ .fg = .{ .rgb = .{ 1, 2, 3 } } }, try styleOf("\x1b[38;2;1;2;3mx"));
    try testing.expectEqualDeep(Style{ .fg = .{ .rgb = .{ 1, 2, 3 } } }, try styleOf("\x1b[38:2::1:2:3mx"));
    try testing.expectEqualDeep(Style{ .bg = .{ .index = 4 } }, try styleOf("\x1b[48;5;4mx"));
    try testing.expectEqualDeep(Style{ .fg = .{ .index = 208 } }, try styleOf("\x1b[38:5:208mx"));
    try testing.expectEqualDeep(Style{ .bg = .{ .rgb = .{ 9, 8, 7 } } }, try styleOf("\x1b[48:2:9:8:7mx"));
}

test "bright and default colours" {
    try testing.expectEqualDeep(Style{ .fg = .{ .index = 8 } }, try styleOf("\x1b[90mx"));
    try testing.expectEqualDeep(Style{ .bg = .{ .index = 15 } }, try styleOf("\x1b[107mx"));
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[31;41m\x1b[39m\x1b[49mx"));
    try testing.expectEqualDeep(Style{ .bg = .{ .index = 1 } }, try styleOf("\x1b[31;41m\x1b[39mx"));
    try testing.expectEqualDeep(Style{ .fg = .{ .index = 1 } }, try styleOf("\x1b[31;41m\x1b[49mx"));
}

test "resets and attribute toggles" {
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[1;3;31mx\x1b[my"));
    try testing.expectEqualDeep(Style{ .italic = true }, try styleOf("\x1b[1;2;3m\x1b[22mx"));
    try testing.expectEqualDeep(Style{ .underline = true }, try styleOf("\x1b[4:3mx"));
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[4m\x1b[4:0mx"));
    try testing.expectEqualDeep(
        Style{ .reverse = true, .strikethrough = true },
        try styleOf("\x1b[7;9mx"),
    );
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[3;4;7;9m\x1b[23;24;27;29mx"));
}

test "combined sgr list" {
    try testing.expectEqualDeep(
        Style{ .bold = true, .underline = true, .fg = .{ .index = 208 }, .bg = .{ .rgb = .{ 1, 2, 3 } } },
        try styleOf("\x1b[1;38;5;208;48;2;1;2;3;4mx"),
    );
}

test "invalid colour arguments are ignored" {
    try testing.expectEqualDeep(Style{ .bold = true }, try styleOf("\x1b[38;5;300;1mx"));
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[38;5mx"));
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[99999999999999999999mx"));
}

test "underline colour arguments are consumed" {
    try testing.expectEqualDeep(Style{ .bold = true }, try styleOf("\x1b[58;5;1;1mx"));
    try testing.expectEqualDeep(Style{ .bold = true }, try styleOf("\x1b[58;2;1;1;1;1mx"));
}

test "private sgr-looking csi is not sgr" {
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[>4;1mx"));
    try testing.expectEqualDeep(Style{}, try styleOf("\x1b[?1mx"));
}

test "non-sgr csi and osc are dropped" {
    var buf: [64]u8 = undefined;
    {
        var p = try parseOne("a\x1b[2Kb\x1b[?2004hc");
        defer p.deinit();
        try testing.expectEqualStrings("abc", lineText(&buf, p.lines[0]));
        try testing.expectEqual(@as(usize, 1), p.lines[0].runs.len);
    }
    {
        var p = try parseOne("a\x1b]8;;http://x\x1b\\b\x1b]0;t\x07c");
        defer p.deinit();
        try testing.expectEqualStrings("abc", lineText(&buf, p.lines[0]));
    }
    {
        var p = try parseOne("a\x1bPq#0\x1b\\b\x1b(Bc\x1b7d\x1b_x\x1b\\e");
        defer p.deinit();
        try testing.expectEqualStrings("abcde", lineText(&buf, p.lines[0]));
    }
}

test "unterminated osc stops at newline" {
    var p = try parse(testing.allocator, "a\x1b]0;title\nb");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines.len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("a", lineText(&buf, p.lines[0]));
    try testing.expectEqualStrings("b", lineText(&buf, p.lines[1]));
}

test "a new escape ends an unterminated osc" {
    var p = try parseOne("a\x1b]0;t\x1b[1mb");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines[0].runs.len);
    try expectRun(p.lines[0].runs[1], "b", .{ .bold = true });
}

test "c1 controls are dropped" {
    var p = try parseOne("a\xc2\x85b\xc2\xa0");
    defer p.deinit();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("ab\xc2\xa0", lineText(&buf, p.lines[0]));
}

test "control bytes inside csi abort it" {
    var p = try parse(testing.allocator, "a\x1b[3\nb");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines.len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("b", lineText(&buf, p.lines[1]));
}

test "c0 controls dropped, utf-8 kept" {
    var p = try parseOne("a\rb\x01\x08\x7fcd\xc3\xa4\xe2\x82\xac");
    defer p.deinit();
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("abcd\xc3\xa4\xe2\x82\xac", lineText(&buf, p.lines[0]));
}

test "tab expands to the next multiple-of-8 column" {
    var buf: [64]u8 = undefined;
    {
        var p = try parseOne("a\tb");
        defer p.deinit();
        try testing.expectEqualStrings("a       b", lineText(&buf, p.lines[0]));
    }
    {
        var p = try parseOne("abcdefgh\tx");
        defer p.deinit();
        try testing.expectEqualStrings("abcdefgh        x", lineText(&buf, p.lines[0]));
    }
}

test "tab columns count codepoints and restart on each line" {
    var buf: [64]u8 = undefined;
    var p = try parse(testing.allocator, "\xc3\xa4\xe2\x82\xac\tx\n\tb\x1b[1m\t");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.lines.len);
    try testing.expectEqualStrings("\xc3\xa4\xe2\x82\xac      x", lineText(&buf, p.lines[0]));
    try testing.expectEqualStrings("        b       ", lineText(&buf, p.lines[1]));
}

test "tab after a style change keeps that style on the spaces" {
    var p = try parseOne("a\x1b[31m\tb");
    defer p.deinit();
    const runs = p.lines[0].runs;
    try testing.expectEqual(@as(usize, 2), runs.len);
    try expectRun(runs[0], "a", .{});
    try expectRun(runs[1], "       b", .{ .fg = .{ .index = 1 } });
}

test "invalid utf-8 becomes replacement character" {
    var p = try parseOne("a\xffb\xc3");
    defer p.deinit();
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a\xef\xbf\xbdb\xef\xbf\xbd", lineText(&buf, p.lines[0]));
}

test "same style merges across dropped escapes" {
    var p = try parseOne("a\x1b[2Kb\x1b[31m\x1b[39mc");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.lines[0].runs.len);
    try expectRun(p.lines[0].runs[0], "abc", .{});
}

test "truncated escape at end" {
    var p = try parseOne("a\x1b[");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.lines[0].runs.len);
    try expectRun(p.lines[0].runs[0], "a", .{});
    inline for (.{ "a\x1b", "a\x1b]0;t", "a\x1b[38;5", "a\x1b(", "a\x1bP" }) |input| {
        var q = try parseOne(input);
        defer q.deinit();
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("a", lineText(&buf, q.lines[0]));
    }
}

fn parseAndFree(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var p = try parse(gpa, bytes);
    p.deinit();
}

test "parse frees everything on allocation failure" {
    try testing.checkAllAllocationFailures(
        testing.allocator,
        parseAndFree,
        .{"a\x1b[31mb\x1b[0mc\n\x1b[1mline two\t\xc3\xa4\n\nfour"},
    );
}
