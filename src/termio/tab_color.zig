//! iTerm2's tab color sequences (OSC 6):
//!
//!   - `OSC 6 ; 1 ; bg ; red ; brightness ; N ST` sets one channel of the
//!     color, and likewise for `green` and `blue`. N is 0 to 255.
//!   - `OSC 6 ; 1 ; bg ; * ; default ST` removes the color.
//!
//! The terminal's OSC parser doesn't implement OSC 6. The stream handler gets
//! it as an unknown OSC and parses it here, which keeps this feature out of
//! the parser shared with libghostty-vt.
//!
//! https://iterm2.com/documentation-escape-codes.html
const std = @import("std");
const RGB = @import("../terminal/main.zig").color.RGB;

/// The most bytes to keep of an unknown OSC. This is longer than any valid
/// tab color sequence.
pub const max_osc_bytes = 64;

/// The result of applying a sequence to `current`, where null is no color.
/// Channels that were never set are 0, as in iTerm2. Content that isn't a tab
/// color sequence returns `current`.
pub fn apply(current: ?RGB, content: []const u8) ?RGB {
    const prefix = "6;1;bg;";
    if (!std.mem.startsWith(u8, content, prefix)) return current;

    var it = std.mem.splitScalar(u8, content[prefix.len..], ';');
    const channel = it.next() orelse return current;
    const verb = it.next() orelse return current;

    if (std.mem.eql(u8, channel, "*")) {
        if (!std.mem.eql(u8, verb, "default") or it.next() != null) return current;
        return null;
    }

    if (!std.mem.eql(u8, verb, "brightness")) return current;
    const value = std.fmt.parseInt(u8, it.next() orelse return current, 10) catch
        return current;
    if (it.next() != null) return current;

    var result: RGB = current orelse .{};
    if (std.mem.eql(u8, channel, "red")) {
        result.r = value;
    } else if (std.mem.eql(u8, channel, "green")) {
        result.g = value;
    } else if (std.mem.eql(u8, channel, "blue")) {
        result.b = value;
    } else return current;
    return result;
}

test "tab color: channels build up a color" {
    const testing = std.testing;
    var c: ?RGB = null;
    c = apply(c, "6;1;bg;red;brightness;135");
    try testing.expectEqual(RGB{ .r = 135 }, c.?);
    c = apply(c, "6;1;bg;green;brightness;175");
    c = apply(c, "6;1;bg;blue;brightness;215");
    try testing.expectEqual(RGB{ .r = 135, .g = 175, .b = 215 }, c.?);
}

test "tab color: default removes the color" {
    const c: ?RGB = .{ .r = 1, .g = 2, .b = 3 };
    try std.testing.expect(apply(c, "6;1;bg;*;default") == null);
}

test "tab color: anything else changes nothing" {
    const c: ?RGB = .{ .r = 1, .g = 2, .b = 3 };
    for ([_][]const u8{
        "",
        "6",
        "6;1;bg;",
        "6;1;bg;red",
        "6;1;bg;red;brightness",
        "6;1;bg;red;brightness;",
        "6;1;bg;red;brightness;256",
        "6;1;bg;red;brightness;-1",
        "6;1;bg;red;brightness;9;9",
        "6;1;bg;red;default",
        "6;1;bg;*;default;1",
        "6;1;bg;pink;brightness;9",
        "6;1;fg;red;brightness;9",
        "60;1;bg;red;brightness;9",
        "7400;status=busy",
    }) |content| {
        try std.testing.expectEqual(c, apply(c, content));
        try std.testing.expect(apply(null, content) == null);
    }
}

test "tab color: the stream passes OSC 6 on as an unknown OSC" {
    const terminal = @import("../terminal/main.zig");
    const Handler = struct {
        color: ?RGB = null,

        pub fn deinit(_: *@This()) void {}

        pub fn vt(
            self: *@This(),
            comptime action: terminal.StreamAction.Tag,
            value: terminal.StreamAction.Value(action),
        ) void {
            if (comptime action == .osc_unknown) {
                self.color = apply(self.color, value.content);
            }
        }
    };

    var s: terminal.Stream(Handler) = .init(.{
        .allocator = std.testing.allocator,
        .handler = .{},
        .osc_unknown_max_bytes = max_osc_bytes,
    });
    defer s.deinit();
    s.nextSlice("\x1b]6;1;bg;red;brightness;10\x07\x1b]6;1;bg;blue;brightness;30\x1b\\");
    try std.testing.expectEqual(RGB{ .r = 10, .b = 30 }, s.handler.color.?);
    s.nextSlice("\x1b]6;1;bg;*;default\x07");
    try std.testing.expect(s.handler.color == null);
}
