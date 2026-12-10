//! Parser for Terminal Audio Protocol (TAP) commands.
//!
//! A TAP command is an APC whose body starts with `A`:
//!
//!     ESC _ A <key>=<value>[,<key>=<value>]* [; <payload>] ESC \
//!
//! This parses the body after the `A`. Keys are single characters. Unknown
//! keys are ignored, as the draft requires, so extensions degrade safely.
const std = @import("std");

pub const Action = enum(u8) {
    transmit = 't',
    query = 'q',
    play = 'p',
    delete = 'd',
};

pub const Error = error{InvalidCommand};

pub const Command = struct {
    action: Action,

    /// `i`: stream id. Zero means absent (and "all" for delete).
    id: u32 = 0,

    /// `q`: 0 all replies, 1 errors only, 2 none.
    quiet: u2 = 0,

    /// `m`: more chunks follow.
    more: ?bool = null,

    /// `t`: transport medium. Only `d` (inline base64) is supported.
    medium: u8 = 'd',

    /// `s`, `r`, `c`: format of a new stream (first chunk only).
    format: ?[]const u8 = null,
    rate: ?u32 = null,
    channels: ?u32 = null,

    /// `P`: autoplay once complete.
    autoplay: ?bool = null,

    /// `L`: extra plays; maxInt(u32) loops forever.
    loops: ?u32 = null,

    /// `p`: 1 play/resume, 2 pause, 3 stop.
    state: ?u8 = null,

    /// `v`: volume 0-100.
    volume: ?u32 = null,

    /// `k`: seek target in milliseconds.
    seek: ?u32 = null,

    /// `b` (rg-mix-1): 0 effects, 1 music.
    bus: ?u8 = null,

    /// `F` (rg-mix-1): fade in milliseconds.
    fade: ?u32 = null,

    /// The raw payload after `;` (base64 for inline transmit).
    payload: []const u8 = "",
};

/// Parse the APC body that follows the `A` identifier. The returned command
/// borrows slices from `body`.
pub fn parse(body: []const u8) Error!Command {
    const semi = std.mem.indexOfScalar(u8, body, ';');
    const control = if (semi) |i| body[0..i] else body;
    const payload = if (semi) |i| body[i + 1 ..] else "";

    var action: ?Action = null;
    var cmd: Command = .{ .action = .query, .payload = payload };

    var it = std.mem.splitScalar(u8, control, ',');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        if (pair.len < 3 or pair[1] != '=') return error.InvalidCommand;
        const key = pair[0];
        const value = pair[2..];
        switch (key) {
            'a' => {
                if (value.len != 1) return error.InvalidCommand;
                action = switch (value[0]) {
                    't' => .transmit,
                    'q' => .query,
                    'p' => .play,
                    'd' => .delete,
                    else => return error.InvalidCommand,
                };
            },
            'i' => cmd.id = try int(value),
            'q' => cmd.quiet = switch (try int(value)) {
                0 => 0,
                1 => 1,
                2 => 2,
                else => return error.InvalidCommand,
            },
            'm' => cmd.more = try flag(value),
            't' => {
                if (value.len != 1) return error.InvalidCommand;
                cmd.medium = value[0];
            },
            's' => cmd.format = value,
            'r' => cmd.rate = try int(value),
            'c' => cmd.channels = try int(value),
            'P' => cmd.autoplay = try flag(value),
            'L' => cmd.loops = try int(value),
            'p' => cmd.state = switch (try int(value)) {
                1, 2, 3 => |v| @intCast(v),
                else => return error.InvalidCommand,
            },
            'v' => {
                const v = try int(value);
                if (v > 100) return error.InvalidCommand;
                cmd.volume = v;
            },
            'k' => cmd.seek = try int(value),
            'b' => cmd.bus = switch (try int(value)) {
                0, 1 => |v| @intCast(v),
                else => return error.InvalidCommand,
            },
            'F' => cmd.fade = try int(value),
            else => {}, // Unknown keys are ignored.
        }
    }

    cmd.action = action orelse return error.InvalidCommand;
    return cmd;
}

fn int(value: []const u8) Error!u32 {
    return std.fmt.parseInt(u32, value, 10) catch error.InvalidCommand;
}

fn flag(value: []const u8) Error!bool {
    return switch (try int(value)) {
        0 => false,
        1 => true,
        else => error.InvalidCommand,
    };
}

test "parse transmit first chunk" {
    const cmd = try parse("a=t,t=d,i=7,s=ogg/opus,r=48000,c=2,P=0,b=1,m=1,q=2;AAAA");
    try std.testing.expectEqual(Action.transmit, cmd.action);
    try std.testing.expectEqual(@as(u32, 7), cmd.id);
    try std.testing.expectEqualStrings("ogg/opus", cmd.format.?);
    try std.testing.expectEqual(@as(u32, 48000), cmd.rate.?);
    try std.testing.expectEqual(@as(u32, 2), cmd.channels.?);
    try std.testing.expectEqual(false, cmd.autoplay.?);
    try std.testing.expectEqual(@as(u8, 1), cmd.bus.?);
    try std.testing.expectEqual(true, cmd.more.?);
    try std.testing.expectEqual(@as(u2, 2), cmd.quiet);
    try std.testing.expectEqualStrings("AAAA", cmd.payload);
}

test "parse play with loops and fade" {
    const cmd = try parse("a=p,i=3,p=1,k=0,v=35,L=4294967295,F=1200,q=2");
    try std.testing.expectEqual(Action.play, cmd.action);
    try std.testing.expectEqual(@as(u8, 1), cmd.state.?);
    try std.testing.expectEqual(@as(u32, 0), cmd.seek.?);
    try std.testing.expectEqual(@as(u32, 35), cmd.volume.?);
    try std.testing.expectEqual(std.math.maxInt(u32), cmd.loops.?);
    try std.testing.expectEqual(@as(u32, 1200), cmd.fade.?);
}

test "parse ignores unknown keys" {
    const cmd = try parse("a=q,Z=9");
    try std.testing.expectEqual(Action.query, cmd.action);
}

test "parse rejects bad input" {
    try std.testing.expectError(error.InvalidCommand, parse("i=1"));
    try std.testing.expectError(error.InvalidCommand, parse("a=x"));
    try std.testing.expectError(error.InvalidCommand, parse("a=p,v=101"));
    try std.testing.expectError(error.InvalidCommand, parse("a=p,p=4"));
    try std.testing.expectError(error.InvalidCommand, parse("a=p,iii"));
}
