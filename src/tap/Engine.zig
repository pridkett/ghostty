//! The TAP mixer. One engine serves every surface in the app. Streams are
//! keyed by an owner (one per terminal) and the client's stream id, so two
//! terminals cannot touch each other's streams.
//!
//! Audio is held as interleaved stereo f32 at 48 kHz. The output backend
//! calls `render` from its real-time thread; everything else runs on termio
//! threads. A spin lock guards the stream list. Critical sections are short
//! and nothing is allocated or freed while it is held.
const Engine = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const mml = @import("mml.zig");

pub const sample_rate = mml.sample_rate;

pub const Note = mml.Note;

/// The notes a speaker queues before it drops new ones.
pub const speaker_queue = 4096;

/// The level of a full-volume speaker note. A square wave is loud.
const speaker_level = 0.25;

/// Attack and release of each speaker note, short enough to stay crisp.
const speaker_ramp = 48; // 1 ms

/// The loop count that repeats forever (TAP `L=4294967295`).
pub const forever = std.math.maxInt(u32);

/// A short ramp that keeps starts, stops and pauses from clicking.
const declick_frames = 192; // 4 ms

/// rg-mix-1 buses. The one-stream rule of TAP v1 applies within a bus.
pub const Bus = enum(u8) { effects = 0, music = 1 };

pub const PlayState = enum(u8) { playing = 1, paused = 2, stopped = 3 };

const AfterFade = enum { none, pause, stop };

const Stream = struct {
    owner: u32,
    id: u32,
    bus: Bus,
    pcm: []f32,
    pos: usize = 0,
    state: PlayState = .stopped,
    loops: u32 = 0,
    volume: f32 = 1,
    gain: f32 = 0,
    target: f32 = 0,
    step: f32 = 1,
    after: AfterFade = .none,

    fn frames(self: *const Stream) usize {
        return self.pcm.len / 2;
    }
};

pub const Control = struct {
    state: ?u8 = null,
    volume: ?u32 = null,
    loops: ?u32 = null,
    seek_ms: ?u32 = null,
    fade_ms: ?u32 = null,
};

pub const Info = struct {
    state: PlayState,
    volume: u32,
    position_ms: u32,
    length_ms: u32,
    loops: u32,
};

pub const ControlError = error{ NotFound, InvalidSeek };

/// A terminal's PC-speaker voice for ANSI music: a queue of notes that is
/// synthesized as it plays, so a long tune costs no memory.
const Speaker = struct {
    owner: u32,
    /// A ring of `speaker_queue` notes.
    notes: []Note,
    head: usize = 0,
    len: usize = 0,
    /// Frames played of the note at `head`.
    pos: u32 = 0,
    phase: f32 = 0,

    fn mix(self: *Speaker, out: []f32, master: f32) void {
        const frames = out.len / 2;
        var f: usize = 0;
        while (f < frames and self.len > 0) : (f += 1) {
            const n = self.notes[self.head];
            if (self.pos < n.sound) {
                const dt = n.hz / sample_rate;
                const ramp = @min(self.pos, n.sound - self.pos, speaker_ramp);
                const env = @as(f32, @floatFromInt(ramp)) / speaker_ramp;
                const v = square(self.phase, dt) * n.amplitude * speaker_level * env * master;
                out[f * 2] += v;
                out[f * 2 + 1] += v;
                self.phase += dt;
                if (self.phase >= 1) self.phase -= 1;
            }
            self.pos += 1;
            if (self.pos >= n.frames) {
                self.pos = 0;
                self.phase = 0;
                self.head = (self.head + 1) % self.notes.len;
                self.len -= 1;
            }
        }
    }

    /// A square wave with PolyBLEP corners, so high notes do not alias.
    fn square(t: f32, dt: f32) f32 {
        const naive: f32 = if (t < 0.5) 1 else -1;
        const t2 = if (t < 0.5) t + 0.5 else t - 0.5;
        return naive + blep(t, dt) - blep(t2, dt);
    }

    fn blep(t: f32, dt: f32) f32 {
        if (t < dt) {
            const x = t / dt;
            return x + x - x * x - 1;
        }
        if (t > 1 - dt) {
            const x = (t - 1) / dt;
            return x * x + x + x + 1;
        }
        return 0;
    }
};

alloc: Allocator,
lock: SpinLock = .{},
streams: std.ArrayList(*Stream) = .empty,
speakers: std.ArrayList(*Speaker) = .empty,
master: f32 = 1,

pub fn init(alloc: Allocator) Engine {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *Engine) void {
    for (self.streams.items) |s| self.destroy(s);
    self.streams.deinit(self.alloc);
    for (self.speakers.items) |s| self.destroySpeaker(s);
    self.speakers.deinit(self.alloc);
}

/// Set the app-wide volume, 0 to 1.
pub fn setMaster(self: *Engine, volume: f32) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.master = std.math.clamp(volume, 0, 1);
}

/// Add a decoded stream, replacing any stream with the same owner and id.
/// The engine takes ownership of `pcm` (allocated with the engine's
/// allocator) even on error.
pub fn load(
    self: *Engine,
    owner: u32,
    id: u32,
    bus: Bus,
    pcm: []f32,
    loops: u32,
    autoplay: bool,
) Allocator.Error!void {
    errdefer self.alloc.free(pcm);
    const stream = try self.alloc.create(Stream);
    errdefer self.alloc.destroy(stream);
    stream.* = .{ .owner = owner, .id = id, .bus = bus, .pcm = pcm, .loops = loops };

    const old = old: {
        try self.lockWithRoom(*Stream, &self.streams);
        defer self.lock.unlock();
        const old = self.take(owner, id);
        self.streams.appendAssumeCapacity(stream);
        if (autoplay) self.play(stream, 0);
        break :old old;
    };
    if (old) |s| self.destroy(s);
}

/// Take the lock with room in `list` for one more item. The list may be
/// read by `render` at any time, so it grows into a buffer allocated
/// outside the lock and swapped in under it.
fn lockWithRoom(self: *Engine, comptime T: type, list: *std.ArrayList(T)) Allocator.Error!void {
    while (true) {
        self.lock.lock();
        if (list.items.len < list.capacity) return;
        const capacity = list.capacity;
        self.lock.unlock();

        const buf = try self.alloc.alloc(T, @max(8, capacity * 2));
        self.lock.lock();
        const free = if (list.capacity == capacity) old: {
            const old = list.allocatedSlice();
            @memcpy(buf[0..list.items.len], list.items);
            list.items.ptr = buf.ptr;
            list.capacity = buf.len;
            break :old old;
        } else buf; // Another thread grew it first.
        self.lock.unlock();
        self.alloc.free(free);
    }
}

/// Stop and free one stream. Returns false if it does not exist.
pub fn remove(self: *Engine, owner: u32, id: u32) bool {
    const old = old: {
        self.lock.lock();
        defer self.lock.unlock();
        break :old self.take(owner, id);
    };
    const s = old orelse return false;
    self.destroy(s);
    return true;
}

/// Stop and free every stream of one owner.
pub fn removeOwner(self: *Engine, owner: u32) void {
    var removed: std.ArrayList(*Stream) = .empty;
    defer removed.deinit(self.alloc);
    {
        self.lock.lock();
        defer self.lock.unlock();
        var i: usize = 0;
        while (i < self.streams.items.len) {
            const s = self.streams.items[i];
            if (s.owner != owner) {
                i += 1;
                continue;
            }
            _ = self.streams.swapRemove(i);
            removed.append(self.alloc, s) catch {
                // Out of memory: leak rather than free under the lock.
                continue;
            };
        }
    }
    for (removed.items) |s| self.destroy(s);

    const speaker = speaker: {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.speakers.items, 0..) |s, i| {
            if (s.owner == owner) break :speaker self.speakers.swapRemove(i);
        }
        break :speaker null;
    };
    if (speaker) |s| self.destroySpeaker(s);
}

/// Queue notes on an owner's speaker, after any it is still playing.
/// Notes past `speaker_queue` waiting are dropped.
pub fn speak(self: *Engine, owner: u32, notes: []const Note) Allocator.Error!void {
    if (notes.len == 0) return;
    {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.findSpeaker(owner)) |s| return queueNotes(s, notes);
    }

    const s = try self.alloc.create(Speaker);
    errdefer self.alloc.destroy(s);
    s.* = .{ .owner = owner, .notes = try self.alloc.alloc(Note, speaker_queue) };
    errdefer self.alloc.free(s.notes);

    try self.lockWithRoom(*Speaker, &self.speakers);
    defer self.lock.unlock();
    // Only this owner's termio thread adds its speaker, so it is not there.
    self.speakers.appendAssumeCapacity(s);
    queueNotes(s, notes);
}

/// Stop an owner's speaker and drop its queued notes.
pub fn hush(self: *Engine, owner: u32) void {
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.findSpeaker(owner) orelse return;
    s.len = 0;
    s.pos = 0;
}

/// Whether an owner's speaker has notes left to play.
pub fn speaking(self: *Engine, owner: u32) bool {
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.findSpeaker(owner) orelse return false;
    return s.len > 0;
}

fn queueNotes(s: *Speaker, notes: []const Note) void {
    for (notes) |n| {
        if (s.len == s.notes.len) return;
        s.notes[(s.head + s.len) % s.notes.len] = n;
        s.len += 1;
    }
}

fn findSpeaker(self: *Engine, owner: u32) ?*Speaker {
    for (self.speakers.items) |s| {
        if (s.owner == owner) return s;
    }
    return null;
}

fn destroySpeaker(self: *Engine, s: *Speaker) void {
    self.alloc.free(s.notes);
    self.alloc.destroy(s);
}

/// Apply TAP `a=p` keys to a stream.
pub fn control(self: *Engine, owner: u32, id: u32, c: Control) ControlError!void {
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.find(owner, id) orelse return error.NotFound;

    if (c.seek_ms) |ms| {
        const frame = @as(usize, ms) * sample_rate / 1000;
        if (frame > s.frames()) return error.InvalidSeek;
        s.pos = frame;
    }
    if (c.loops) |l| s.loops = l;
    if (c.volume) |v| {
        s.volume = @as(f32, @floatFromInt(v)) / 100;
        if (s.state == .playing and s.after == .none) {
            s.target = s.volume;
            s.step = s.volume / declick_frames;
        }
    }

    const fade = fadeFrames(c.fade_ms);
    if (c.state) |state| switch (state) {
        1 => self.play(s, fade),
        2 => fadeOut(s, fade, .pause),
        3 => fadeOut(s, fade, .stop),
        else => {},
    };
}

/// Report a stream's state for `a=q,i=<id>`.
pub fn info(self: *Engine, owner: u32, id: u32) ?Info {
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.find(owner, id) orelse return null;
    return .{
        .state = s.state,
        .volume = @intFromFloat(@round(s.volume * 100)),
        .position_ms = @intCast(s.pos * 1000 / sample_rate),
        .length_ms = @intCast(s.frames() * 1000 / sample_rate),
        .loops = s.loops,
    };
}

/// Mix every playing stream into `out`, interleaved stereo. Called from the
/// audio thread.
pub fn render(self: *Engine, out: []f32) void {
    @memset(out, 0);
    self.lock.lock();
    defer self.lock.unlock();

    const frames = out.len / 2;
    for (self.streams.items) |s| {
        var f: usize = 0;
        while (f < frames and s.state == .playing) : (f += 1) {
            if (s.pos >= s.frames()) {
                if (s.loops == 0 or s.frames() == 0) {
                    s.state = .stopped;
                    break;
                }
                if (s.loops != forever) s.loops -= 1;
                s.pos = 0;
            }

            const g = s.gain * self.master;
            out[f * 2] += s.pcm[s.pos * 2] * g;
            out[f * 2 + 1] += s.pcm[s.pos * 2 + 1] * g;
            s.pos += 1;

            if (s.gain < s.target) {
                s.gain = @min(s.target, s.gain + s.step);
            } else if (s.gain > s.target) {
                s.gain = @max(s.target, s.gain - s.step);
            }

            if (s.after != .none and s.gain <= 0) {
                finish(s);
                break;
            }
        }
    }

    for (self.speakers.items) |s| s.mix(out, self.master);

    for (out) |*v| v.* = std.math.clamp(v.*, -1, 1);
}

/// Start or resume `s`, pausing whatever else plays on its owner's bus.
fn play(self: *Engine, s: *Stream, fade: u32) void {
    for (self.streams.items) |other| {
        if (other == s or other.owner != s.owner or other.bus != s.bus) continue;
        if (other.state == .playing) fadeOut(other, fade, .pause);
    }

    if (s.pos >= s.frames()) s.pos = 0;
    if (s.state != .playing or s.after != .none) s.gain = 0;
    s.state = .playing;
    s.after = .none;
    s.target = s.volume;
    s.step = s.volume / @as(f32, @floatFromInt(@max(fade, declick_frames)));
}

fn fadeOut(s: *Stream, fade: u32, after: AfterFade) void {
    if (s.state != .playing) {
        s.after = after;
        finish(s);
        return;
    }
    s.after = after;
    s.target = 0;
    s.step = @max(s.gain, 0.0001) / @as(f32, @floatFromInt(@max(fade, declick_frames)));
}

fn finish(s: *Stream) void {
    switch (s.after) {
        .none => {},
        .pause => if (s.state == .playing) {
            s.state = .paused;
        },
        .stop => {
            s.state = .stopped;
            s.pos = 0;
        },
    }
    s.after = .none;
    s.gain = 0;
}

fn fadeFrames(ms: ?u32) u32 {
    const v: u32 = @min(ms orelse 0, 10_000);
    return v * (sample_rate / 1000);
}

fn find(self: *Engine, owner: u32, id: u32) ?*Stream {
    for (self.streams.items) |s| {
        if (s.owner == owner and s.id == id) return s;
    }
    return null;
}

fn take(self: *Engine, owner: u32, id: u32) ?*Stream {
    for (self.streams.items, 0..) |s, i| {
        if (s.owner == owner and s.id == id) {
            _ = self.streams.swapRemove(i);
            return s;
        }
    }
    return null;
}

fn destroy(self: *Engine, s: *Stream) void {
    self.alloc.free(s.pcm);
    self.alloc.destroy(s);
}

/// A minimal spin lock, safe to take from the real-time audio thread
/// without a syscall.
pub const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    pub fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

fn testPcm(alloc: Allocator, frames: usize, value: f32) ![]f32 {
    const pcm = try alloc.alloc(f32, frames * 2);
    @memset(pcm, value);
    return pcm;
}

test "effects pause each other but not music" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    try e.load(1, 10, .music, try testPcm(alloc, 48000, 0.1), forever, true);
    try e.load(1, 20, .effects, try testPcm(alloc, 48000, 0.1), 0, true);
    try e.load(1, 21, .effects, try testPcm(alloc, 48000, 0.1), 0, true);

    var out: [2048]f32 = undefined;
    e.render(&out);
    e.render(&out);

    try std.testing.expectEqual(PlayState.playing, e.info(1, 10).?.state);
    try std.testing.expectEqual(PlayState.paused, e.info(1, 20).?.state);
    try std.testing.expectEqual(PlayState.playing, e.info(1, 21).?.state);
}

test "loads from many threads" {
    const alloc = std.heap.page_allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    const Loader = struct {
        fn run(engine: *Engine, owner: u32) void {
            for (1..200) |id| {
                const pcm = testPcm(engine.alloc, 4, 0.1) catch return;
                engine.load(owner, @intCast(id), .effects, pcm, 0, true) catch return;
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 1..) |*t, owner| t.* = try std.Thread.spawn(.{}, Loader.run, .{ &e, @as(u32, @intCast(owner)) });
    var out: [64]f32 = undefined;
    for (0..1000) |_| e.render(&out);
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 4 * 199), e.streams.items.len);
}

test "speaker plays queued notes in order then stops" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    // 440 Hz for 100 frames, then a rest, then 880 Hz.
    try e.speak(7, &.{
        .{ .hz = 440, .sound = 100, .frames = 120 },
        .{ .hz = 0, .sound = 0, .frames = 80 },
    });
    try e.speak(7, &.{.{ .hz = 880, .sound = 100, .frames = 100 }});
    try std.testing.expect(e.speaking(7));
    try std.testing.expect(!e.speaking(8));

    var out: [600]f32 = undefined; // 300 frames
    e.render(&out);
    // Sounding mid-note, silent in the gap and the rest, sounding again.
    try std.testing.expect(@abs(out[50 * 2]) > 0.2);
    try std.testing.expectEqual(@as(f32, 0), out[110 * 2]);
    try std.testing.expectEqual(@as(f32, 0), out[150 * 2]);
    try std.testing.expect(@abs(out[250 * 2]) > 0.2);
    try std.testing.expect(!e.speaking(7));

    try e.speak(7, &.{.{ .hz = 440, .sound = 100, .frames = 100 }});
    e.hush(7);
    e.render(&out);
    try std.testing.expectEqual(@as(f32, 0), out[50 * 2]);

    e.removeOwner(7);
    try std.testing.expectEqual(@as(usize, 0), e.speakers.items.len);
}

test "speaker queue drops notes when full" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    const notes: [speaker_queue + 10]Note = @splat(.{ .hz = 0, .sound = 0, .frames = 1 });
    try e.speak(1, &notes);
    try std.testing.expectEqual(@as(usize, speaker_queue), e.speakers.items[0].len);
}

test "owners are isolated" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    try e.load(1, 5, .effects, try testPcm(alloc, 100, 0.1), 0, true);
    try e.load(2, 5, .effects, try testPcm(alloc, 100, 0.1), 0, true);
    try std.testing.expect(e.remove(1, 5));
    try std.testing.expect(e.info(2, 5) != null);
    e.removeOwner(2);
    try std.testing.expect(e.info(2, 5) == null);
}

test "stream stops at end and loops" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    try e.load(1, 1, .effects, try testPcm(alloc, 300, 0.5), 1, true);
    var out: [1000]f32 = undefined; // 500 frames
    e.render(&out);
    try std.testing.expectEqual(PlayState.playing, e.info(1, 1).?.state);
    try std.testing.expectEqual(@as(u32, 0), e.info(1, 1).?.loops);
    e.render(&out);
    try std.testing.expectEqual(PlayState.stopped, e.info(1, 1).?.state);

    // Play after the end restarts from zero.
    try e.control(1, 1, .{ .state = 1 });
    e.render(&out);
    try std.testing.expect(out[400] != 0); // frame 200, past the declick ramp
}

test "fade out then stop rewinds" {
    const alloc = std.testing.allocator;
    var e: Engine = .init(alloc);
    defer e.deinit();

    try e.load(1, 1, .music, try testPcm(alloc, 48000, 0.5), forever, true);
    var out: [960]f32 = undefined;
    e.render(&out);
    try e.control(1, 1, .{ .state = 3, .fade_ms = 5 });
    e.render(&out);
    try std.testing.expectEqual(PlayState.stopped, e.info(1, 1).?.state);
    try std.testing.expectEqual(@as(u32, 0), e.info(1, 1).?.position_ms);
    try std.testing.expectError(error.NotFound, e.control(1, 9, .{ .state = 1 }));
}
