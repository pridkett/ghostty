//! A terminal's TAP state: uploads in progress and its owner id in the
//! shared engine. One session belongs to one stream handler and is only
//! used from that terminal's termio thread.
const Session = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const tap = @import("main.zig");
const command = @import("command.zig");
const Engine = @import("Engine.zig");
const mml = @import("mml.zig");
pub const MusicFilter = @import("ansi_music.zig");

const log = std.log.scoped(.tap);

/// The capability reply to `a=q`. `x` lists extensions; clients ignore
/// unknown keys, so it is safe for plain TAP clients.
pub const capabilities = "V=1,r=44100|48000,c=1|2,s=raw/s16le|ogg/opus,x=rg-mix-1";

/// The largest encoded stream a terminal accepts.
pub const max_stream_bytes = 4 * 1024 * 1024;

const Upload = struct {
    format: tap.Format,
    rate: u32,
    channels: u32,
    bus: Engine.Bus,
    autoplay: bool,
    loops: u32,
    data: std.ArrayList(u8) = .empty,
};

const Code = enum { OK, EINVAL, ENOENT, EUNSUPPORTED, ENOSPC, EIO };

const Result = struct {
    code: Code = .OK,
    detail: []const u8 = "",
    caps: bool = false,
    info: ?Engine.Info = null,
    uploading: bool = false,
};

alloc: Allocator,
enabled: bool = false,
volume: f32 = 1,
owner: u32 = 0,
uploads: std.AutoHashMapUnmanaged(u32, Upload) = .empty,

/// ANSI music (`ansi-music`). Independent of TAP, but played by the same
/// engine at the same volume.
music: bool = false,
music_state: mml.State = .{},
/// Termio runs program output through this while `music` is on.
music_filter: MusicFilter = .{},
notes: std.ArrayList(mml.Note) = .empty,

pub fn init(alloc: Allocator) Session {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *Session) void {
    self.reset();
    self.uploads.deinit(self.alloc);
    self.notes.deinit(self.alloc);
}

/// Apply the `audio-protocol` options. Disabling stops this terminal's
/// sound at once.
pub fn configure(self: *Session, enabled: bool, volume: f64) void {
    const on = enabled and tap.supported;
    if (self.enabled and !on) self.reset();
    self.enabled = on;
    self.volume = @floatCast(std.math.clamp(volume, 0, 1));
    if (tap.runningEngine()) |e| e.setMaster(self.volume);
}

/// Apply the `ansi-music` option. Disabling stops this terminal's music at
/// once and forgets its tempo, octave and note length.
pub fn configureMusic(self: *Session, enabled: bool) void {
    const on = enabled and tap.supported;
    if (self.music and !on) {
        if (tap.runningEngine()) |e| e.hush(self.owner);
        self.music_filter.reset();
        self.music_state = .{};
    }
    self.music = on;
}

/// Play a SyncTERM ANSI music string, after any music still playing.
pub fn playMusic(self: *Session, text: []const u8) void {
    if (!self.music) return;
    self.notes.clearRetainingCapacity();
    mml.parse(self.alloc, &self.music_state, text, &self.notes) catch return;
    self.speak();
}

/// Play a DECPS request: `duration` 32nds of a second for each note, note
/// 1 being C5 and 0 a rest, at a volume from 0 (silent) to 7.
pub fn playTone(self: *Session, tone: MusicFilter.Tone) void {
    if (!self.music) return;
    const frames = @as(u32, @min(tone.duration, 255)) * (Engine.sample_rate / 32);
    if (frames == 0) return;
    const amplitude = @as(f32, @floatFromInt(@min(tone.volume, 7))) / 7;

    self.notes.clearRetainingCapacity();
    for (tone.notes) |n| {
        const hz: f32 = if (n == 0 or n > 25 or amplitude == 0) 0 else mml.noteHz(@intCast(48 + n - 1));
        self.notes.append(self.alloc, .{
            .hz = hz,
            .sound = if (hz == 0) 0 else frames,
            .frames = frames,
            .amplitude = amplitude,
        }) catch return;
    }
    self.speak();
}

fn speak(self: *Session) void {
    if (self.notes.items.len == 0) return;
    if (self.owner == 0) self.owner = tap.newOwner();
    const engine = tap.sharedEngine() orelse return;
    engine.setMaster(self.volume);
    engine.speak(self.owner, self.notes.items) catch {};
}

/// Stop every stream and drop every upload of this terminal.
pub fn reset(self: *Session) void {
    var it = self.uploads.valueIterator();
    while (it.next()) |u| u.data.deinit(self.alloc);
    self.uploads.clearRetainingCapacity();
    if (self.owner != 0) {
        if (tap.runningEngine()) |e| e.removeOwner(self.owner);
    }
}

/// Handle one TAP APC body (the bytes after `A`) and write any reply to
/// `out`. A disabled session ignores everything, as a terminal without TAP
/// would, so that the DA1 sentinel probe reports no support.
pub fn handle(self: *Session, body: []const u8, out: *std.Io.Writer) void {
    if (!self.enabled) return;
    if (self.owner == 0) self.owner = tap.newOwner();

    const cmd = command.parse(body) catch {
        log.debug("invalid TAP command", .{});
        return;
    };

    const result = switch (cmd.action) {
        .transmit => self.transmit(cmd),
        .play => self.play(cmd),
        .delete => self.delete(cmd),
        .query => self.query(cmd),
    };

    if (cmd.quiet == 2 or (cmd.quiet == 1 and result.code == .OK)) return;
    reply(out, cmd, result) catch {};
}

fn transmit(self: *Session, cmd: command.Command) Result {
    if (cmd.medium != 'd') return .{ .code = .EIO, .detail = "only inline transmission is supported" };
    if (cmd.id == 0) return .{ .code = .EINVAL, .detail = "missing stream id" };
    const more = cmd.more orelse return .{ .code = .EINVAL, .detail = "missing m" };

    const gop = self.uploads.getOrPut(self.alloc, cmd.id) catch
        return .{ .code = .ENOSPC };
    if (!gop.found_existing) {
        switch (newUpload(cmd)) {
            .upload => |u| gop.value_ptr.* = u,
            .rejected => |r| {
                self.uploads.removeByPtr(gop.key_ptr);
                return r;
            },
        }
    } else if (cmd.format != null or cmd.rate != null or cmd.channels != null) {
        return .{ .code = .EINVAL, .detail = "format keys on a continuation chunk" };
    }

    const upload = gop.value_ptr;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(cmd.payload) catch {
        _ = self.dropUpload(cmd.id);
        return .{ .code = .EINVAL, .detail = "bad base64" };
    };
    if (upload.data.items.len + size > max_stream_bytes) {
        _ = self.dropUpload(cmd.id);
        return .{ .code = .ENOSPC };
    }
    upload.data.ensureUnusedCapacity(self.alloc, size) catch {
        _ = self.dropUpload(cmd.id);
        return .{ .code = .ENOSPC };
    };
    const dest = upload.data.unusedCapacitySlice()[0..size];
    decoder.decode(dest, cmd.payload) catch {
        _ = self.dropUpload(cmd.id);
        return .{ .code = .EINVAL, .detail = "bad base64" };
    };
    upload.data.items.len += size;

    if (more) return .{};
    return self.complete(cmd.id);
}

const NewUpload = union(enum) { upload: Upload, rejected: Result };

fn newUpload(cmd: command.Command) NewUpload {
    const format_str = cmd.format orelse return .{ .rejected = .{ .code = .EINVAL, .detail = "missing s" } };
    const rate = cmd.rate orelse return .{ .rejected = .{ .code = .EINVAL, .detail = "missing r" } };
    const channels = cmd.channels orelse return .{ .rejected = .{ .code = .EINVAL, .detail = "missing c" } };

    const format: tap.Format = if (std.mem.eql(u8, format_str, "raw/s16le"))
        .s16le
    else if (std.mem.eql(u8, format_str, "ogg/opus"))
        .opus
    else
        return .{ .rejected = .{ .code = .EUNSUPPORTED, .detail = "format" } };
    if (rate != 44100 and rate != 48000) return .{ .rejected = .{ .code = .EUNSUPPORTED, .detail = "sample rate" } };
    if (channels != 1 and channels != 2) return .{ .rejected = .{ .code = .EUNSUPPORTED, .detail = "channels" } };

    return .{ .upload = .{
        .format = format,
        .rate = rate,
        .channels = channels,
        .bus = if (cmd.bus == 1) .music else .effects,
        .autoplay = cmd.autoplay orelse true,
        .loops = cmd.loops orelse 0,
    } };
}

fn complete(self: *Session, id: u32) Result {
    var kv = self.uploads.fetchRemove(id) orelse return .{ .code = .ENOENT };
    defer kv.value.data.deinit(self.alloc);
    const upload = kv.value;

    const engine = tap.sharedEngine() orelse return .{ .code = .EIO, .detail = "no audio output" };
    engine.setMaster(self.volume);
    const pcm = tap.decode(engine.alloc, upload.format, upload.rate, upload.channels, upload.data.items) catch |err| {
        log.warn("could not decode TAP stream {d}: {}", .{ id, err });
        return .{ .code = if (err == error.OutOfMemory) .ENOSPC else .EINVAL, .detail = "could not decode audio" };
    };
    engine.load(self.owner, id, upload.bus, pcm, upload.loops, upload.autoplay) catch
        return .{ .code = .ENOSPC };
    return .{};
}

fn play(self: *Session, cmd: command.Command) Result {
    if (cmd.id == 0) return .{ .code = .EINVAL, .detail = "missing stream id" };
    const engine = tap.runningEngine() orelse return .{ .code = .ENOENT };
    engine.control(self.owner, cmd.id, .{
        .state = cmd.state,
        .volume = cmd.volume,
        .loops = cmd.loops,
        .seek_ms = cmd.seek,
        .fade_ms = cmd.fade,
    }) catch |err| return switch (err) {
        error.NotFound => .{ .code = .ENOENT },
        error.InvalidSeek => .{ .code = .EINVAL, .detail = "seek target beyond received data" },
    };
    return .{};
}

fn delete(self: *Session, cmd: command.Command) Result {
    if (cmd.id == 0) {
        self.reset();
        return .{};
    }
    const had_upload = self.dropUpload(cmd.id);
    const had_stream = if (tap.runningEngine()) |e| e.remove(self.owner, cmd.id) else false;
    if (!had_upload and !had_stream) return .{ .code = .ENOENT };
    return .{};
}

fn query(self: *Session, cmd: command.Command) Result {
    if (cmd.id == 0) return .{ .caps = true };
    if (self.uploads.contains(cmd.id)) return .{ .uploading = true };
    const engine = tap.runningEngine() orelse return .{ .code = .ENOENT };
    const info = engine.info(self.owner, cmd.id) orelse return .{ .code = .ENOENT };
    return .{ .info = info };
}

fn dropUpload(self: *Session, id: u32) bool {
    var kv = self.uploads.fetchRemove(id) orelse return false;
    kv.value.data.deinit(self.alloc);
    return true;
}

fn reply(out: *std.Io.Writer, cmd: command.Command, r: Result) std.Io.Writer.Error!void {
    try out.print("\x1b_Aa={c}", .{@intFromEnum(cmd.action)});
    if (cmd.id != 0) try out.print(",i={d}", .{cmd.id});
    try out.writeByte(';');
    try out.writeAll(@tagName(r.code));
    if (r.detail.len > 0) try out.print(":{s}", .{r.detail});
    if (r.caps) try out.writeAll(";" ++ capabilities);
    if (r.uploading) try out.writeAll(";p=3,m=1");
    if (r.info) |i| try out.print(";p={d},v={d},k={d},K={d},m=0,L={d}", .{
        @intFromEnum(i.state), i.volume, i.position_ms, i.length_ms, i.loops,
    });
    try out.writeAll("\x1b\\");
}

test "disabled session stays silent" {
    var s: Session = .init(std.testing.allocator);
    defer s.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    s.handle("a=q", &w);
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
}

test "capability reply" {
    var s: Session = .init(std.testing.allocator);
    defer s.deinit();
    s.enabled = true;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    s.handle("a=q", &w);
    try std.testing.expectEqualStrings("\x1b_Aa=q;OK;" ++ capabilities ++ "\x1b\\", w.buffered());
}

test "upload errors and quiet replies" {
    var s: Session = .init(std.testing.allocator);
    defer s.deinit();
    s.enabled = true;
    var buf: [256]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    s.handle("a=t,i=4,s=raw/u8,r=48000,c=1,m=0;AAAA", &w);
    try std.testing.expectEqualStrings("\x1b_Aa=t,i=4;EUNSUPPORTED:format\x1b\\", w.buffered());

    w = .fixed(&buf);
    s.handle("a=t,i=4,s=raw/s16le,r=48000,c=1,m=1,q=1;AAAA", &w);
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
    try std.testing.expect(s.uploads.contains(4));

    w = .fixed(&buf);
    s.handle("a=t,i=4,r=44100,m=0;AAAA", &w);
    try std.testing.expectEqualStrings("\x1b_Aa=t,i=4;EINVAL:format keys on a continuation chunk\x1b\\", w.buffered());

    w = .fixed(&buf);
    s.handle("a=d,i=4", &w);
    try std.testing.expectEqualStrings("\x1b_Aa=d,i=4;OK\x1b\\", w.buffered());
    try std.testing.expect(!s.uploads.contains(4));
}
