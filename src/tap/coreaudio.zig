//! macOS audio for TAP: output through the default output audio unit and
//! decoding of encoded clips (Ogg Opus, among others) with ExtAudioFile.
//!
//! AudioToolbox is loaded at runtime with dlopen so that this feature adds
//! no link-time dependency to libghostty or the Xcode project.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Engine = @import("Engine.zig");

const log = std.log.scoped(.tap);

const OSStatus = i32;
const AudioComponent = *opaque {};
const AudioUnit = *opaque {};
const AudioFileID = *opaque {};
const ExtAudioFileRef = *opaque {};

const ComponentDescription = extern struct {
    type: u32,
    sub_type: u32,
    manufacturer: u32,
    flags: u32 = 0,
    flags_mask: u32 = 0,
};

const StreamDescription = extern struct {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32 = 0,

    /// Interleaved, packed f32 PCM.
    fn float(rate: f64, channels: u32) StreamDescription {
        return .{
            .sample_rate = rate,
            .format_id = fourcc("lpcm"),
            .format_flags = 1 | 8, // kAudioFormatFlagIsFloat | IsPacked
            .bytes_per_packet = 4 * channels,
            .frames_per_packet = 1,
            .bytes_per_frame = 4 * channels,
            .channels_per_frame = channels,
            .bits_per_channel = 32,
        };
    }
};

const Buffer = extern struct {
    channels: u32,
    size: u32,
    data: ?*anyopaque,
};

const BufferList = extern struct {
    count: u32,
    buffers: [1]Buffer,
};

const RenderProc = *const fn (
    ?*anyopaque,
    *u32,
    *const anyopaque,
    u32,
    u32,
    *BufferList,
) callconv(.c) OSStatus;

const RenderCallback = extern struct {
    proc: RenderProc,
    ref: ?*anyopaque,
};

const ReadProc = *const fn (?*anyopaque, i64, u32, ?*anyopaque, *u32) callconv(.c) OSStatus;
const SizeProc = *const fn (?*anyopaque) callconv(.c) i64;

const Api = struct {
    AudioComponentFindNext: *const fn (?AudioComponent, *const ComponentDescription) callconv(.c) ?AudioComponent,
    AudioComponentInstanceNew: *const fn (AudioComponent, *?AudioUnit) callconv(.c) OSStatus,
    AudioUnitSetProperty: *const fn (AudioUnit, u32, u32, u32, *const anyopaque, u32) callconv(.c) OSStatus,
    AudioUnitInitialize: *const fn (AudioUnit) callconv(.c) OSStatus,
    AudioOutputUnitStart: *const fn (AudioUnit) callconv(.c) OSStatus,
    AudioFileOpenWithCallbacks: *const fn (?*anyopaque, ReadProc, ?*const anyopaque, SizeProc, ?*const anyopaque, u32, *?AudioFileID) callconv(.c) OSStatus,
    AudioFileClose: *const fn (AudioFileID) callconv(.c) OSStatus,
    ExtAudioFileWrapAudioFileID: *const fn (AudioFileID, u8, *?ExtAudioFileRef) callconv(.c) OSStatus,
    ExtAudioFileGetProperty: *const fn (ExtAudioFileRef, u32, *u32, *anyopaque) callconv(.c) OSStatus,
    ExtAudioFileSetProperty: *const fn (ExtAudioFileRef, u32, u32, *const anyopaque) callconv(.c) OSStatus,
    ExtAudioFileRead: *const fn (ExtAudioFileRef, *u32, *BufferList) callconv(.c) OSStatus,
    ExtAudioFileDispose: *const fn (ExtAudioFileRef) callconv(.c) OSStatus,
};

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

const framework = "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox";

var api_lock: Engine.SpinLock = .{};
var api_state: enum { unloaded, loaded, failed } = .unloaded;
var api: Api = undefined;

fn load() ?*const Api {
    api_lock.lock();
    defer api_lock.unlock();
    switch (api_state) {
        .loaded => return &api,
        .failed => return null,
        .unloaded => {},
    }

    api_state = .failed;
    const handle = dlopen(framework, 1) orelse {
        log.warn("could not load AudioToolbox", .{});
        return null;
    };
    inline for (@typeInfo(Api).@"struct".fields) |field| {
        const sym = dlsym(handle, field.name) orelse {
            log.warn("AudioToolbox is missing {s}", .{field.name});
            return null;
        };
        @field(api, field.name) = @ptrCast(@alignCast(sym));
    }
    api_state = .loaded;
    return &api;
}

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

pub const Error = error{ Unavailable, AudioFailed, OutOfMemory };

/// The output unit. Once started it runs for the life of the process.
var output: ?AudioUnit = null;

/// Start the default output device, pulling audio from `engine`.
pub fn start(engine: *Engine) Error!void {
    if (output != null) return;
    const a = load() orelse return error.Unavailable;

    const desc: ComponentDescription = .{
        .type = fourcc("auou"),
        .sub_type = fourcc("def "),
        .manufacturer = fourcc("appl"),
    };
    const component = a.AudioComponentFindNext(null, &desc) orelse
        return error.AudioFailed;
    var unit: ?AudioUnit = null;
    try check(a.AudioComponentInstanceNew(component, &unit), "AudioComponentInstanceNew");
    const u = unit orelse return error.AudioFailed;

    const format: StreamDescription = .float(Engine.sample_rate, 2);
    try check(a.AudioUnitSetProperty(u, 8, 1, 0, &format, @sizeOf(StreamDescription)), "StreamFormat");

    const callback: RenderCallback = .{ .proc = &render, .ref = engine };
    try check(a.AudioUnitSetProperty(u, 23, 1, 0, &callback, @sizeOf(RenderCallback)), "SetRenderCallback");
    try check(a.AudioUnitInitialize(u), "AudioUnitInitialize");
    try check(a.AudioOutputUnitStart(u), "AudioOutputUnitStart");
    output = u;
}

fn render(
    ref: ?*anyopaque,
    flags: *u32,
    timestamp: *const anyopaque,
    bus: u32,
    frames: u32,
    data: *BufferList,
) callconv(.c) OSStatus {
    _ = flags;
    _ = timestamp;
    _ = bus;
    const engine: *Engine = @ptrCast(@alignCast(ref.?));
    const buf = data.buffers[0];
    const ptr: [*]f32 = @ptrCast(@alignCast(buf.data orelse return 0));
    const len = @min(@as(usize, frames) * 2, buf.size / @sizeOf(f32));
    engine.render(ptr[0..len]);
    return 0;
}

const Reader = struct {
    bytes: []const u8,

    fn read(ref: ?*anyopaque, pos: i64, count: u32, out: ?*anyopaque, actual: *u32) callconv(.c) OSStatus {
        const self: *Reader = @ptrCast(@alignCast(ref.?));
        if (pos < 0 or pos > self.bytes.len) {
            actual.* = 0;
            return -39; // eofErr
        }
        const start_pos: usize = @intCast(pos);
        const n = @min(count, self.bytes.len - start_pos);
        const dst: [*]u8 = @ptrCast(out.?);
        @memcpy(dst[0..n], self.bytes[start_pos..][0..n]);
        actual.* = @intCast(n);
        return 0;
    }

    fn size(ref: ?*anyopaque) callconv(.c) i64 {
        const self: *Reader = @ptrCast(@alignCast(ref.?));
        return @intCast(self.bytes.len);
    }
};

/// Decode an encoded audio file held in memory into interleaved stereo f32
/// at the engine's sample rate. `hint` is an AudioFile type such as "Oggf".
pub fn decode(alloc: Allocator, bytes: []const u8, comptime hint: *const [4]u8) Error![]f32 {
    const a = load() orelse return error.Unavailable;

    var reader: Reader = .{ .bytes = bytes };
    var file: ?AudioFileID = null;
    try check(a.AudioFileOpenWithCallbacks(&reader, &Reader.read, null, &Reader.size, null, fourcc(hint), &file), "AudioFileOpenWithCallbacks");
    defer _ = a.AudioFileClose(file.?);

    var ext: ?ExtAudioFileRef = null;
    try check(a.ExtAudioFileWrapAudioFileID(file.?, 0, &ext), "ExtAudioFileWrapAudioFileID");
    defer _ = a.ExtAudioFileDispose(ext.?);

    var file_format: StreamDescription = undefined;
    var size: u32 = @sizeOf(StreamDescription);
    try check(a.ExtAudioFileGetProperty(ext.?, fourcc("ffmt"), &size, &file_format), "FileDataFormat");
    const channels: u32 = if (file_format.channels_per_frame == 1) 1 else 2;

    const client: StreamDescription = .float(Engine.sample_rate, channels);
    try check(a.ExtAudioFileSetProperty(ext.?, fourcc("cfmt"), @sizeOf(StreamDescription), &client), "ClientDataFormat");

    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [4096 * 2]f32 = undefined;
    while (true) {
        var frames: u32 = @intCast(chunk.len / 2);
        var list: BufferList = .{ .count = 1, .buffers = .{.{
            .channels = channels,
            .size = frames * channels * @sizeOf(f32),
            .data = &chunk,
        }} };
        try check(a.ExtAudioFileRead(ext.?, &frames, &list), "ExtAudioFileRead");
        if (frames == 0) break;
        const samples = chunk[0 .. frames * channels];
        if (channels == 2) {
            try out.appendSlice(alloc, samples);
        } else {
            try out.ensureUnusedCapacity(alloc, samples.len * 2);
            for (samples) |v| out.appendSliceAssumeCapacity(&.{ v, v });
        }
    }
    return out.toOwnedSlice(alloc);
}

fn check(status: OSStatus, what: []const u8) Error!void {
    if (status == 0) return;
    log.warn("{s} failed: {d}", .{ what, status });
    return error.AudioFailed;
}
