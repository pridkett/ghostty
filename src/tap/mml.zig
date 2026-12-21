//! The music language of BASIC's PLAY statement, as ANSI music uses it.
//!
//! A music string such as `T120 L8 O4 CDEFG4 P8 >C2` becomes a list of
//! notes for the speaker voice of the engine. The commands follow GW-BASIC
//! and QBasic: `O3 C` is middle C, the default is `T120 O4 L4 MN`, and
//! `MN`, `ML` and `MS` sound a note for 7/8, all, or 3/4 of its length.
//!
//! The state carries over from one music string to the next, as it did on
//! the BBS terminals that played these strings. `MF` and `MB` (foreground
//! and background) are accepted, but every string plays in the background
//! because a terminal cannot stall its output.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Engine frames per second. Kept here so this file has no dependencies.
pub const sample_rate = 48000;

/// The frequency of `N1`, the C three octaves below middle C.
const n1_hz: f64 = 32.703195662574829;

pub const Articulation = enum { normal, legato, staccato };

pub const State = struct {
    tempo: u32 = 120,
    octave: u32 = 4,
    length: u32 = 4,
    articulation: Articulation = .normal,
};

/// One note or rest for the speaker voice.
pub const Note = struct {
    /// Zero for a rest.
    hz: f32,
    /// Frames the tone sounds. At most `frames`.
    sound: u32,
    /// Frames from the start of this note to the start of the next.
    frames: u32,
    /// 0 to 1.
    amplitude: f32 = 1,
};

/// The frequency of note `n` counted from `N1` (n = 0).
pub fn noteHz(n: i32) f32 {
    return @floatCast(n1_hz * std.math.pow(f64, 2, @as(f64, @floatFromInt(n)) / 12));
}

/// Parse a music string, appending its notes to `out` and updating `state`.
/// Unknown characters are skipped, as the original players did.
pub fn parse(
    alloc: Allocator,
    state: *State,
    text: []const u8,
    out: *std.ArrayList(Note),
) Allocator.Error!void {
    var p: Parser = .{ .text = text };
    while (p.next()) |c| switch (c) {
        'A'...'G' => {
            const semis = [_]i32{ 9, 11, 0, 2, 4, 5, 7 };
            var n: i32 = @as(i32, @intCast(state.octave)) * 12 + semis[c - 'A'];
            switch (p.peek() orelse 0) {
                '#', '+' => {
                    p.pos += 1;
                    n += 1;
                },
                '-' => {
                    p.pos += 1;
                    n -= 1;
                },
                else => {},
            }
            const len = p.number() orelse state.length;
            try out.append(alloc, note(state, noteHz(n), len, p.dots()));
        },
        'N' => {
            const n = p.number() orelse continue;
            const hz: f32 = if (n == 0 or n > 84) 0 else noteHz(@intCast(n - 1));
            try out.append(alloc, note(state, hz, state.length, p.dots()));
        },
        'P', 'R' => {
            const len = p.number() orelse state.length;
            try out.append(alloc, note(state, 0, len, p.dots()));
        },
        'O' => if (p.number()) |n| {
            state.octave = @min(n, 6);
        },
        '<' => state.octave -|= 1,
        '>' => state.octave = @min(state.octave + 1, 6),
        'L' => if (p.number()) |n| {
            state.length = std.math.clamp(n, 1, 64);
        },
        'T' => if (p.number()) |n| {
            state.tempo = std.math.clamp(n, 32, 255);
        },
        'M' => switch (p.next() orelse 0) {
            'N' => state.articulation = .normal,
            'L' => state.articulation = .legato,
            'S' => state.articulation = .staccato,
            else => {}, // MF, MB: see the file comment.
        },
        else => {},
    };
}

/// A note of length `len` (4 is a quarter note) at the current tempo.
fn note(state: *const State, hz: f32, len: u32, dots: u32) Note {
    // A whole note lasts four beats: 240 / (tempo * len) seconds.
    var seconds = 240.0 / @as(f64, @floatFromInt(state.tempo * @max(len, 1)));
    for (0..dots) |_| seconds *= 1.5;
    const frames: u32 = @intFromFloat(@min(seconds, 60) * sample_rate);
    const sound: u32 = if (hz == 0) 0 else switch (state.articulation) {
        .normal => frames / 8 * 7,
        .legato => frames,
        .staccato => frames / 4 * 3,
    };
    return .{ .hz = hz, .sound = sound, .frames = frames };
}

const Parser = struct {
    text: []const u8,
    pos: usize = 0,

    /// The next command character, uppercased, skipping spaces.
    fn next(self: *Parser) ?u8 {
        while (self.pos < self.text.len) {
            const c = std.ascii.toUpper(self.text[self.pos]);
            self.pos += 1;
            if (c != ' ') return c;
        }
        return null;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.text.len) return null;
        return self.text[self.pos];
    }

    /// A decimal number, if one follows. Saturates rather than overflows.
    fn number(self: *Parser) ?u32 {
        const start = self.pos;
        var n: u32 = 0;
        while (self.pos < self.text.len and std.ascii.isDigit(self.text[self.pos])) : (self.pos += 1) {
            n = n *| 10 +| (self.text[self.pos] - '0');
        }
        return if (self.pos == start) null else n;
    }

    fn dots(self: *Parser) u32 {
        var n: u32 = 0;
        while (self.peek() == '.') : (self.pos += 1) n += 1;
        return @min(n, 4);
    }
};

fn testParse(state: *State, text: []const u8) !std.ArrayList(Note) {
    var notes: std.ArrayList(Note) = .empty;
    try parse(std.testing.allocator, state, text, &notes);
    return notes;
}

test "pitches follow BASIC octaves" {
    var state: State = .{};
    var notes = try testParse(&state, "o3 c n37 a o4 a c# d- b+");
    defer notes.deinit(std.testing.allocator);
    const hz = [_]f32{ 261.63, 261.63, 440, 880, 554.37, 554.37, 1046.5 };
    try std.testing.expectEqual(hz.len, notes.items.len);
    for (hz, notes.items) |want, n| try std.testing.expectApproxEqAbs(want, n.hz, 0.05);
}

test "lengths, dots, tempo and articulation" {
    var state: State = .{};
    var notes = try testParse(&state, "C C8 C4. P2 T60 ML C MS C");
    defer notes.deinit(std.testing.allocator);
    const items = notes.items;
    // A quarter note at T120 is half a second, sounding 7/8 of it.
    try std.testing.expectEqual(@as(u32, 24000), items[0].frames);
    try std.testing.expectEqual(@as(u32, 21000), items[0].sound);
    try std.testing.expectEqual(@as(u32, 12000), items[1].frames);
    try std.testing.expectEqual(@as(u32, 36000), items[2].frames);
    try std.testing.expectEqual(@as(f32, 0), items[3].hz);
    try std.testing.expectEqual(@as(u32, 48000), items[3].frames);
    try std.testing.expectEqual(@as(u32, 48000), items[4].sound);
    try std.testing.expectEqual(@as(u32, 36000), items[5].sound);
}

test "state carries over and values are clamped" {
    var state: State = .{};
    var first = try testParse(&state, "T999 L0 O9 >> MF X?!");
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), first.items.len);
    try std.testing.expectEqual(State{ .tempo = 255, .length = 1, .octave = 6 }, state);

    state.octave = 0;
    var second = try testParse(&state, "<C N0 N99999999999");
    defer second.deinit(std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 32.70), second.items[0].hz, 0.01);
    try std.testing.expectEqual(@as(f32, 0), second.items[1].hz);
    try std.testing.expectEqual(@as(f32, 0), second.items[2].hz);
}
