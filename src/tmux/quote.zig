const std = @import("std");

/// Quotes one argument for a tmux command line, keeping it a single line.
pub fn quote(gpa: std.mem.Allocator, arg: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try append(gpa, &out, arg);
    return out.toOwnedSlice(gpa);
}

pub fn join(gpa: std.mem.Allocator, args: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (args, 0..) |arg, i| {
        if (i > 0) try out.append(gpa, ' ');
        try append(gpa, &out, arg);
    }
    return out.toOwnedSlice(gpa);
}

fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    // a newline would end the control-mode command line, so it needs the escaped form
    if (std.mem.findAny(u8, arg, "'\n\r") == null) {
        try out.append(gpa, '\'');
        try out.appendSlice(gpa, arg);
        try out.append(gpa, '\'');
        return;
    }
    try out.append(gpa, '"');
    for (arg) |ch| switch (ch) {
        // tmux expands $ and a leading ~ inside double quotes
        '\\', '"', '$', '~' => try out.appendSlice(gpa, &.{ '\\', ch }),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        else => try out.append(gpa, ch),
    };
    try out.append(gpa, '"');
}

fn expectQuote(arg: []const u8, want: []const u8) !void {
    const got = try quote(std.testing.allocator, arg);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "quote wraps plain args in single quotes" {
    try expectQuote("v1.2", "'v1.2'");
    try expectQuote("with space", "'with space'");
    try expectQuote("ä", "'ä'");
    try expectQuote("", "''");
    try expectQuote("~", "'~'");
}

test "quote keeps double quotes and dollars literal inside single quotes" {
    try expectQuote("a\"$b", "'a\"$b'");
}

test "quote switches to double quotes for a single quote" {
    try expectQuote("it's", "\"it's\"");
    try expectQuote("it's \"$x\"", "\"it's \\\"\\$x\\\"\"");
    try expectQuote("it's a\\b", "\"it's a\\\\b\"");
}

test "quote escapes tilde in double quotes so tmux does not expand it" {
    try expectQuote("~it's", "\"\\~it's\"");
}

test "quote never lets a newline end the command line" {
    try expectQuote("a\nb", "\"a\\nb\"");
    try expectQuote("a\rb", "\"a\\rb\"");
    try expectQuote("it's\n", "\"it's\\n\"");
}

test "join quotes each arg and separates with spaces" {
    const got = try join(std.testing.allocator, &.{ "display", "-p", "#S" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("'display' '-p' '#S'", got);
}

test "join of nothing is empty" {
    const got = try join(std.testing.allocator, &.{});
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("", got);
}
