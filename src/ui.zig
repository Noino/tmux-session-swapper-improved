const std = @import("std");
const vaxis = @import("vaxis");
const app = @import("app.zig");
const ansi = @import("ansi.zig");
const attention = @import("attention.zig");
const layout = @import("layout.zig");
const preview = @import("preview.zig");
const snapshot = @import("snapshot.zig");

const Rect = layout.Rect;
const Style = vaxis.Style;

fn rgb(v: u24) vaxis.Color {
    return vaxis.Color.rgbFromUint(v);
}

pub const palette = struct {
    pub const needs = rgb(0xeb6f92);
    pub const done = rgb(0xa6da95);
    pub const working = rgb(0x7aa2f7);

    pub fn role(letter: u8) vaxis.Color {
        return switch (letter) {
            'B' => rgb(0x569fba),
            'T' => rgb(0x8fbf7f),
            'R' => rgb(0xf6c177),
            'S' => rgb(0x9ccfd8),
            'P' => rgb(0xc4a7e7),
            else => rgb(0x6e6a86),
        };
    }
};

pub const spinner_frames = [_][]const u8{ "◐", "◓", "◑", "◒" };

pub const hints = "enter switch · M-d rm · M-D force rm · M-x kill · M-s sort · M-arrows/click focus pane · pgup/wheel scroll · esc quit";

pub const Layout = struct {
    list: Rect,
    preview: Rect,
    footer_y: ?u16,

    pub fn listInner(self: Layout) Rect {
        return inner(self.list);
    }

    pub fn previewInner(self: Layout) Rect {
        return inner(self.preview);
    }
};

fn inner(r: Rect) Rect {
    if (r.w < 2 or r.h < 2) return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
    return .{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 };
}

/// List box on the left third (at least 24 columns), preview box on the rest, footer on the last row.
pub fn computeLayout(w: u16, h: u16) Layout {
    const box_h = h -| 1;
    const list_w = @min(w, @max(w / 3, 24));
    return .{
        .list = .{ .x = 0, .y = 0, .w = list_w, .h = box_h },
        .preview = .{ .x = list_w, .y = 0, .w = w - list_w, .h = box_h },
        .footer_y = if (h == 0) null else h - 1,
    };
}

pub fn contains(r: Rect, col: i16, row: i16) bool {
    return col >= r.x and row >= r.y and col < @as(i32, r.x) + r.w and row < @as(i32, r.y) + r.h;
}

/// Keeps the list scrolled so the selection stays visible across frames.
pub const State = struct { list_top: usize = 0 };

pub const Frame = struct {
    model: *const app.Model,
    preview: *const preview.Preview,
    /// epoch seconds, for agent ages
    now: i64,
    spinner: usize,
    version: []const u8 = "",
};

pub fn draw(win: vaxis.Window, state: *State, f: Frame) void {
    win.clear();
    win.hideCursor();
    const lay = computeLayout(win.width, win.height);
    drawList(win, state, lay, f);
    drawPreview(win, lay, f);
    drawFooter(win, lay, f);
}

/// Translates a key press into picker keys; typed text can give several.
pub fn translateKey(key: vaxis.Key, out: *[16]app.Key) []const app.Key {
    const K = vaxis.Key;
    const cp = key.codepoint;
    if (key.mods.ctrl) {
        if (key.mods.alt or cp >= 0x80 or !std.ascii.isAlphabetic(@intCast(cp))) return out[0..0];
        out[0] = .{ .ctrl = std.ascii.toLower(@intCast(cp)) };
        return out[0..1];
    }
    const special: ?app.Key = switch (cp) {
        K.enter, K.kp_enter => .enter,
        K.escape => if (key.mods.alt) null else .esc,
        K.backspace => .backspace,
        K.up, K.kp_up => if (key.mods.alt) .{ .focus = .up } else .up,
        K.down, K.kp_down => if (key.mods.alt) .{ .focus = .down } else .down,
        K.left, K.kp_left => if (key.mods.alt) .{ .focus = .left } else null,
        K.right, K.kp_right => if (key.mods.alt) .{ .focus = .right } else null,
        K.page_up, K.kp_page_up => .page_up,
        K.page_down, K.kp_page_down => .page_down,
        K.end, K.kp_end => .end,
        K.tab => null,
        else => if (cp >= 57344 and cp <= 63743) null else return typed(key, out),
    };
    const k = special orelse return out[0..0];
    out[0] = k;
    return out[0..1];
}

fn typed(key: vaxis.Key, out: *[16]app.Key) []const app.Key {
    if (key.mods.alt) {
        var c = key.codepoint;
        if (key.mods.shift) c = key.shifted_codepoint orelse if (c < 0x80) std.ascii.toUpper(@intCast(c)) else c;
        if (c < 0x21 or c > 0x7e) return out[0..0];
        out[0] = .{ .alt = @intCast(c) };
        return out[0..1];
    }
    if (key.text) |text| {
        var n: usize = 0;
        const view = std.unicode.Utf8View.init(text) catch return out[0..0];
        var it = view.iterator();
        while (it.nextCodepoint()) |c| {
            if (n == out.len) break;
            out[n] = .{ .char = c };
            n += 1;
        }
        return out[0..n];
    }
    if (key.codepoint < 0x20 or key.codepoint == vaxis.Key.multicodepoint) return out[0..0];
    out[0] = .{ .char = key.codepoint };
    return out[0..1];
}

/// Drops leading spinner glyphs, symbols and spaces that agents put in front of a pane title.
pub fn stripTitle(title: []const u8) []const u8 {
    var i: usize = 0;
    while (i < title.len) {
        const len = std.unicode.utf8ByteSequenceLength(title[i]) catch return title[i..];
        if (i + len > title.len) return title[i..];
        const cp = std.unicode.utf8Decode(title[i..][0..len]) catch return title[i..];
        if (!isDecoration(cp)) return title[i..];
        i += len;
    }
    return title[i..];
}

fn isDecoration(cp: u21) bool {
    if (cp < 0x80) return !std.ascii.isAlphanumeric(@intCast(cp));
    return switch (cp) {
        // latin-1 symbols, general punctuation through dingbats and braille, cjk punctuation, emoji
        0xa0...0xbf, 0x2000...0x2bff, 0x2e00...0x2e7f, 0x3000...0x303f, 0xfe00...0xfe0f, 0x1f000...0x1faff => true,
        else => false,
    };
}

/// The confirmation question for an open prompt, in pieces that outlive the frame.
pub fn promptParts(p: app.Prompt) [3][]const u8 {
    return switch (p.kind) {
        .force_rm => .{ "FORCE delete '", p.session.name, "'? uncommitted/unpushed work is lost. [y/N]" },
        .kill => .{ "RAW kill '", p.session.name, "'? worktrees are NOT cleaned up. [y/N]" },
    };
}

const ascii_graphemes: [128][1]u8 = blk: {
    var table: [128][1]u8 = undefined;
    for (&table, 0..) |*c, i| c.* = .{i};
    break :blk table;
};

// a cell keeps a pointer to its text until render, so ascii from short-lived buffers gets a static copy
fn stable(grapheme: []const u8) []const u8 {
    if (grapheme.len == 1 and grapheme[0] < 0x80) return &ascii_graphemes[grapheme[0]];
    return grapheme;
}

/// Writes graphemes left to right on one row, never past `end`.
const Pen = struct {
    win: vaxis.Window,
    x: u16,
    y: u16,
    end: u16,

    fn put(self: *Pen, grapheme: []const u8, style: Style) bool {
        const w = self.win.gwidth(grapheme);
        if (w == 0) return true;
        if (@as(u32, self.x) + w > self.end) return false;
        self.win.writeCell(self.x, self.y, .{ .char = .{ .grapheme = stable(grapheme), .width = @intCast(w) }, .style = style });
        self.x += w;
        return true;
    }

    fn text(self: *Pen, s: []const u8, style: Style) void {
        self.marked(s, style, style, &.{}, 0);
    }

    /// Graphemes holding a byte offset from `positions` (relative to `base`) get the matched style.
    fn marked(self: *Pen, s: []const u8, style: Style, matched: Style, positions: []const u16, base: usize) void {
        var pi: usize = 0;
        var it = vaxis.unicode.graphemeIterator(s);
        while (it.next()) |g| {
            const start = base + g.start;
            while (pi < positions.len and positions[pi] < start) pi += 1;
            const hit = pi < positions.len and positions[pi] < start + g.len;
            if (!self.put(g.bytes(s), if (hit) matched else style)) return;
        }
    }

    /// Like text, but ends with … when it does not fit.
    fn clipped(self: *Pen, s: []const u8, style: Style) void {
        self.clippedParts(&.{s}, style);
    }

    fn clippedParts(self: *Pen, parts: []const []const u8, style: Style) void {
        var width: u32 = 0;
        for (parts) |s| width += self.win.gwidth(s);
        if (@as(u32, self.x) + width <= self.end) {
            for (parts) |s| self.text(s, style);
            return;
        }
        if (self.end <= self.x) return;
        const keep = self.end;
        self.end -= 1;
        for (parts) |s| self.text(s, style);
        self.end = keep;
        _ = self.put("…", style);
    }

    fn fill(self: *Pen, grapheme: []const u8, style: Style) void {
        while (self.put(grapheme, style)) {}
    }
};

const border_style: Style = .{ .dim = true };

/// A tag that would cut the title short still shows when this much of the box is left for the title.
const title_room = 24;

fn partsWidth(win: vaxis.Window, parts: []const []const u8) u32 {
    var w: u32 = 0;
    for (parts) |s| w += win.gwidth(s);
    return w;
}

/// The first tag that leaves the whole title showing, else the last one if the title keeps title_room.
fn pickTag(win: vaxis.Window, box_w: u16, title: []const []const u8, tags: []const []const []const u8) ?[]const []const u8 {
    if (tags.len == 0) return null;
    const title_w = partsWidth(win, title);
    // corners, a space each side of title and tag, and one ─ between them
    for (tags) |tag| if (title_w + partsWidth(win, tag) + 7 <= box_w) return tag;
    const last = tags[tags.len - 1];
    return if (partsWidth(win, last) + title_room <= box_w) last else null;
}

fn drawBox(win: vaxis.Window, r: Rect, title: []const []const u8, title_style: Style, tags: []const []const []const u8) void {
    if (r.w < 2 or r.h < 2) return;
    const border = border_style;
    const right = r.x + r.w - 1;
    const bottom = r.y + r.h - 1;
    for (r.x + 1..right) |x| {
        cell(win, @intCast(x), r.y, "─", border);
        cell(win, @intCast(x), bottom, "─", border);
    }
    for (r.y + 1..bottom) |y| {
        cell(win, r.x, @intCast(y), "│", border);
        cell(win, right, @intCast(y), "│", border);
    }
    cell(win, r.x, r.y, "╭", border);
    cell(win, right, r.y, "╮", border);
    cell(win, r.x, bottom, "╰", border);
    cell(win, right, bottom, "╯", border);
    var title_end = right;
    if (pickTag(win, r.w, title, tags)) |tag| {
        const tag_x: u16 = @intCast(right - 2 - partsWidth(win, tag));
        var pen: Pen = .{ .win = win, .x = tag_x, .y = r.y, .end = right };
        _ = pen.put(" ", border);
        for (tag) |s| pen.text(s, border);
        _ = pen.put(" ", border);
        title_end = tag_x - 1;
    }
    if (title.len == 0 or r.w < 5) return;
    var pen: Pen = .{ .win = win, .x = r.x + 1, .y = r.y, .end = title_end };
    _ = pen.put(" ", border);
    pen.end -= 1;
    pen.clippedParts(title, title_style);
    pen.end += 1;
    _ = pen.put(" ", border);
}

fn cell(win: vaxis.Window, x: u16, y: u16, grapheme: []const u8, style: Style) void {
    win.writeCell(x, y, .{ .char = .{ .grapheme = grapheme, .width = 1 }, .style = style });
}

fn rowLines(kind: app.RowKind) usize {
    return if (kind == .queue) 2 else 1;
}

fn drawList(win: vaxis.Window, state: *State, lay: Layout, f: Frame) void {
    const m = f.model;
    const title: []const []const u8 = if (m.sort == .recent) &.{ "sessions", " · recent" } else &.{"sessions"};
    drawBox(win, lay.list, title, .{ .bold = true }, &.{});
    const in = lay.listInner();
    if (in.w == 0 or in.h == 0) return;
    drawQuery(win, in, m);
    if (in.h < 2) return;
    drawDivider(win, lay.list, in.y + 1);

    const rows = m.rows();
    const avail: usize = in.h - 2;
    var total: usize = 0;
    var sel_start: usize = 0;
    var sel_end: usize = 0;
    for (rows, 0..) |row, i| {
        if (m.selectedRow() == i) sel_start = total;
        total += rowLines(row.kind);
        if (m.selectedRow() == i) sel_end = total;
    }
    var top = @min(state.list_top, total -| avail);
    if (m.selectedRow()) |sel| {
        // the section header belongs with the first row under it
        const want = if (sel > 0 and rows[sel - 1].kind != .session and rows[sel - 1].kind != .queue) sel_start - 1 else sel_start;
        if (want < top) top = want;
        if (sel_end > top + avail) top = sel_end - avail;
    }
    state.list_top = top;

    const name_w = nameColumn(win, m.sessionsView(), in.w, m.sort == .recent);
    var line: usize = 0;
    for (rows, 0..) |row, i| {
        for (0..rowLines(row.kind)) |sub| {
            defer line += 1;
            if (line < top) continue;
            if (line - top >= avail) return;
            const y: u16 = @intCast(in.y + 2 + line - top);
            drawRow(win, in, y, row, sub, m.selectedRow() == i, name_w, f);
        }
    }
}

fn drawQuery(win: vaxis.Window, in: Rect, m: *const app.Model) void {
    var q: Pen = .{ .win = win, .x = in.x, .y = in.y, .end = in.x + in.w };
    var buf: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&buf, "{d}/{d}", .{ m.sessionsView().len, m.sessionTotal() }) catch "";
    // the count only shows when it leaves the query some room
    if (count.len + 16 <= in.w) {
        const count_x: u16 = @intCast(in.x + in.w - 1 - count.len);
        var c: Pen = .{ .win = win, .x = count_x, .y = in.y, .end = count_x + @as(u16, @intCast(count.len)) };
        c.text(count, .{ .dim = true });
        q.end = count_x - 1;
    }
    q.text(" ", .{});
    q.text("❯ ", .{ .fg = palette.working, .bold = true });
    const cursor_x = q.x;
    if (m.query().len == 0) q.clipped("type to filter", .{ .dim = true }) else q.text(m.query(), .{});
    const x = if (m.query().len == 0) cursor_x else q.x;
    if (m.prompt() == null and x < q.end) win.showCursor(x, q.y);
}

fn drawDivider(win: vaxis.Window, box: Rect, y: u16) void {
    const right = box.x + box.w - 1;
    cell(win, box.x, y, "├", border_style);
    for (box.x + 1..right) |x| cell(win, @intCast(x), y, "─", border_style);
    cell(win, right, y, "┤", border_style);
}

fn drawRow(win: vaxis.Window, in: Rect, y: u16, row: app.Row, sub: usize, selected: bool, name_w: u16, f: Frame) void {
    const m = f.model;
    var pen: Pen = .{ .win = win, .x = in.x, .y = y, .end = in.x + in.w };
    const label_style: Style = .{ .bold = selected };
    const matched: Style = .{ .bold = true, .ul_style = .single };
    switch (row.kind) {
        .header_needs => {
            pen.x += 1;
            pen.text("NEEDS YOU", .{ .fg = palette.needs, .bold = true });
        },
        .header_done => {
            pen.x += 1;
            pen.text("DONE", .{ .fg = palette.done, .bold = true });
        },
        .separator => pen.fill("─", .{ .dim = true }),
        .queue => {
            const item = m.queue()[row.index];
            const pane = m.pane_rows[item.row];
            if (sub == 1) {
                pen.x += 4;
                const msg = if (item.state == .needs and pane.agent_msg.len > 0) pane.agent_msg else stripTitle(pane.pane_title);
                pen.clipped(msg, .{ .dim = true });
                return;
            }
            if (selected) _ = pen.put("▶", .{ .bold = true });
            pen.x = in.x + 2;
            if (item.state == .needs)
                _ = pen.put("!", .{ .fg = palette.needs, .bold = true })
            else
                _ = pen.put("✓", .{ .fg = palette.done });
            pen.x += 1;

            var age_buf: [8]u8 = undefined;
            const age = attention.formatAge(f.now, item.since, &age_buf);
            const age_x: u16 = (in.x + in.w) -| @as(u16, @intCast(age.len + 1));
            pen.end = @max(pen.x, age_x -| 1);
            const sep = app.queue_label_separator;
            pen.marked(pane.session_name, label_style, matched, row.positions, 0);
            pen.marked(sep, label_style, matched, row.positions, pane.session_name.len);
            pen.marked(pane.window_name, label_style, matched, row.positions, pane.session_name.len + sep.len);
            if (age_x > pen.x) {
                pen = .{ .win = win, .x = age_x, .y = y, .end = in.x + in.w };
                pen.text(age, .{ .dim = true });
            }
        },
        .session => {
            const info = m.sessionsView()[row.index];
            var right = in.x + in.w;
            if (m.sort == .recent and info.last_worked > 0) {
                var worked_buf: [8]u8 = undefined;
                const age = attention.formatAge(f.now, info.last_worked, &worked_buf);
                if (age.len + 8 < in.w) {
                    const age_x: u16 = right - @as(u16, @intCast(age.len + 1));
                    var age_pen: Pen = .{ .win = win, .x = age_x, .y = y, .end = right };
                    age_pen.text(age, .{ .dim = true });
                    right = age_x - 1;
                }
            }
            pen.end = right;
            if (selected) _ = pen.put("▶", .{ .bold = true });
            pen.x = in.x + 1;
            if (info.role) |r| {
                const letter: [1]u8 = .{r};
                const style: Style = .{ .fg = palette.role(r), .bold = true };
                pen.text("[", style);
                pen.text(&letter, style);
                pen.text("]", style);
            } else pen.text(" · ", .{ .dim = true });
            pen.x += 1;

            const name_end = pen.x + name_w;
            pen.end = @min(name_end, right);
            if (row.positions.len > 0 or win.gwidth(info.session_name) <= name_w)
                pen.marked(info.session_name, label_style, matched, row.positions, 0)
            else
                pen.clipped(info.session_name, label_style);
            pen = .{ .win = win, .x = name_end + 1, .y = y, .end = right };
            for (info.glyphs) |g| {
                const ok = switch (g) {
                    .needs => pen.put("!", .{ .fg = palette.needs, .bold = true }),
                    .done => pen.put("✓", .{ .fg = palette.done }),
                    .working => pen.put(spinner_frames[f.spinner % spinner_frames.len], .{ .fg = palette.working }),
                    .idle => true,
                };
                if (!ok) return;
                pen.x += 1;
            }
            if (info.working_since) |since| {
                var age_buf: [8]u8 = undefined;
                pen.text(attention.formatAge(f.now, since, &age_buf), .{ .dim = true });
            }
        },
    }
}

// the right-aligned last-worked age of the recent sort, like "23h", plus a gap
const age_room = 5;

// the marker and role tag in front of the name, like "▶[T] "
const lead_room = 5;
// the working age after the glyphs, like "12m"
const working_age_room = 3;

/// Wide enough for the longest name, leaving room for the glyphs and ages only when some session shows them.
fn nameColumn(win: vaxis.Window, sessions: []const attention.SessionInfo, list_w: u16, recent: bool) u16 {
    var widest: u16 = 1;
    var trailing: u16 = 0;
    var aged = false;
    for (sessions) |s| {
        widest = @max(widest, win.gwidth(s.session_name));
        var w: u16 = 0;
        // a glyph and its gap, idle keeps only the gap
        for (s.glyphs) |g| w += if (g == .idle) 1 else 2;
        if (s.working_since != null) w += working_age_room;
        // plus the gap after the name column
        if (w > 0) trailing = @max(trailing, w + 1);
        if (s.last_worked > 0) aged = true;
    }
    const room = lead_room + trailing + @as(u16, if (recent and aged) age_room else 0);
    return @max(1, @min(widest, list_w -| room));
}

fn drawPreview(win: vaxis.Window, lay: Layout, f: Frame) void {
    const p = f.preview;
    var num_buf: [20]u8 = undefined;
    var title: [3][]const u8 = .{ "", "", "" };
    var title_style: Style = .{ .bold = true };
    if (p.mode() == .frozen) {
        title = .{ "frozen · -", std.fmt.bufPrint(&num_buf, "{d}", .{p.offset()}) catch "", " lines · End to go live" };
        title_style.fg = palette.working;
    } else if (f.model.target()) |t| {
        title = .{ t.session.name, app.queue_label_separator, t.window_name };
    }
    const long = [_][]const u8{ "tmux-session-swapper-improved ", f.version };
    const short = [_][]const u8{ "tssi ", f.version };
    const tags = [_][]const []const u8{ &long, &short };
    drawBox(win, lay.preview, if (title[0].len == 0) &.{} else &title, title_style, if (f.version.len == 0) &.{} else &tags);

    const in = lay.previewInner();
    if (in.w == 0 or in.h == 0) return;
    if (p.mode() == .frozen) {
        const lines = p.frozenLines();
        const end = lines.len - @min(p.offset(), lines.len);
        const start = end -| in.h;
        for (lines[start..end], 0..) |l, i| drawLine(win, in.x, @intCast(in.y + i), in.w, l, false);
        return;
    }
    drawPanes(win, in, p);
}

const max_panes = preview.max_views;

/// Rows down to the last one that shows anything, so blank rows under a fresh prompt are cropped first.
fn usedRows(lines: []const ansi.Line, height: u16) u16 {
    var n: usize = @min(lines.len, height);
    while (n > 0 and blankLine(lines[n - 1])) n -= 1;
    return @intCast(n);
}

fn blankLine(line: ansi.Line) bool {
    for (line.runs) |r| {
        if (r.style.reverse or !std.meta.eql(r.style.bg, ansi.Color.default)) return false;
        if (std.mem.trim(u8, r.text, " ").len > 0) return false;
    }
    return true;
}

/// Where each live pane is drawn inside `area`; one rect per view, in view order.
fn paneRects(area: Rect, p: *const preview.Preview, out: *[max_panes]Rect) []const Rect {
    const views = p.panes()[0..@min(p.panes().len, max_panes)];
    const size = p.windowSize();
    var geoms: [max_panes]layout.PaneGeom = undefined;
    for (views, geoms[0..views.len]) |v, *g| g.* = v.geom;
    layout.scalePanes(size.w, size.h, geoms[0..views.len], area, out[0..views.len]);
    return out[0..views.len];
}

/// Index into the preview's panes of the one drawn at a screen cell; null in frozen mode.
pub fn previewPaneAt(lay: Layout, p: *const preview.Preview, col: i16, row: i16) ?usize {
    if (p.mode() == .frozen or col < 0 or row < 0) return null;
    var buf: [max_panes]Rect = undefined;
    return layout.rectAt(paneRects(lay.previewInner(), p, &buf), @intCast(col), @intCast(row));
}

fn drawPanes(win: vaxis.Window, area: Rect, p: *const preview.Preview) void {
    const views = p.panes()[0..@min(p.panes().len, max_panes)];
    if (views.len == 0) return;
    const size = p.windowSize();
    var rect_buf: [max_panes]Rect = undefined;
    const rects = paneRects(area, p, &rect_buf);

    var focus: ?Rect = null;
    for (views, rects[0..views.len]) |v, r| {
        if (v.focus) focus = r;
    }
    const extent_w = @min(size.w, area.w);
    const extent_h = @min(size.h, area.h);
    for (area.y..area.y + extent_h) |yy| {
        for (area.x..area.x + extent_w) |xx| {
            const x: i32 = @intCast(xx);
            const y: i32 = @intCast(yy);
            if (covered(rects[0..views.len], x, y)) continue;
            const glyph = if (covered(rects[0..views.len], x - 1, y) or covered(rects[0..views.len], x + 1, y))
                "│"
            else if (covered(rects[0..views.len], x, y - 1) or covered(rects[0..views.len], x, y + 1))
                "─"
            else
                "┼";
            const near_focus = if (focus) |fr| x >= @as(i32, fr.x) - 1 and x <= @as(i32, fr.x) + fr.w and y >= @as(i32, fr.y) - 1 and y <= @as(i32, fr.y) + fr.h else false;
            const style: Style = if (near_focus) .{ .fg = palette.working } else .{ .dim = true };
            cell(win, @intCast(xx), @intCast(yy), glyph, style);
        }
    }

    for (views, rects[0..views.len]) |v, r| {
        const start = layout.visibleStart(usedRows(v.content.lines, v.geom.height), r.h);
        const dim = views.len > 1 and !v.focus;
        for (0..r.h) |i| {
            const li = start + i;
            if (li >= v.content.lines.len) break;
            drawLine(win, r.x, @intCast(r.y + i), r.w, v.content.lines[li], dim);
        }
    }
}

fn covered(rects: []const Rect, x: i32, y: i32) bool {
    for (rects) |r| {
        if (x >= r.x and y >= r.y and x < @as(i32, r.x) + r.w and y < @as(i32, r.y) + r.h) return true;
    }
    return false;
}

// first columns that fit, a wide grapheme that would cross the edge is left out
fn drawLine(win: vaxis.Window, x: u16, y: u16, w: u16, line: ansi.Line, dim: bool) void {
    var pen: Pen = .{ .win = win, .x = x, .y = y, .end = x + w };
    for (line.runs) |run| {
        var style = convertStyle(run.style);
        style.dim = style.dim or dim;
        var it = vaxis.unicode.graphemeIterator(run.text);
        while (it.next()) |g| {
            if (!pen.put(g.bytes(run.text), style)) return;
        }
    }
}

fn convertStyle(s: ansi.Style) Style {
    return .{
        .fg = convertColor(s.fg),
        .bg = convertColor(s.bg),
        .bold = s.bold,
        .dim = s.dim,
        .italic = s.italic,
        .ul_style = if (s.underline) .single else .off,
        .reverse = s.reverse,
        .strikethrough = s.strikethrough,
    };
}

fn convertColor(c: ansi.Color) vaxis.Color {
    return switch (c) {
        .default => .default,
        .index => |i| .{ .index = i },
        .rgb => |v| .{ .rgb = v },
    };
}

fn drawFooter(win: vaxis.Window, lay: Layout, f: Frame) void {
    const y = lay.footer_y orelse return;
    var pen: Pen = .{ .win = win, .x = 1, .y = y, .end = win.width -| 1 };
    if (pen.end <= pen.x) return;
    if (f.model.prompt()) |p| {
        pen.clippedParts(&promptParts(p), .{ .fg = palette.needs, .bold = true });
        return;
    }
    const status = f.model.status();
    const status_w = @min(win.gwidth(status), pen.end - pen.x);
    if (status_w > 0) {
        var right: Pen = .{ .win = win, .x = pen.end - status_w, .y = y, .end = pen.end };
        right.clipped(status, .{ .fg = palette.needs });
        pen.end = (pen.end - status_w) -| 2;
    }
    if (pen.end > pen.x) pen.clipped(hints, .{ .dim = true });
}

const testing = std.testing;

const FakeSource = struct {
    pub fn capture(_: FakeSource, gpa: std.mem.Allocator, pane_id: []const u8, history: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const n: usize = if (history) 60 else 24;
        // %1 is a fresh shell: a prompt on the first row and nothing under it
        if (!history and std.mem.eql(u8, pane_id, "%1")) {
            try out.writer.writeAll("alpha $ \n");
            for (1..n) |_| try out.writer.writeByte('\n');
            return out.toOwnedSlice();
        }
        for (0..n) |i| try out.writer.print("\x1b[32m{s}\x1b[0m row {d} 漢字\n", .{ pane_id, i });
        return out.toOwnedSlice();
    }
};

fn paneLine(comptime sid: []const u8, comptime name: []const u8, comptime role: []const u8, comptime wid: []const u8, comptime window: []const u8, comptime pid: []const u8, comptime left: []const u8, comptime width: []const u8, comptime cmd: []const u8, comptime state: []const u8, comptime since: []const u8, comptime msg: []const u8, comptime title: []const u8) []const u8 {
    return sid ++ "\t" ++ name ++ "\t" ++ role ++ "\t" ++ wid ++ "\t0\t" ++ window ++ "\t1\t81\t24\t0\t" ++ pid ++ "\t0\t1\t" ++ left ++ "\t0\t" ++ width ++ "\t24\t" ++ cmd ++ "\t" ++ state ++ "\t" ++ since ++ "\tclaude\t" ++ msg ++ "\t\t\t\t" ++ title ++ "\n";
}

const fixture_text =
    paneLine("$1", "alpha", "task", "@1", "main", "%1", "0", "81", "bash", "done", "900", "", "✳ stale") ++
    paneLine("$2", "v1.2", "", "@2", "agent", "%2", "0", "40", "bash", "", "", "", "shell") ++
    paneLine("$2", "v1.2", "", "@2", "agent", "%3", "41", "40", "sleep", "needs", "940", "permission please", "✳ fix login") ++
    paneLine("$3", "beta", "M", "@3", "main", "%4", "0", "81", "claude", "done", "990", "", "⠋ build things") ++
    paneLine("$4", "DEV-1234", "R", "@4", "main", "%5", "0", "81", "claude", "working", "700", "", "x");

const Harness = struct {
    snap: snapshot.Snapshot,
    model: app.Model,
    preview: preview.Preview,
    screen: vaxis.Screen,
    state: State = .{},

    fn init(self: *Harness, current: []const u8) !void {
        self.snap = try snapshot.parse(testing.allocator, fixture_text);
        errdefer self.snap.deinit();
        self.model = try app.Model.init(testing.allocator, current);
        errdefer self.model.deinit();
        try self.model.setSnapshot(&self.snap);
        self.preview = preview.Preview.init(testing.allocator);
        self.screen = .{};
        self.state = .{};
        try self.syncPreview();
    }

    fn syncPreview(self: *Harness) !void {
        const t = self.model.target();
        _ = try self.preview.setTarget(if (t) |x| x.window_id else null, if (t) |x| x.pane_id else "");
        try self.preview.refreshLive(FakeSource{}, self.snap.rows);
    }

    fn deinit(self: *Harness) void {
        self.screen.deinit(testing.allocator);
        self.preview.deinit();
        self.model.deinit();
        self.snap.deinit();
    }

    fn render(self: *Harness, w: u16, h: u16) !vaxis.Window {
        self.screen.deinit(testing.allocator);
        self.screen = try vaxis.Screen.init(testing.allocator, .{ .rows = h, .cols = w, .x_pixel = 0, .y_pixel = 0 });
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = w, .height = h, .screen = &self.screen };
        draw(win, &self.state, .{ .model = &self.model, .preview = &self.preview, .now = 1000, .spinner = 1, .version = "v9.9.9" });
        return win;
    }

    /// Text of one screen row, wide graphemes followed by their blank continuation cell.
    fn row(self: *Harness, buf: []u8, y: u16) []const u8 {
        var n: usize = 0;
        for (0..self.screen.width) |x| {
            const c = self.screen.readCell(@intCast(x), y).?;
            const g = c.char.grapheme;
            if (n + g.len > buf.len) break;
            @memcpy(buf[n..][0..g.len], g);
            n += g.len;
        }
        return buf[0..n];
    }

    fn find(self: *Harness, needle: []const u8) ?u16 {
        var buf: [4096]u8 = undefined;
        for (0..self.screen.height) |y| {
            if (std.mem.indexOf(u8, self.row(&buf, @intCast(y)), needle) != null) return @intCast(y);
        }
        return null;
    }
};

test "list shows the queue sections, two-line agent rows and tagged sessions" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    _ = try h.render(120, 40);
    var buf: [4096]u8 = undefined;

    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 0), "╭ sessions "));
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 1), "│ ❯ type to filter "));
    // the list box ends at column 39, the preview box starts right after it
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 1), " 4/4 ││") != null);
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 2), "├───"));
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 2), "───┤│") != null);
    const needs = h.find("NEEDS YOU").?;
    try testing.expectEqual(3, needs);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, needs + 1), "▶ ! v1.2 › agent") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, needs + 1), " 1m ") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, needs + 2), "    permission please") != null);
    const done = h.find("DONE").?;
    try testing.expectEqual(needs + 3, done);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, done + 1), "  ✓ beta › main") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, done + 2), "    build things") != null);
    // the stale done on alpha's bash pane is not queued
    try testing.expect(h.find("alpha › main") == null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, done + 3), "────") != null);

    const alpha = h.find("[T] alpha").?;
    try testing.expectEqual(done + 4, alpha);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, alpha + 1), " ·  v1.2     !") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, alpha + 2), "[M] beta     ✓") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, alpha + 3), "[R] DEV-1234 ◓ 5m") != null);

    try testing.expect(h.find("╭ v1.2 › agent ") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 39), "enter switch · M-d rm") != null);
}

test "a typed query replaces the placeholder and narrows the count" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for ("bta") |c| _ = try h.model.handleKey(.{ .char = c });
    _ = try h.render(120, 40);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 1), "│ ❯ bta "));
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 1), " 1/4 ││") != null);
    try testing.expectEqualDeep(palette.working, h.screen.readCell(2, 1).?.style.fg);
    try testing.expectEqual(@as(u16, 7), h.screen.cursor.col);
}

test "role tags use their colours and agent glyphs theirs" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    _ = try h.render(120, 40);
    const alpha = h.find("[T] alpha").?;
    // column 0 is the border, then the selection marker
    const tag = h.screen.readCell(3, alpha).?;
    try testing.expectEqualStrings("T", tag.char.grapheme);
    try testing.expectEqualDeep(palette.role('T'), tag.style.fg);
    try testing.expectEqualDeep(palette.role('R'), h.screen.readCell(3, alpha + 3).?.style.fg);
    try testing.expect(h.screen.readCell(3, alpha + 1).?.style.dim);
    const needs = h.find("NEEDS YOU").?;
    try testing.expectEqualDeep(palette.needs, h.screen.readCell(2, needs).?.style.fg);
    try testing.expectEqualStrings("!", h.screen.readCell(3, needs + 1).?.char.grapheme);
    try testing.expectEqualDeep(palette.needs, h.screen.readCell(3, needs + 1).?.style.fg);
    try testing.expect(h.screen.readCell(3, needs + 1).?.style.bold);
    try testing.expectEqualDeep(palette.done, h.screen.readCell(3, needs + 4).?.style.fg);
    try testing.expectEqualDeep(palette.working, h.screen.readCell(15, alpha + 3).?.style.fg);
}

test "palette has the exact colours" {
    const want = [_]struct { u8, [3]u8 }{
        .{ 'B', .{ 0x56, 0x9f, 0xba } }, .{ 'T', .{ 0x8f, 0xbf, 0x7f } }, .{ 'R', .{ 0xf6, 0xc1, 0x77 } },
        .{ 'S', .{ 0x9c, 0xcf, 0xd8 } }, .{ 'P', .{ 0xc4, 0xa7, 0xe7 } }, .{ 'M', .{ 0x6e, 0x6a, 0x86 } },
    };
    for (want) |w| try testing.expectEqual(vaxis.Color{ .rgb = w[1] }, palette.role(w[0]));
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xeb, 0x6f, 0x92 } }, palette.needs);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xa6, 0xda, 0x95 } }, palette.done);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x7a, 0xa2, 0xf7 } }, palette.working);
}

test "matched characters are bold and underlined" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for ("bta") |c| _ = try h.model.handleKey(.{ .char = c });
    _ = try h.render(120, 40);
    const y = h.find("[M] beta").?;
    // border, marker, tag and a space come before the name
    const name_x: u16 = 6;
    try testing.expectEqualStrings("b", h.screen.readCell(name_x, y).?.char.grapheme);
    try testing.expectEqual(Style.Underline.single, h.screen.readCell(name_x, y).?.style.ul_style);
    try testing.expectEqual(Style.Underline.off, h.screen.readCell(name_x + 1, y).?.style.ul_style);
    try testing.expectEqual(Style.Underline.single, h.screen.readCell(name_x + 2, y).?.style.ul_style);
    try testing.expectEqual(Style.Underline.single, h.screen.readCell(name_x + 3, y).?.style.ul_style);
}

test "preview draws side-by-side panes with a highlighted separator" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    _ = try h.render(120, 40);
    const in = computeLayout(120, 40).previewInner();
    // 81 columns into 78: the separator lands at window column 40 scaled down
    var sep_x: ?u16 = null;
    for (in.x..in.x + in.w) |x| {
        const c = h.screen.readCell(@intCast(x), in.y + 2).?;
        if (std.mem.eql(u8, c.char.grapheme, "│")) sep_x = @intCast(x);
    }
    try testing.expect(sep_x != null);
    try testing.expectEqualDeep(palette.working, h.screen.readCell(sep_x.?, in.y + 2).?.style.fg);
    var buf: [4096]u8 = undefined;
    // 24 rows fit, so both panes show their first row
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y), "%2 row 0") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y), "%3 row 0") != null);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, h.screen.readCell(in.x, in.y).?.style.fg);
}

test "splits without focus are drawn dim" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    const lay = computeLayout(120, 40);
    const in = lay.previewInner();
    _ = try h.render(120, 40);
    var right = in.x;
    while (previewPaneAt(lay, &h.preview, @intCast(right), @intCast(in.y)) != 1) right += 1;
    try testing.expect(h.screen.readCell(in.x, in.y).?.style.dim);
    try testing.expect(!h.screen.readCell(right, in.y).?.style.dim);
    try testing.expect(try h.preview.focusPane("%2"));
    _ = try h.render(120, 40);
    try testing.expect(!h.screen.readCell(in.x, in.y).?.style.dim);
    try testing.expect(h.screen.readCell(right, in.y).?.style.dim);
}

test "a short preview shows the bottom rows of each pane" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    _ = try h.render(120, 12);
    const in = computeLayout(120, 12).previewInner();
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y + in.h - 1), "%3 row 23") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y), "%3 row 15") != null);
}

test "a short preview of a fresh shell shows its prompt, not the blank rows under it" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for ("alpha") |c| _ = try h.model.handleKey(.{ .char = c });
    try h.syncPreview();
    _ = try h.render(120, 12);
    const in = computeLayout(120, 12).previewInner();
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y), "alpha $") != null);
}

test "frozen preview shows the offset in the title and the history above" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    const in = computeLayout(120, 40).previewInner();
    try h.preview.scrollUp(FakeSource{}, 10, in.h);
    _ = try h.render(120, 40);
    try testing.expect(h.find("frozen · -10 lines · End to go live") != null);
    var buf: [4096]u8 = undefined;
    // 60 lines, 10 up from the bottom, 37 rows tall: lines 13 to 49
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y), "%3 row 13 ") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, in.y + in.h - 1), "%3 row 49 ") != null);
}

test "the recent sort names itself in the title and right-aligns each session's age" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    try h.model.setSort(.recent);
    _ = try h.render(120, 40);
    var buf: [4096]u8 = undefined;

    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 0), "╭ sessions · recent "));
    // ages come from agent state changes here, alpha's agent is stale at its shell so it has none
    const first = h.find("[M] beta").?;
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first), " 10s ││") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 1), "v1.2") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 1), " 1m ││") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 2), "[R] DEV-1234") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 2), " 5m ││") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 3), "[T] alpha") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, first + 3), "    ││") != null);
}

test "the version sits at the top right, long while the whole title still fits, gone when the preview is narrow" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    var buf: [4096]u8 = undefined;

    _ = try h.render(120, 40);
    try testing.expect(std.mem.endsWith(u8, h.row(&buf, 0), "─ tmux-session-swapper-improved v9.9.9 ╮"));

    // the frozen title is 35 columns, the preview is 60, 50 and 26 wide below
    const in = computeLayout(75, 20).previewInner();
    try h.preview.scrollUp(FakeSource{}, 10, in.h);
    _ = try h.render(90, 20);
    try testing.expect(std.mem.endsWith(u8, h.row(&buf, 0), "─ tssi v9.9.9 ╮"));
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 0), "End to go live ─") != null);

    _ = try h.render(75, 20);
    try testing.expect(std.mem.endsWith(u8, h.row(&buf, 0), "… ─ tssi v9.9.9 ╮"));

    _ = try h.render(50, 20);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 0), "tssi") == null);
    try testing.expect(std.mem.endsWith(u8, h.row(&buf, 0), "… ╮"));
}

test "the name column only leaves room for glyphs and ages some session shows" {
    var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 1, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 1, .height = 1, .screen = &screen };
    const long = "acme-frontend-redesign";
    var plain = [_]attention.SessionInfo{.{ .session_id = "$1", .session_name = long, .role = null, .glyphs = &.{}, .working_since = null }};
    // 24 columns: 5 lead the name, nothing trails it
    try testing.expectEqual(19, nameColumn(win, &plain, 24, false));
    plain[0].last_worked = 100;
    try testing.expectEqual(19, nameColumn(win, &plain, 24, false));
    try testing.expectEqual(19 - age_room, nameColumn(win, &plain, 24, true));

    const busy = [_]attention.SessionInfo{
        plain[0],
        .{ .session_id = "$2", .session_name = "b", .role = null, .glyphs = &.{ .needs, .working }, .working_since = 10 },
    };
    // two glyphs with their gaps, the working age and the gap after the name column
    try testing.expectEqual(19 - (4 + working_age_room + 1), nameColumn(win, &busy, 24, false));
    try testing.expectEqual(4, nameColumn(win, &.{.{ .session_id = "$3", .session_name = "beta", .role = null, .glyphs = &.{}, .working_since = null }}, 24, false));
}

test "prompt and status take the footer" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    try h.model.setStatus("amux rm failed (exit 1)");
    _ = try h.render(120, 40);
    var buf: [4096]u8 = undefined;
    const footer = h.row(&buf, 39);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, footer, " "), "amux rm failed (exit 1)"));
    try testing.expect(std.mem.startsWith(u8, footer, " enter switch"));

    _ = try h.model.handleKey(.{ .alt = 'x' });
    _ = try h.render(120, 40);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 39), "RAW kill 'v1.2'? worktrees are NOT cleaned up. [y/N]") != null);
}

fn joinParts(buf: []u8, parts: [3][]const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ parts[0], parts[1], parts[2] }) catch unreachable;
}

test "prompt text for both destructive actions" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "FORCE delete 'v1.2'? uncommitted/unpushed work is lost. [y/N]",
        joinParts(&buf, promptParts(.{ .kind = .force_rm, .session = .{ .id = "$1", .name = "v1.2" } })),
    );
    try testing.expectEqualStrings(
        "RAW kill 'it's'? worktrees are NOT cleaned up. [y/N]",
        joinParts(&buf, promptParts(.{ .kind = .kill, .session = .{ .id = "$1", .name = "it's" } })),
    );
}

test "40x10 renders inside the screen with both boxes" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    _ = try h.render(40, 10);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 0), "╭ sessions "));
    try testing.expectEqualStrings("╮", h.screen.readCell(23, 0).?.char.grapheme);
    try testing.expectEqualStrings("╭", h.screen.readCell(24, 0).?.char.grapheme);
    try testing.expectEqualStrings("╯", h.screen.readCell(39, 8).?.char.grapheme);
    try testing.expectEqualStrings("│", h.screen.readCell(23, 4).?.char.grapheme);
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 9), " enter switch"));
}

test "every small size renders without crashing, live and frozen" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for (0..2) |pass| {
        if (pass == 1) try h.preview.scrollUp(FakeSource{}, 5, 3);
        for (0..60) |w| {
            for (0..16) |hh| _ = try h.render(@intCast(w), @intCast(hh));
        }
    }
}

test "the list scrolls to keep the selection visible" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for (0..10) |_| _ = try h.model.handleKey(.down);
    _ = try h.render(60, 8);
    try testing.expect(h.find("▶") != null);
    try testing.expect(h.find("DEV-1234") != null);
    try testing.expect(h.find("NEEDS YOU") == null);
    for (0..10) |_| _ = try h.model.handleKey(.up);
    _ = try h.render(60, 8);
    try testing.expect(h.find("NEEDS YOU") != null);
}

test "an empty list and no target render an empty preview" {
    var h: Harness = undefined;
    try h.init("$1");
    defer h.deinit();
    for ("zzz") |c| _ = try h.model.handleKey(.{ .char = c });
    try h.syncPreview();
    _ = try h.render(80, 20);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 1), "│ ❯ zzz ") != null);
    try testing.expect(std.mem.indexOf(u8, h.row(&buf, 1), " 0/4 ││") != null);
    try testing.expect(h.find("row 0") == null);
}

test "a wide grapheme that would cross a pane edge is left out" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 10, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 10, .height = 1, .screen = &screen };
    win.fill(.{ .char = .{ .grapheme = "|", .width = 1 } });
    var parsed = try ansi.parse(testing.allocator, "a漢字b");
    defer parsed.deinit();
    drawLine(win, 0, 0, 4, parsed.lines[0], false);
    try testing.expectEqualStrings("a", screen.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("漢", screen.readCell(1, 0).?.char.grapheme);
    try testing.expectEqualStrings("|", screen.readCell(3, 0).?.char.grapheme);
    try testing.expectEqualStrings("|", screen.readCell(4, 0).?.char.grapheme);
}

test "stripTitle drops leading glyphs and spaces only" {
    try testing.expectEqualStrings("fix login", stripTitle("✳ fix login"));
    try testing.expectEqualStrings("build things", stripTitle("⠋ build things"));
    try testing.expectEqualStrings("x", stripTitle("◐◓ x"));
    try testing.expectEqualStrings("plain", stripTitle("  plain"));
    try testing.expectEqualStrings("ä start", stripTitle("ä start"));
    try testing.expectEqualStrings("123 go", stripTitle("123 go"));
    try testing.expectEqualStrings("", stripTitle("✳ "));
    try testing.expectEqualStrings("", stripTitle(""));
    try testing.expectEqualStrings("\xff x", stripTitle("\xff x"));
}

fn keys(key: vaxis.Key) []const app.Key {
    const S = struct {
        var buf: [16]app.Key = undefined;
    };
    return translateKey(key, &S.buf);
}

fn expectKey(want: app.Key, key: vaxis.Key) !void {
    const got = keys(key);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(want, got[0]);
}

test "translateKey maps legacy and kitty encodings" {
    const K = vaxis.Key;
    try expectKey(.enter, .{ .codepoint = K.enter });
    try expectKey(.esc, .{ .codepoint = K.escape });
    try expectKey(.backspace, .{ .codepoint = K.backspace });
    try expectKey(.up, .{ .codepoint = K.up });
    try expectKey(.down, .{ .codepoint = K.down });
    try expectKey(.page_up, .{ .codepoint = K.page_up });
    try expectKey(.page_down, .{ .codepoint = K.page_down });
    try expectKey(.end, .{ .codepoint = K.end });
    try expectKey(.{ .ctrl = 'c' }, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try expectKey(.{ .ctrl = 'u' }, .{ .codepoint = 'U', .mods = .{ .ctrl = true, .shift = true } });
    try expectKey(.{ .alt = 'd' }, .{ .codepoint = 'd', .mods = .{ .alt = true } });
    try expectKey(.{ .alt = 'D' }, .{ .codepoint = 'D', .mods = .{ .alt = true } });
    try expectKey(.{ .alt = 'D' }, .{ .codepoint = 'd', .shifted_codepoint = 'D', .mods = .{ .alt = true, .shift = true } });
    try expectKey(.{ .alt = 'X' }, .{ .codepoint = 'x', .mods = .{ .alt = true, .shift = true } });
    try expectKey(.{ .char = 'a' }, .{ .codepoint = 'a', .text = "a" });
    try expectKey(.{ .char = 'A' }, .{ .codepoint = 'a', .shifted_codepoint = 'A', .text = "A", .mods = .{ .shift = true } });
    try expectKey(.{ .char = 0xe4 }, .{ .codepoint = 0xe4, .text = "ä" });
    try expectKey(.{ .char = 'v' }, .{ .codepoint = 'v' });

    try testing.expectEqual(0, keys(.{ .codepoint = K.tab }).len);
    try testing.expectEqual(0, keys(.{ .codepoint = K.left }).len);
    try testing.expectEqual(0, keys(.{ .codepoint = K.f1 }).len);
    try testing.expectEqual(0, keys(.{ .codepoint = K.escape, .mods = .{ .alt = true } }).len);
    try testing.expectEqual(0, keys(.{ .codepoint = '1', .mods = .{ .ctrl = true } }).len);

    const multi = keys(.{ .codepoint = K.multicodepoint, .text = "e\u{301}" });
    try testing.expectEqual(2, multi.len);
    try testing.expectEqual(app.Key{ .char = 'e' }, multi[0]);
    try testing.expectEqual(app.Key{ .char = 0x301 }, multi[1]);
}

test "layout splits a third for the list and keeps the footer row" {
    const l = computeLayout(120, 40);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 40, .h = 39 }, l.list);
    try testing.expectEqual(Rect{ .x = 40, .y = 0, .w = 80, .h = 39 }, l.preview);
    try testing.expectEqual(@as(?u16, 39), l.footer_y);
    try testing.expectEqual(Rect{ .x = 41, .y = 1, .w = 78, .h = 37 }, l.previewInner());
    const small = computeLayout(40, 10);
    try testing.expectEqual(@as(u16, 24), small.list.w);
    try testing.expectEqual(@as(u16, 16), small.preview.w);
    const tiny = computeLayout(10, 1);
    try testing.expectEqual(@as(u16, 10), tiny.list.w);
    try testing.expectEqual(@as(u16, 0), tiny.preview.w);
    try testing.expectEqual(@as(u16, 0), tiny.list.h);
    try testing.expect(contains(l.preview, 40, 0));
    try testing.expect(!contains(l.preview, 39, 0));
    try testing.expect(!contains(l.preview, 120, 0));
    try testing.expect(!contains(l.preview, -1, -1));
}

test "M-arrows focus preview panes" {
    const K = vaxis.Key;
    try expectKey(.{ .focus = .left }, .{ .codepoint = K.left, .mods = .{ .alt = true } });
    try expectKey(.{ .focus = .right }, .{ .codepoint = K.right, .mods = .{ .alt = true } });
    try expectKey(.{ .focus = .up }, .{ .codepoint = K.up, .mods = .{ .alt = true } });
    try expectKey(.{ .focus = .down }, .{ .codepoint = K.kp_down, .mods = .{ .alt = true } });
    try expectKey(.up, .{ .codepoint = K.up });
    try testing.expectEqual(0, keys(.{ .codepoint = K.right }).len);
}

test "previewPaneAt maps a cell to the pane drawn there" {
    var snap = try snapshot.parse(testing.allocator, fixture_text);
    defer snap.deinit();
    var p = preview.Preview.init(testing.allocator);
    defer p.deinit();
    _ = try p.setTarget("@2", "%3");
    try p.refreshLive(FakeSource{}, snap.rows);
    const lay = computeLayout(120, 40);
    const in = lay.previewInner();
    const x: i16 = @intCast(in.x);
    const y: i16 = @intCast(in.y);
    try testing.expectEqual(@as(?usize, 0), previewPaneAt(lay, &p, x, y));
    try testing.expectEqual(@as(?usize, 1), previewPaneAt(lay, &p, x + @as(i16, @intCast(in.w)) - 1, y + 3));
    // walking right, the left pane ends at a separator column that belongs to no pane
    var c = x;
    while (previewPaneAt(lay, &p, c, y) == 0) c += 1;
    try testing.expectEqual(@as(?usize, null), previewPaneAt(lay, &p, c, y));
    try testing.expectEqual(@as(?usize, 1), previewPaneAt(lay, &p, c + 1, y));
    try testing.expectEqual(@as(?usize, null), previewPaneAt(lay, &p, 2, 2));
    // a frozen preview shows one capture, not panes
    try p.scrollUp(FakeSource{}, 1, 10);
    try testing.expectEqual(@as(?usize, null), previewPaneAt(lay, &p, x, y));
}
