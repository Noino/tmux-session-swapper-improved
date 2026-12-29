const std = @import("std");

pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

// tmux window coordinates
pub const PaneGeom = struct { left: u16, top: u16, width: u16, height: u16 };

const Axis = struct {
    window: u32,
    origin: u32,
    len: u32,

    fn init(window: u16, origin: u16, len: u16) Axis {
        // keeps origin + len representable in u16
        return .{ .window = window, .origin = origin, .len = @min(len, std.math.maxInt(u16) - origin) };
    }

    fn map(self: Axis, edge: u32) u16 {
        const e = @min(edge, self.window);
        const off = if (self.window <= self.len) e else e * self.len / self.window;
        return @intCast(self.origin + off);
    }
};

const Span = struct { start: u32, end: u32 };

fn spanX(p: PaneGeom) Span {
    return .{ .start = p.left, .end = @as(u32, p.left) + p.width };
}

fn spanY(p: PaneGeom) Span {
    return .{ .start = p.top, .end = @as(u32, p.top) + p.height };
}

fn overlaps(a: Span, b: Span) bool {
    return a.start < b.end and b.start < a.end;
}

pub fn scalePanes(window_w: u16, window_h: u16, panes: []const PaneGeom, area: Rect, out: []Rect) void {
    std.debug.assert(panes.len == out.len);
    if (window_w == 0 or window_h == 0) {
        for (out) |*o| o.* = .{ .x = area.x, .y = area.y, .w = 0, .h = 0 };
        return;
    }
    const ax = Axis.init(window_w, area.x, area.w);
    const ay = Axis.init(window_h, area.y, area.h);
    for (panes, out) |p, *o| {
        const x0 = ax.map(spanX(p).start);
        const y0 = ay.map(spanY(p).start);
        o.* = .{ .x = x0, .y = y0, .w = ax.map(spanX(p).end) - x0, .h = ay.map(spanY(p).end) - y0 };
    }
    // scaling can close tmux's 1-cell border, so pull each end back off the next pane
    for (panes, out, 0..) |p, *o, i| {
        var end_x: u16 = o.x + o.w;
        var end_y: u16 = o.y + o.h;
        for (panes, out, 0..) |q, r, j| {
            if (i == j) continue;
            if (q.left >= spanX(p).end and overlaps(spanY(p), spanY(q)))
                end_x = @min(end_x, @max(o.x, r.x -| 1));
            if (q.top >= spanY(p).end and overlaps(spanX(p), spanX(q)))
                end_y = @min(end_y, @max(o.y, r.y -| 1));
        }
        o.w = end_x - o.x;
        o.h = end_y - o.y;
    }
}

// first pane row to draw when only `rows` of its `used_rows` fit (bottom crop)
pub fn visibleStart(used_rows: u16, rows: u16) u16 {
    return used_rows -| rows;
}

pub const Direction = enum { left, right, up, down };

/// The pane next to `panes[from]` in `dir` without wrapping: the nearest one, then the one level with its top or left edge.
pub fn neighbor(panes: []const PaneGeom, from: usize, dir: Direction) ?usize {
    if (from >= panes.len) return null;
    const f = panes[from];
    var best: ?usize = null;
    var best_gap: u32 = 0;
    var best_skew: u32 = 0;
    for (panes, 0..) |c, i| {
        if (i == from) continue;
        const horizontal = dir == .left or dir == .right;
        const along_f = if (horizontal) spanX(f) else spanY(f);
        const along_c = if (horizontal) spanX(c) else spanY(c);
        const across_f = if (horizontal) spanY(f) else spanX(f);
        const across_c = if (horizontal) spanY(c) else spanX(c);
        if (!overlaps(across_f, across_c)) continue;
        const gap = switch (dir) {
            .right, .down => if (along_c.start >= along_f.end) along_c.start - along_f.end else continue,
            .left, .up => if (along_c.end <= along_f.start) along_f.start - along_c.end else continue,
        };
        const skew = across_c.start -| across_f.start;
        if (best == null or gap < best_gap or (gap == best_gap and skew < best_skew)) {
            best = i;
            best_gap = gap;
            best_skew = skew;
        }
    }
    return best;
}

/// Index of the rect containing the cell, null on separators and outside.
pub fn rectAt(rects: []const Rect, col: u32, row: u32) ?usize {
    for (rects, 0..) |r, i| {
        if (col >= r.x and row >= r.y and col < @as(u32, r.x) + r.w and row < @as(u32, r.y) + r.h) return i;
    }
    return null;
}

const testing = std.testing;

fn right(r: Rect) u32 {
    return @as(u32, r.x) + r.w;
}

fn bottom(r: Rect) u32 {
    return @as(u32, r.y) + r.h;
}

fn inside(r: Rect, area: Rect) bool {
    return r.x >= area.x and r.y >= area.y and right(r) <= right(area) and bottom(r) <= bottom(area);
}

fn overlap(a: Rect, b: Rect) bool {
    return a.x < right(b) and b.x < right(a) and a.y < bottom(b) and b.y < bottom(a);
}

fn expectSane(rects: []const Rect, area: Rect) !void {
    for (rects, 0..) |r, i| {
        try testing.expect(inside(r, area));
        for (rects[i + 1 ..]) |s| try testing.expect(!overlap(r, s));
    }
}

test "window that fits is offset 1:1" {
    var out: [1]Rect = undefined;
    scalePanes(80, 24, &.{.{ .left = 0, .top = 0, .width = 80, .height = 24 }}, .{ .x = 2, .y = 1, .w = 100, .h = 30 }, &out);
    try testing.expectEqual(Rect{ .x = 2, .y = 1, .w = 80, .h = 24 }, out[0]);
}

test "side-by-side panes scale down with a separator column" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 140, .h = 40 };
    var out: [2]Rect = undefined;
    scalePanes(215, 57, &.{
        .{ .left = 0, .top = 0, .width = 108, .height = 57 },
        .{ .left = 109, .top = 0, .width = 106, .height = 57 },
    }, area, &out);
    try expectSane(&out, area);
    try testing.expect(right(out[0]) + 1 <= out[1].x);
    try testing.expect(right(out[1]) + 1 >= right(area));
}

test "stacked panes scale down with a separator row" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 10 };
    var out: [2]Rect = undefined;
    scalePanes(80, 24, &.{
        .{ .left = 0, .top = 0, .width = 80, .height = 11 },
        .{ .left = 0, .top = 12, .width = 80, .height = 12 },
    }, area, &out);
    try expectSane(&out, area);
    try testing.expect(bottom(out[0]) + 1 <= out[1].y);
}

const three_panes = [_]PaneGeom{
    .{ .left = 0, .top = 0, .width = 40, .height = 24 },
    .{ .left = 41, .top = 0, .width = 39, .height = 11 },
    .{ .left = 41, .top = 12, .width = 39, .height = 12 },
};

test "tiny area keeps rects inside and apart" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 4, .h = 2 };
    var out: [3]Rect = undefined;
    scalePanes(80, 24, &three_panes, area, &out);
    try expectSane(&out, area);
}

const grid_panes = [_]PaneGeom{
    .{ .left = 0, .top = 0, .width = 40, .height = 12 },
    .{ .left = 41, .top = 0, .width = 39, .height = 12 },
    .{ .left = 0, .top = 13, .width = 40, .height = 11 },
    .{ .left = 41, .top = 13, .width = 39, .height = 11 },
};

// neighbours in the window must keep a separator cell, or one of them collapses to nothing
fn expectSeparated(panes: []const PaneGeom, rects: []const Rect) !void {
    for (panes, rects) |p, r| {
        for (panes, rects) |q, s| {
            if (q.left >= spanX(p).end and overlaps(spanY(p), spanY(q)))
                try testing.expect(r.w == 0 or right(r) + 1 <= s.x);
            if (q.top >= spanY(p).end and overlaps(spanX(p), spanX(q)))
                try testing.expect(r.h == 0 or bottom(r) + 1 <= s.y);
        }
    }
}

test "every area size keeps rects inside, apart and separated" {
    var out: [4]Rect = undefined;
    for ([_][]const PaneGeom{ &three_panes, &grid_panes }) |panes| {
        const rects = out[0..panes.len];
        for (0..100) |w| {
            for (0..30) |h| {
                const area: Rect = .{ .x = 3, .y = 2, .w = @intCast(w), .h = @intCast(h) };
                scalePanes(80, 24, panes, area, rects);
                try expectSane(rects, area);
                try expectSeparated(panes, rects);
            }
        }
    }
}

test "only the axis that does not fit is scaled" {
    const area: Rect = .{ .x = 1, .y = 1, .w = 100, .h = 12 };
    var out: [3]Rect = undefined;
    scalePanes(80, 24, &three_panes, area, &out);
    try expectSane(&out, area);
    try testing.expectEqual(@as(u16, 1), out[0].x);
    try testing.expectEqual(@as(u16, 40), out[0].w);
    try testing.expectEqual(@as(u16, 42), out[1].x);
    try testing.expectEqual(@as(u16, 39), out[1].w);
    try testing.expect(bottom(out[1]) + 1 <= out[2].y);
}

test "zero-size window gives zero rects at the origin" {
    const area: Rect = .{ .x = 5, .y = 7, .w = 50, .h = 20 };
    var out: [2]Rect = undefined;
    const panes = [_]PaneGeom{
        .{ .left = 0, .top = 0, .width = 10, .height = 10 },
        .{ .left = 11, .top = 0, .width = 10, .height = 10 },
    };
    scalePanes(0, 24, &panes, area, &out);
    for (out) |r| try testing.expectEqual(Rect{ .x = 5, .y = 7, .w = 0, .h = 0 }, r);
    scalePanes(80, 0, &panes, area, &out);
    for (out) |r| try testing.expectEqual(Rect{ .x = 5, .y = 7, .w = 0, .h = 0 }, r);
}

test "pane geometry past the window edge is clamped" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 30 };
    var out: [1]Rect = undefined;
    scalePanes(80, 24, &.{.{ .left = 70, .top = 20, .width = 200, .height = 200 }}, area, &out);
    try testing.expectEqual(Rect{ .x = 70, .y = 20, .w = 10, .h = 4 }, out[0]);
    scalePanes(80, 24, &.{.{ .left = 70, .top = 20, .width = 200, .height = 200 }}, .{ .x = 0, .y = 0, .w = 40, .h = 12 }, &out);
    try expectSane(&out, .{ .x = 0, .y = 0, .w = 40, .h = 12 });
}

test "area at the end of the coordinate range does not overflow" {
    const area: Rect = .{ .x = 65530, .y = 65530, .w = 100, .h = 100 };
    var out: [3]Rect = undefined;
    scalePanes(80, 24, &three_panes, area, &out);
    for (out) |r| {
        try testing.expect(right(r) <= 65535);
        try testing.expect(bottom(r) <= 65535);
    }
}

test "visibleStart crops from the top" {
    try testing.expectEqual(@as(u16, 17), visibleStart(57, 40));
    try testing.expectEqual(@as(u16, 0), visibleStart(10, 40));
    try testing.expectEqual(@as(u16, 0), visibleStart(40, 40));
    try testing.expectEqual(@as(u16, 57), visibleStart(57, 0));
}

// | 0 | 1 |   0 is full height, 1 and 2 split the right column
// |   |---|
// |   | 2 |
const three = [_]PaneGeom{
    .{ .left = 0, .top = 0, .width = 100, .height = 50 },
    .{ .left = 101, .top = 0, .width = 99, .height = 24 },
    .{ .left = 101, .top = 25, .width = 99, .height = 25 },
};

test "neighbor moves between side-by-side and stacked panes" {
    try testing.expectEqual(@as(?usize, 1), neighbor(&three, 0, .right));
    try testing.expectEqual(@as(?usize, 0), neighbor(&three, 1, .left));
    try testing.expectEqual(@as(?usize, 0), neighbor(&three, 2, .left));
    try testing.expectEqual(@as(?usize, 2), neighbor(&three, 1, .down));
    try testing.expectEqual(@as(?usize, 1), neighbor(&three, 2, .up));
}

test "neighbor does not wrap at the window edge" {
    try testing.expectEqual(@as(?usize, null), neighbor(&three, 0, .left));
    try testing.expectEqual(@as(?usize, null), neighbor(&three, 1, .right));
    try testing.expectEqual(@as(?usize, null), neighbor(&three, 0, .up));
    try testing.expectEqual(@as(?usize, null), neighbor(&three, 2, .down));
}

test "neighbor prefers the nearest pane, then the one level with its top or left edge" {
    // | 0 | 1 | 2 |  with 3 under both 1 and 2
    const panes = [_]PaneGeom{
        .{ .left = 0, .top = 0, .width = 30, .height = 40 },
        .{ .left = 31, .top = 0, .width = 30, .height = 20 },
        .{ .left = 62, .top = 0, .width = 30, .height = 20 },
        .{ .left = 31, .top = 21, .width = 61, .height = 19 },
    };
    try testing.expectEqual(@as(?usize, 1), neighbor(&panes, 0, .right));
    try testing.expectEqual(@as(?usize, 3), neighbor(&panes, 2, .down));
    try testing.expectEqual(@as(?usize, 1), neighbor(&panes, 3, .up));
}

test "neighbor of a lone pane or a bad index is null" {
    try testing.expectEqual(@as(?usize, null), neighbor(three[0..1], 0, .right));
    try testing.expectEqual(@as(?usize, null), neighbor(&three, 7, .right));
}

test "rectAt finds the pane under a cell and misses separators" {
    const rects = [_]Rect{ .{ .x = 0, .y = 0, .w = 10, .h = 5 }, .{ .x = 11, .y = 0, .w = 10, .h = 5 } };
    try testing.expectEqual(@as(?usize, 0), rectAt(&rects, 0, 0));
    try testing.expectEqual(@as(?usize, 0), rectAt(&rects, 9, 4));
    try testing.expectEqual(@as(?usize, null), rectAt(&rects, 10, 2));
    try testing.expectEqual(@as(?usize, 1), rectAt(&rects, 11, 2));
    try testing.expectEqual(@as(?usize, null), rectAt(&rects, 5, 5));
}
