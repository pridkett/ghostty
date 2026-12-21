//! Terminal Audio Protocol (TAP) support.
//!
//! This implements the complete-clip subset of the TAP draft
//! (https://gist.github.com/sopyb/ec682c9dbb1899f70039b6e81b0b546c) plus the
//! `rg-mix-1` extension (effects and music buses, fades) and `ogg/opus`
//! clips, as Renegade BBS uses them. Programs send `ESC _ A ... ESC \`.
//!
//! It also plays ANSI music: SyncTERM's `CSI | ... ^N` music strings and
//! DECPS, on a PC-speaker voice (see ansi_music.zig and mml.zig).
//!
//! Everything lives in this directory. The rest of Ghostty touches it in
//! four places: the stream handler forwards `A` APCs to a `Session`, termio
//! runs output through the session's music filter, the termio derived
//! config carries the `audio-protocol*` and `ansi-music` options, and the
//! config defines them. Sound output is macOS only for now.
const std = @import("std");
const builtin = @import("builtin");

pub const command = @import("command.zig");
pub const Engine = @import("Engine.zig");
pub const Session = @import("Session.zig");
pub const mml = @import("mml.zig");
pub const MusicFilter = @import("ansi_music.zig");

/// Whether this build can play sound.
pub const supported = builtin.os.tag == .macos;

const coreaudio = if (supported) @import("coreaudio.zig") else struct {};

/// The largest single TAP APC the stream handler keeps. The draft caps an
/// inline chunk at 4096 base64 bytes; allow headroom for control keys and
/// senders that chunk more generously.
pub const max_apc_bytes = 64 * 1024;

var engine_lock: Engine.SpinLock = .{};
var engine_state: enum { off, on, failed } = .off;
var engine: Engine = undefined;
var next_owner: std.atomic.Value(u32) = .init(1);

/// A unique id for a terminal's streams.
pub fn newOwner() u32 {
    return next_owner.fetchAdd(1, .monotonic);
}

/// The shared engine, started on first use. Null if sound is unavailable.
pub fn sharedEngine() ?*Engine {
    if (comptime !supported) return null;
    engine_lock.lock();
    defer engine_lock.unlock();
    switch (engine_state) {
        .on => return &engine,
        .failed => return null,
        .off => {},
    }
    engine = .init(std.heap.c_allocator);
    coreaudio.start(&engine) catch |err| {
        std.log.scoped(.tap).warn("audio output unavailable: {}", .{err});
        engine_state = .failed;
        return null;
    };
    engine_state = .on;
    return &engine;
}

/// The shared engine if it is already running; never starts it.
pub fn runningEngine() ?*Engine {
    engine_lock.lock();
    defer engine_lock.unlock();
    return if (engine_state == .on) &engine else null;
}

pub const Format = enum { s16le, opus };

pub const DecodeError = error{ Unsupported, InvalidData, OutOfMemory };

/// Decode a complete clip into the engine's interleaved stereo f32 at
/// 48 kHz, allocated with `alloc`.
pub fn decode(
    alloc: std.mem.Allocator,
    format: Format,
    rate: u32,
    channels: u32,
    data: []const u8,
) DecodeError![]f32 {
    switch (format) {
        .s16le => return pcm16(alloc, rate, channels, data),
        .opus => {
            if (comptime !supported) return error.Unsupported;
            return coreaudio.decode(alloc, data, "Oggf") catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidData,
            };
        },
    }
}

/// Convert s16le PCM to stereo f32 at 48 kHz, resampling linearly.
fn pcm16(alloc: std.mem.Allocator, rate: u32, channels: u32, data: []const u8) DecodeError![]f32 {
    const frame_bytes = 2 * channels;
    if (channels < 1 or channels > 2 or data.len % frame_bytes != 0) return error.InvalidData;
    const in_frames = data.len / frame_bytes;
    if (in_frames == 0) return error.InvalidData;
    const out_frames = in_frames * Engine.sample_rate / rate;
    const out = try alloc.alloc(f32, out_frames * 2);

    const sample = struct {
        fn at(d: []const u8, frame: usize, ch: usize, n: usize) f32 {
            const c = if (n == 1) 0 else ch;
            const off = (frame * n + c) * 2;
            const v = std.mem.readInt(i16, d[off..][0..2], .little);
            return @as(f32, @floatFromInt(v)) / 32768;
        }
    };

    const step = @as(f64, @floatFromInt(rate)) / Engine.sample_rate;
    for (0..out_frames) |i| {
        const src = @as(f64, @floatFromInt(i)) * step;
        const a: usize = @intFromFloat(src);
        const b = @min(a + 1, in_frames - 1);
        const t: f32 = @floatCast(src - @as(f64, @floatFromInt(a)));
        for (0..2) |ch| {
            const x = sample.at(data, a, ch, channels);
            const y = sample.at(data, b, ch, channels);
            out[i * 2 + ch] = x + (y - x) * t;
        }
    }
    return out;
}

test {
    _ = command;
    _ = Engine;
    _ = Session;
    _ = mml;
    _ = MusicFilter;
}

test "pcm16 mono to stereo at 48 kHz" {
    const alloc = std.testing.allocator;
    const data = [_]u8{ 0x00, 0x40, 0x00, 0x40 }; // two frames of 0.5
    const out = try pcm16(alloc, 48000, 1, &data);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out[1], 0.001);
}
