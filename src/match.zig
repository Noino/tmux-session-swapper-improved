const std = @import("std");
const testing = std.testing;

pub const max_positions = 128;

pub const Result = struct { score: i32, n: u8 }; // matched byte indices are positions[0..n], ascending

const base_score = 16;
const consecutive_bonus = 8;
const word_start_bonus = 10;
const first_byte_bonus = 6;
const max_gap_penalty = 20;

/// Finds the shortest window holding the query as a subsequence (fzf v1) and scores it
pub fn match(query: []const u8, candidate: []const u8, positions: *[max_positions]u16) ?Result {
    if (query.len == 0) return .{ .score = 0, .n = 0 };
    if (query.len > max_positions) return null;

    // positions are u16, so bytes past that never match
    const hay = candidate[0..@min(candidate.len, std.math.maxInt(u16) + 1)];
    var fold_case = true;
    for (query) |c| {
        if (std.ascii.isUpper(c)) fold_case = false;
    }

    var qi: usize = 0;
    var end: usize = 0;
    for (hay, 0..) |_, j| {
        if (matchAt(query[qi], hay, j, fold_case) == 0) continue;
        qi += 1;
        if (qi == query.len) {
            end = j;
            break;
        }
    } else return null;

    qi = query.len - 1;
    var start = end;
    while (true) : (start -= 1) {
        if (matchAt(query[qi], hay, start, fold_case) == 0) continue;
        if (qi == 0) break;
        qi -= 1;
    }

    var score: i32 = 0;
    var gap: usize = 0;
    var prev_end: usize = start;
    qi = 0;
    var j = start;
    while (qi < query.len) : (j += 1) {
        const width = matchAt(query[qi], hay, j, fold_case);
        if (width == 0) continue;
        score += base_score;
        if (qi > 0) {
            // a stray continuation byte in the query can land inside the previous folded letter
            if (j <= prev_end) score += consecutive_bonus else gap += j - prev_end;
        }
        if (isWordStart(hay, j)) score += word_start_bonus;
        if (j == 0) score += first_byte_bonus;
        positions[qi] = @intCast(j);
        prev_end = j + width;
        qi += 1;
    }
    score -= @intCast(@min(gap, max_gap_penalty));
    return .{ .score = score, .n = @intCast(query.len) };
}

/// Returns how many bytes of hay at i the query byte q matches, 0 for none
fn matchAt(q: u8, hay: []const u8, i: usize, fold_case: bool) usize {
    if (sameByte(q, hay[i], fold_case)) return 1;
    // an ascii query letter also matches its accented latin-1 letter, like fzf's default normalisation
    if (q < 0x80 and hay[i] == 0xc3 and i + 1 < hay.len) {
        if (latin1Base(hay[i + 1])) |base| {
            if (sameByte(q, base, fold_case)) return 2;
        }
    }
    return 0;
}

fn sameByte(q: u8, c: u8, fold_case: bool) bool {
    if (q == c) return true;
    return fold_case and q < 0x80 and std.ascii.toLower(c) == q;
}

/// Maps the second byte of a U+00C0..U+00FF letter to its unaccented ascii letter
fn latin1Base(second: u8) ?u8 {
    const table = "AAAAAA_CEEEEIIIIDNOOOOO_OUUUUY__aaaaaa_ceeeeiiiidnooooo_ouuuuy_y";
    if (second < 0x80 or second > 0xbf) return null;
    const base = table[second - 0x80];
    return if (base == '_') null else base;
}

fn isWordStart(hay: []const u8, i: usize) bool {
    if (i == 0) return true;
    return switch (hay[i - 1]) {
        '-', '_', ' ', '.', '/' => true,
        else => i >= 3 and std.mem.eql(u8, hay[i - 3 .. i], "›"),
    };
}

fn testScore(query: []const u8, candidate: []const u8) !i32 {
    var pos: [max_positions]u16 = undefined;
    const r = match(query, candidate, &pos) orelse return error.NoMatch;
    return r.score;
}

fn expectPositions(query: []const u8, candidate: []const u8, expected: []const u16) !void {
    var pos: [max_positions]u16 = undefined;
    const r = match(query, candidate, &pos) orelse return error.NoMatch;
    try testing.expectEqualSlices(u16, expected, pos[0..r.n]);
}

test "empty query matches with zero score" {
    var pos: [max_positions]u16 = undefined;
    const r = match("", "alpha", &pos).?;
    try testing.expectEqual(@as(i32, 0), r.score);
    try testing.expectEqual(@as(u8, 0), r.n);
}

test "no subsequence is null" {
    var pos: [max_positions]u16 = undefined;
    try testing.expect(match("xyz", "alpha", &pos) == null);
}

test "prefix positions" {
    try expectPositions("alp", "alpha", &.{ 0, 1, 2 });
}

test "smart case" {
    var pos: [max_positions]u16 = undefined;
    try testing.expect(match("ALP", "alpha", &pos) == null);
    try testing.expect(match("alp", "ALPHA", &pos) != null);
}

test "shortest window, not greedy" {
    try expectPositions("ab", "xaxab", &.{ 3, 4 });
}

test "consecutive bonus" {
    try testing.expect(try testScore("foo", "foo-bar") > try testScore("foo", "fxoxo-bar"));
}

test "word start bonus" {
    try testing.expect(try testScore("db", "dev-bug") > try testScore("db", "adxb"));
}

test "matches across word boundaries" {
    var pos: [max_positions]u16 = undefined;
    try testing.expect(match("abcfin", "ABC-1234-Foo-Finland", &pos) != null);
}

test "multi-byte candidate" {
    var pos: [max_positions]u16 = undefined;
    try testing.expect(match("fi", "Fïnland", &pos) != null);
}

test "query longer than max_positions is null" {
    var pos: [max_positions]u16 = undefined;
    const q: [max_positions + 1]u8 = @splat('a');
    const c: [200]u8 = @splat('a');
    try testing.expect(match(&q, &c, &pos) == null);
}

test "positions are the leftmost ones inside the shortest window" {
    try expectPositions("abcfin", "ABC-1234-Foo-Finland", &.{ 0, 1, 2, 9, 14, 15 });
}

test "accented latin-1 letters match their ascii base" {
    var pos: [max_positions]u16 = undefined;
    try expectPositions("fi", "Fïnland", &.{ 0, 1 });
    try expectPositions("a", "kä", &.{1});
    try testing.expect(match("FI", "Fïnland", &pos) == null);
    try testing.expectEqual(try testScore("fin", "finland"), try testScore("fin", "Fïnland"));
}

test "non-ascii query bytes compare exactly" {
    var pos: [max_positions]u16 = undefined;
    try expectPositions("ä", "kä", &.{ 1, 2 });
    try testing.expect(match("ä", "ka", &pos) == null);
    try testing.expect(match("ä", "KÄ", &pos) == null);
    try testing.expect(match("x", "\xc3", &pos) == null);
}

test "word start after the queue label separator" {
    try testing.expect(try testScore("w", "x›w") > try testScore("w", "xaw"));
}

test "gap penalty is capped" {
    const near = "a" ++ @as([30]u8, @splat('x')) ++ "b";
    const far = "a" ++ @as([50]u8, @splat('x')) ++ "b";
    try testing.expectEqual(@as(i32, 16 + 10 + 6 + 16 - 20), try testScore("ab", near));
    try testing.expectEqual(try testScore("ab", near), try testScore("ab", far));
}

test "query of exactly max_positions matches" {
    var pos: [max_positions]u16 = undefined;
    const q: [max_positions]u8 = @splat('a');
    const c: [200]u8 = @splat('a');
    const r = match(&q, &c, &pos).?;
    try testing.expectEqual(@as(u8, max_positions), r.n);
    try testing.expectEqual(@as(u16, max_positions - 1), pos[max_positions - 1]);
}

test "bytes past the u16 range never match" {
    const c = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(c);
    @memset(c, 'x');
    c[c.len - 1] = 'a';
    var pos: [max_positions]u16 = undefined;
    try testing.expect(match("a", c, &pos) == null);
    c[100] = 'a';
    try expectPositions("a", c, &.{100});
}
