//! Finds ANSI music in the bytes a program writes, before the terminal
//! stream parses them.
//!
//! Two forms are recognized:
//!
//!   - SyncTERM ANSI music: `CSI |`, a music string in the language of
//!     BASIC's PLAY statement (see mml.zig), then `^N` (0x0E).
//!   - DECPS, the VT520 play sound sequence: `CSI vol ; dur ; note... , ~`.
//!
//! The older `CSI M` form is not recognized because it is also Delete Line.
//!
//! This runs ahead of the stream so the stream's fast paths stay untouched.
//! It is exact because ESC moves a VT parser to the escape state from any
//! state, inside strings too, so `ESC [ |` is a `CSI |` wherever it occurs.
//! Every other byte passes through unchanged and in order. A sequence split
//! across two writes is held back until it can be told apart, at most
//! `max_sequence_bytes`.
const Filter = @This();

const std = @import("std");

/// The longest music string kept. A longer one is dropped and the rest of
/// it is shown as text, so a stray `CSI |` cannot swallow all output.
pub const max_music_bytes = 8192;

/// The longest DECPS sequence recognized, from the ESC.
pub const max_sequence_bytes = 64;

/// Volume, duration and up to 16 notes.
const max_params = 18;

/// A DECPS request. `duration` is in 1/32 of a second.
pub const Tone = struct {
    volume: u32,
    duration: u32,
    notes: []const u32,
};

const State = enum { ground, esc, csi_entry, csi_param, csi_comma, music };

state: State = .ground,

/// The start of a candidate sequence that ended the last input.
held: [max_sequence_bytes]u8 = undefined,
held_len: usize = 0,

params: [max_params]u32 = undefined,
param_count: usize = 0,

music: [max_music_bytes]u8 = undefined,
music_len: usize = 0,

/// Process `input`, calling these on `sink`, in order:
///
///   - `pass(bytes: []const u8)` for bytes that go to the terminal stream,
///   - `music(text: []const u8)` for each complete music string,
///   - `tone(tone: Tone)` for each DECPS sequence.
///
/// Slices passed to the sink are valid only during the call.
pub fn feed(self: *Filter, input: []const u8, sink: anytype) void {
    // input[pass_start..] not yet given to the sink and not captured.
    var pass_start: usize = 0;
    // Where the current candidate starts in input. Zero when it started
    // in an earlier input, whose bytes are in `held`.
    var cand_start: usize = 0;
    var i: usize = 0;

    while (i < input.len) {
        const c = input[i];
        switch (self.state) {
            .ground => {
                i = std.mem.indexOfScalarPos(u8, input, i, 0x1B) orelse input.len;
                if (i == input.len) break;
                cand_start = i;
                self.state = .esc;
                i += 1;
            },

            .esc => if (c == '[') {
                self.state = .csi_entry;
                i += 1;
            } else self.reject(sink),

            .csi_entry => switch (c) {
                '|' => {
                    i += 1;
                    self.accept(sink, input[pass_start..cand_start]);
                    pass_start = i;
                    self.state = .music;
                    self.music_len = 0;
                },
                '0'...'9', ';' => {
                    self.state = .csi_param;
                    self.params[0] = 0;
                    self.param_count = 1;
                },
                else => self.reject(sink),
            },

            .csi_param => {
                if (self.held_len + (i + 1 - cand_start) > max_sequence_bytes) {
                    self.reject(sink);
                    continue;
                }
                switch (c) {
                    '0'...'9' => {
                        const p = &self.params[self.param_count - 1];
                        p.* = p.* *| 10 +| (c - '0');
                        i += 1;
                    },
                    ';' => if (self.param_count == max_params) {
                        self.reject(sink);
                    } else {
                        self.params[self.param_count] = 0;
                        self.param_count += 1;
                        i += 1;
                    },
                    ',' => {
                        self.state = .csi_comma;
                        i += 1;
                    },
                    else => self.reject(sink),
                }
            },

            .csi_comma => if (c == '~') {
                i += 1;
                self.accept(sink, input[pass_start..cand_start]);
                pass_start = i;
                self.state = .ground;
                const p = self.params[0..self.param_count];
                sink.tone(.{
                    .volume = if (p.len > 0) p[0] else 0,
                    .duration = if (p.len > 1) p[1] else 0,
                    .notes = if (p.len > 2) p[2..] else &.{},
                });
            } else self.reject(sink),

            .music => switch (c) {
                0x0E => {
                    i += 1;
                    pass_start = i;
                    self.state = .ground;
                    sink.music(self.music[0..self.music_len]);
                },
                // ESC, CAN and SUB end a music string without playing it,
                // and are then handled as usual.
                0x1B, 0x18, 0x1A => {
                    pass_start = i;
                    self.state = .ground;
                },
                else => if (self.music_len == max_music_bytes) {
                    pass_start = i;
                    self.state = .ground;
                } else {
                    self.music[self.music_len] = c;
                    self.music_len += 1;
                    i += 1;
                    pass_start = i;
                },
            },
        }
    }

    switch (self.state) {
        .ground, .music => pass(sink, input[pass_start..]),
        .esc, .csi_entry, .csi_param, .csi_comma => {
            // Hold the candidate until the next input settles it. The
            // csi_param length check keeps it within `held`.
            pass(sink, input[pass_start..cand_start]);
            const rest = input[cand_start..];
            @memcpy(self.held[self.held_len..][0..rest.len], rest);
            self.held_len += rest.len;
        },
    }
}

/// Stop and forget any partial sequence or music string.
pub fn reset(self: *Filter) void {
    self.* = .{};
}

/// The candidate is ours: drop its held start and flush what came before.
fn accept(self: *Filter, sink: anytype, before: []const u8) void {
    self.held_len = 0;
    pass(sink, before);
}

/// The candidate is not ours. Its bytes pass through: those held from an
/// earlier input go now, and those in this input stay in the pass run. The
/// current byte is processed again from ground.
fn reject(self: *Filter, sink: anytype) void {
    self.state = .ground;
    if (self.held_len > 0) {
        sink.pass(self.held[0..self.held_len]);
        self.held_len = 0;
    }
}

fn pass(sink: anytype, bytes: []const u8) void {
    if (bytes.len > 0) sink.pass(bytes);
}

const TestSink = struct {
    const alloc = std.testing.allocator;
    out: std.ArrayList(u8) = .empty,
    events: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestSink) void {
        self.out.deinit(alloc);
        self.events.deinit(alloc);
    }

    pub fn pass(self: *TestSink, bytes: []const u8) void {
        self.out.appendSlice(alloc, bytes) catch unreachable;
    }

    pub fn music(self: *TestSink, text: []const u8) void {
        self.events.print(alloc, "[music {s}]", .{text}) catch unreachable;
    }

    pub fn tone(self: *TestSink, t: Tone) void {
        self.events.print(alloc, "[tone {d} {d} {any}]", .{ t.volume, t.duration, t.notes }) catch unreachable;
    }
};

/// Feed `input` whole, then again split at every position, and check that
/// each way gives the same result.
fn expectFiltered(input: []const u8, out: []const u8, events: []const u8) !void {
    for (0..input.len + 1) |split| {
        var f: Filter = .{};
        var sink: TestSink = .{};
        defer sink.deinit();
        f.feed(input[0..split], &sink);
        f.feed(input[split..], &sink);
        try std.testing.expectEqualStrings(out, sink.out.items);
        try std.testing.expectEqualStrings(events, sink.events.items);
    }
}

test "music strings are captured and removed" {
    try expectFiltered("a\x1b[|T120 CDE\x0eb", "ab", "[music T120 CDE]");
    try expectFiltered("\x1b[|C\x0e\x1b[|D\x0e", "", "[music C][music D]");
}

test "DECPS is captured and removed" {
    try expectFiltered("x\x1b[5;8;1;13,~y", "xy", "[tone 5 8 { 1, 13 }]");
    try expectFiltered("\x1b[;;,~", "", "[tone 0 0 { 0 }]");
    try expectFiltered("\x1b[3,~", "", "[tone 3 0 {  }]");
}

test "other sequences pass through untouched" {
    const text = "\x1b[1;31mred\x1b[0m\x1b[2'~\x1b[?25l\x1b]0;t\x07\x1bM\x1b[1,x";
    try expectFiltered(text, text, "");
    // Too many notes to be DECPS.
    const many = "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1,~";
    try expectFiltered(many, many, "");
}

test "ESC ends a music string, and starts what follows" {
    try expectFiltered("\x1b[|CDE\x1b[1mX", "\x1b[1mX", "");
    try expectFiltered("\x1b[|C\x1b[|D\x0e", "", "[music D]");
    try expectFiltered("\x1b[1;\x1b[|C\x0e", "\x1b[1;", "[music C]");
}

test "an overlong music string shows the rest as text" {
    var f: Filter = .{};
    var sink: TestSink = .{};
    defer sink.deinit();
    f.feed("\x1b[|", &sink);
    const long: [max_music_bytes]u8 = @splat('C');
    f.feed(&long, &sink);
    f.feed("tail\x0e", &sink);
    try std.testing.expectEqualStrings("tail\x0e", sink.out.items);
    try std.testing.expectEqualStrings("", sink.events.items);
}
