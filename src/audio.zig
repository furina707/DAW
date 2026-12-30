//! Pure-Zig audio decoding & encoding.
//! - WAV: own RIFF parser/writer (PCM 8/16/24/32-bit, float32).
//! - FLAC / MP3 / M4A / AAC / WMA: Windows Media Foundation SourceReader via pure Zig COM.
//! Zero C files, zero libc.
const std = @import("std");
const project_io = @import("project_io.zig");
const vorbis = @import("vorbis.zig");

pub const AudioData = struct {
    alloc: std.mem.Allocator,
    samples: []f32, // interleaved f32, native sample rate & channels
    frames: usize,
    sample_rate: u32,
    channels: u32,
    duration: f64,

    pub fn deinit(self: *AudioData) void {
        self.alloc.free(self.samples);
    }
};

pub fn isWavBytes(data: []const u8) bool {
    return data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WAVE");
}

fn rd16(d: []const u8, off: usize) u16 {
    if (off + 2 > d.len) return 0;
    return std.mem.readInt(u16, d[off..][0..2], .little);
}
fn rd32(d: []const u8, off: usize) u32 {
    if (off + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[off..][0..4], .little);
}

pub fn decodeWav(alloc: std.mem.Allocator, bytes: []const u8) !AudioData {
    if (!isWavBytes(bytes)) return error.InvalidWav;
    var pos: usize = 12;
    var fmt_found = false;
    var format_tag: u16 = 1;
    var channels: u16 = 2;
    var sample_rate: u32 = 48000;
    var bits: u16 = 16;
    var data_off: usize = 0;
    var data_len: usize = 0;

    while (pos + 8 <= bytes.len) {
        const id = bytes[pos .. pos + 4];
        const size: usize = rd32(bytes, pos + 4);
        const body = pos + 8;
        if (body + size > bytes.len) break;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (size < 16) return error.InvalidWav;
            format_tag = rd16(bytes, body);
            channels = rd16(bytes, body + 2);
            sample_rate = rd32(bytes, body + 4);
            bits = rd16(bytes, body + 14);
            if (format_tag == 0xFFFE and size >= 40) format_tag = rd16(bytes, body + 24);
            fmt_found = true;
        } else if (std.mem.eql(u8, id, "data")) {
            data_off = body;
            data_len = size;
        }
        pos = body + size + (size & 1);
    }
    if (!fmt_found or data_off == 0 or channels == 0 or sample_rate == 0 or bits == 0 or bits % 8 != 0) return error.InvalidWav;
    // Only PCM (1) and IEEE float (3) are decoded below; reject ADPCM / compressed tags.
    if (format_tag != 1 and format_tag != 3) return error.UnsupportedWavFormat;
    if (bits != 8 and bits != 16 and bits != 24 and bits != 32) return error.UnsupportedWavFormat;
    if (format_tag == 3 and bits != 32) return error.UnsupportedWavFormat;

    const bps = bits / 8;
    const frame_bytes = bps * channels;
    const frames = data_len / frame_bytes;
    const out = try alloc.alloc(f32, frames * channels);
    errdefer alloc.free(out);
    const src = bytes[data_off..][0 .. frames * frame_bytes];

    for (out, 0..) |*o, i| {
        const p = i * bps;
        if (format_tag == 3 and bits == 32) {
            o.* = @bitCast(rd32(src, p));
        } else if (bits == 8) {
            o.* = (@as(f32, @floatFromInt(src[p])) - 128.0) / 128.0;
        } else if (bits == 16) {
            o.* = @as(f32, @floatFromInt(@as(i16, @bitCast(rd16(src, p))))) / 32768.0;
        } else if (bits == 24) {
            const v = (@as(i32, src[p]) | (@as(i32, src[p + 1]) << 8) | (@as(i32, src[p + 2]) << 16));
            o.* = @as(f32, @floatFromInt((v << 8) >> 8)) / 8388608.0;
        } else if (bits == 32) {
            o.* = @as(f32, @floatFromInt(@as(i32, @bitCast(rd32(src, p))))) / 2147483648.0;
        } else {
            o.* = 0;
        }
    }
    return .{
        .alloc = alloc,
        .samples = out,
        .frames = frames,
        .sample_rate = sample_rate,
        .channels = channels,
        .duration = @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(sample_rate)),
    };
}

/// Write 16-bit PCM stereo WAV to `path`.
pub fn writeWavPcm16(alloc: std.mem.Allocator, path: []const u8, interleaved: []const f32, sample_rate: u32, channels: u32) !void {
    if (channels == 0 or sample_rate == 0) return error.InvalidFormat;
    const frames = interleaved.len / channels;
    const data_bytes: u32 = @intCast(frames * channels * 2);
    var buf = try alloc.alloc(u8, 44 + data_bytes);
    defer alloc.free(buf);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + data_bytes, .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], @intCast(channels), .little);
    std.mem.writeInt(u32, buf[24..28], sample_rate, .little);
    std.mem.writeInt(u32, buf[28..32], sample_rate * channels * 2, .little);
    std.mem.writeInt(u16, buf[32..34], @intCast(channels * 2), .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_bytes, .little);

    for (interleaved[0 .. frames * channels], 0..) |v, i| {
        const s: i16 = @intFromFloat(std.math.clamp(v, -1, 1) * 32767.0);
        std.mem.writeInt(i16, buf[44 + i * 2 ..][0..2], s, .little);
    }
    try project_io.writeFileBytes(alloc, path, buf);
}

// ==================== Windows Media Foundation (pure Zig COM) ====================

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };

fn guid(a: u32, b: u16, c: u16, d: [8]u8) GUID {
    return .{ .d1 = a, .d2 = b, .d3 = c, .d4 = d };
}

extern "ole32" fn CoInitializeEx(pvReserved: ?*anyopaque, dwCoInit: u32) i32;
extern "ole32" fn CoUninitialize() void;
extern "mfplat" fn MFStartup(version: u32, flags: u32) i32;
extern "mfplat" fn MFCreateMediaType(out: *?*anyopaque) i32;
extern "mfreadwrite" fn MFCreateSourceReaderFromURL(url: [*:0]const u16, attrs: ?*anyopaque, out: *?*anyopaque) i32;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) ?*anyopaque;

const MT_MAJOR_TYPE = guid(0x48eba18e, 0xf8c9, 0x4687, .{ 0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f });
const MT_SUBTYPE = guid(0xf7e34c9a, 0x42e8, 0x4714, .{ 0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5 });
const MFMediaType_Audio = guid(0x73647561, 0x0000, 0x0010, .{ 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 });
const MFAudioFormat_Float = guid(0x00000003, 0x0000, 0x0010, .{ 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 });
const MFAudioFormat_PCM = guid(0x00000001, 0x0000, 0x0010, .{ 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 });
const MT_SAMPLES_PER_SECOND = guid(0x5faeeae7, 0x0290, 0x4c31, .{ 0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba });
const MT_NUM_CHANNELS = guid(0x37e48bf5, 0x645e, 0x4c5b, .{ 0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a });
const MF_PD_DURATION = guid(0x6c990d33, 0xbb8e, 0x477a, .{ 0x85, 0x98, 0x0d, 0x5d, 0x96, 0xfc, 0xd8, 0x8a });

var mf_ready = false;

pub fn comInit() void {
    _ = CoInitializeEx(null, 0x2); // COINIT_APARTMENTTHREADED
}

fn ensureMf() bool {
    if (mf_ready) return true;
    comInit();
    const w_mfplat = std.unicode.utf8ToUtf16LeStringLiteral("mfplat.dll");
    const w_mfread = std.unicode.utf8ToUtf16LeStringLiteral("mfreadwrite.dll");
    if (LoadLibraryW(w_mfplat) == null) return false;
    if (LoadLibraryW(w_mfread) == null) return false;
    if (MFStartup((2 << 16) | 0x70, 1) < 0) return false;
    mf_ready = true;
    return true;
}

fn release(obj: *anyopaque) void {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const f: *const fn (*anyopaque) callconv(.winapi) u32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) u32, vtbl.*[2]);
    _ = f(obj);
}

fn fnPtr(comptime T: type, addr: usize) T {
    return @ptrFromInt(addr);
}

fn callV3(obj: *anyopaque, slot: usize, a1: anytype, a2: anytype, a3: anytype) i32 {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const f: *const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3)) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3)) callconv(.winapi) i32, vtbl.*[slot]);
    return f(obj, a1, a2, a3);
}

fn callV3p(obj: *anyopaque, slot: usize, a1: anytype, a2: anytype, a3: anytype) i32 {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const f: *const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3)) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3)) callconv(.winapi) i32, vtbl.*[slot]);
    return f(obj, a1, a2, a3);
}

fn callV6(obj: *anyopaque, slot: usize, a1: anytype, a2: anytype, a3: anytype, a4: anytype, a5: anytype, a6: anytype) i32 {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const f: *const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3), @TypeOf(a4), @TypeOf(a5), @TypeOf(a6)) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3), @TypeOf(a4), @TypeOf(a5), @TypeOf(a6)) callconv(.winapi) i32, vtbl.*[slot]);
    return f(obj, a1, a2, a3, a4, a5, a6);
}

fn setPartialType(reader: *anyopaque, subtype: *const GUID) bool {
    var mt: ?*anyopaque = null;
    if (MFCreateMediaType(&mt) < 0 or mt == null) return false;
    const m = mt.?;
    defer release(m);
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(m));
    const set_guid: *const fn (*anyopaque, *const GUID, *const GUID) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *const GUID, *const GUID) callconv(.winapi) i32, vtbl.*[24]);
    _ = set_guid(m, &MT_MAJOR_TYPE, &MFMediaType_Audio);
    _ = set_guid(m, &MT_SUBTYPE, subtype);
    // IMFSourceReader::SetCurrentMediaType is slot 7
    return callV3p(reader, 7, @as(u32, 0xFFFFFFFD), @as(?*const GUID, null), m) >= 0;
}

fn getMfUint32(obj: *anyopaque, key: *const GUID) u32 {
    var v: u32 = 0;
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const get_u32: *const fn (*anyopaque, *const GUID, *u32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *const GUID, *u32) callconv(.winapi) i32, vtbl.*[7]);
    _ = get_u32(obj, key, &v);
    return v;
}

pub fn decodeMfFile(alloc: std.mem.Allocator, path: []const u8) !AudioData {
    if (!ensureMf()) return error.MfUnavailable;
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wp);
    var reader_opt: ?*anyopaque = null;
    if (MFCreateSourceReaderFromURL(wp.ptr, null, &reader_opt) < 0 or reader_opt == null) return error.MfOpenFailed;
    const reader = reader_opt.?;
    defer release(reader);

    // SetStreamSelection: slot 4, (reader, streamIndex, selected BOOL)
    {
        const vtbl_u: *const [*]const usize = @ptrCast(@alignCast(reader));
        const set_sel: *const fn (*anyopaque, u32, i32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, i32) callconv(.winapi) i32, vtbl_u.*[4]);
        _ = set_sel(reader, 0xFFFFFFFE, 0); // MF_SOURCE_READER_ALL_STREAMS
        _ = set_sel(reader, 0xFFFFFFFD, 1); // MF_SOURCE_READER_FIRST_AUDIO_STREAM
    }

    var pcm16 = false;
    if (!setPartialType(reader, &MFAudioFormat_Float)) {
        if (!setPartialType(reader, &MFAudioFormat_PCM)) return error.MfFormatUnsupported;
        pcm16 = true;
    }

    var sample_rate: u32 = 0;
    var channels: u32 = 2;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(reader));
        const get_mt: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) i32, vtbl.*[6]);
        var mt: ?*anyopaque = null;
        if (get_mt(reader, 0xFFFFFFFD, &mt) >= 0 and mt != null) {
            sample_rate = getMfUint32(mt.?, &MT_SAMPLES_PER_SECOND);
            channels = getMfUint32(mt.?, &MT_NUM_CHANNELS);
            release(mt.?);
        }
    }
    if (sample_rate == 0) sample_rate = 48000;
    if (channels == 0) channels = 2;

    var all = std.ArrayListUnmanaged(f32).empty;
    errdefer all.deinit(alloc);
    var guard: usize = 0;
    while (guard < 500_000) : (guard += 1) {
        var flags: u32 = 0;
        var sample: ?*anyopaque = null;
        const hr = callV6(reader, 9, @as(u32, 0xFFFFFFFD), @as(u32, 0), @as(?*u32, null), &flags, @as(?*u64, null), &sample);
        if (hr < 0) break;
        if ((flags & 0x2) != 0 or sample == null) {
            if (sample) |s| release(s);
            break;
        }
        const s = sample.?;
        var buffer: ?*anyopaque = null;
        const vtbl_s: *const [*]const usize = @ptrCast(@alignCast(s));
        const to_contig: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) i32, vtbl_s.*[41]);
        if (to_contig(s, &buffer) >= 0 and buffer != null) {
            const b = buffer.?;
            var data_ptr: [*]u8 = undefined;
            var max_len: u32 = 0;
            var cur_len: u32 = 0;
            const vtbl_b: *const [*]const usize = @ptrCast(@alignCast(b));
            const lock_fn: *const fn (*anyopaque, *[*]u8, *u32, *u32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *[*]u8, *u32, *u32) callconv(.winapi) i32, vtbl_b.*[3]);
            const unlock_fn: *const fn (*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) i32, vtbl_b.*[4]);
            if (lock_fn(b, &data_ptr, &max_len, &cur_len) >= 0) {
                if (pcm16) {
                    const n = cur_len / 2;
                    for (0..n) |i| {
                        const v = std.mem.readInt(i16, data_ptr[i * 2 ..][0..2], .little);
                        all.append(alloc, @as(f32, @floatFromInt(v)) / 32768.0) catch {};
                    }
                } else {
                    const n = cur_len / 4;
                    const src: [*]const f32 = @ptrCast(@alignCast(data_ptr));
                    all.appendSlice(alloc, src[0..n]) catch {};
                }
                _ = unlock_fn(b);
            }
            release(b);
        }
        release(s);
    }

    const owned = try all.toOwnedSlice(alloc);
    const frames = owned.len / channels;
    return .{
        .alloc = alloc,
        .samples = owned,
        .frames = frames,
        .sample_rate = sample_rate,
        .channels = channels,
        .duration = @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(sample_rate)),
    };
}

pub fn isOggBytes(data: []const u8) bool {
    return data.len >= 4 and std.mem.eql(u8, data[0..4], "OggS");
}

pub fn decodeOgg(alloc: std.mem.Allocator, bytes: []const u8) !AudioData {
    const dec = try vorbis.decode(alloc, bytes);
    const frames = dec.samples.len / dec.channels;
    return .{
        .alloc = alloc,
        .samples = dec.samples,
        .frames = frames,
        .sample_rate = dec.sample_rate,
        .channels = dec.channels,
        .duration = @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(dec.sample_rate)),
    };
}

pub fn decodeFile(alloc: std.mem.Allocator, path: []const u8) !AudioData {
    const bytes = try project_io.readFileBytes(alloc, path);
    defer alloc.free(bytes);
    if (isWavBytes(bytes)) return decodeWav(alloc, bytes);
    if (isOggBytes(bytes)) {
        return decodeOgg(alloc, bytes) catch |err| {
            std.debug.print("纯 Zig OGG 解码失败 ({s})，尝试 Media Foundation...\n", .{@errorName(err)});
            return decodeMfFile(alloc, path);
        };
    }
    return decodeMfFile(alloc, path);
}

pub fn computePeaks(alloc: std.mem.Allocator, d: *const AudioData, buckets: usize) ![]f32 {
    const peaks = try alloc.alloc(f32, buckets);
    @memset(peaks, 0);
    if (d.frames == 0 or buckets == 0) return peaks;
    const ch: usize = d.channels;
    for (0..buckets) |b| {
        const start_f = b * d.frames / buckets;
        const end_f = @min(@max(start_f + 1, (b + 1) * d.frames / buckets), d.frames);
        var peak: f32 = 0;
        var f = start_f;
        while (f < end_f) : (f += 1) {
            for (0..ch) |c| {
                const v = @abs(d.samples[f * ch + c]);
                if (v > peak) peak = v;
            }
        }
        peaks[b] = peak;
    }
    return peaks;
}

pub fn resampleToStereo48k(alloc: std.mem.Allocator, d: *const AudioData) !struct { samples: []f32, frames: usize, sample_rate: u32 } {
    if (d.sample_rate == 0 or d.channels == 0 or d.frames == 0) return error.InvalidAudioData;
    const out_rate: u32 = 48000;
    const ratio = @as(f64, @floatFromInt(d.sample_rate)) / @as(f64, @floatFromInt(out_rate));
    const out_frames: usize = @intFromFloat(@as(f64, @floatFromInt(d.frames)) / ratio);
    const out = try alloc.alloc(f32, out_frames * 2);
    const ch: usize = d.channels;
    // Anti-aliasing low-pass (2-pole Butterworth) before linear interpolation when downsampling.
    const downsampling = d.sample_rate > out_rate;
    const fc: f64 = if (downsampling) 0.45 / ratio else 0.5;
    const w0 = 2.0 * std.math.pi * fc;
    const cosw = @cos(w0);
    const alpha = @sin(w0) / (2.0 * 0.7071067811865476);
    const a0 = 1.0 + alpha;
    const b0: f64 = if (downsampling) ((1.0 - cosw) * 0.5) / a0 else 1.0;
    const b1: f64 = if (downsampling) (1.0 - cosw) / a0 else 0.0;
    const b2: f64 = if (downsampling) b0 else 0.0;
    const a1: f64 = if (downsampling) (-2.0 * cosw) / a0 else 0.0;
    const a2: f64 = if (downsampling) (1.0 - alpha) / a0 else 0.0;

    const Biquad = struct {
        b0: f64, b1: f64, b2: f64, a1: f64, a2: f64,
        x1: [2]f64 = .{ 0, 0 },
        x2: [2]f64 = .{ 0, 0 },
        y1: [2]f64 = .{ 0, 0 },
        y2: [2]f64 = .{ 0, 0 },

        fn step(self: *@This(), src: []const f32, channels: usize, idx: usize) [2]f64 {
            var res: [2]f64 = undefined;
            for (0..2) |c| {
                const sc = if (channels == 1) 0 else c;
                const x0 = @as(f64, src[idx * channels + sc]);
                const y0 = self.b0 * x0 + self.b1 * self.x1[c] + self.b2 * self.x2[c] - self.a1 * self.y1[c] - self.a2 * self.y2[c];
                self.x2[c] = self.x1[c];
                self.x1[c] = x0;
                self.y2[c] = self.y1[c];
                self.y1[c] = y0;
                res[c] = y0;
            }
            return res;
        }
    };
    var bq = Biquad{ .b0 = b0, .b1 = b1, .b2 = b2, .a1 = a1, .a2 = a2 };
    var filt_at: usize = 0;
    var filt_val = bq.step(d.samples, ch, 0);
    var cached_idx: usize = std.math.maxInt(usize);
    var v_idx: [2]f64 = filt_val;
    var v_next: [2]f64 = filt_val;

    for (0..out_frames) |i| {
        const pos = @as(f64, @floatFromInt(i)) * ratio;
        const idx: usize = @min(d.frames - 1, @as(usize, @intFromFloat(@floor(pos))));
        const nxt: usize = @min(d.frames - 1, idx + 1);
        const frac: f32 = @floatCast(pos - @floor(pos));
        if (idx != cached_idx) {
            // Advance the source-rate filter to idx, then one more sample to nxt.
            while (filt_at < idx) : (filt_at += 1) {
                filt_val = bq.step(d.samples, ch, filt_at + 1);
            }
            v_idx = filt_val;
            if (nxt > idx) {
                v_next = bq.step(d.samples, ch, idx + 1);
                filt_at = nxt;
                filt_val = v_next;
            } else {
                v_next = v_idx;
            }
            cached_idx = idx;
        }
        out[i * 2] = @floatCast(v_idx[0] * (1.0 - @as(f64, frac)) + v_next[0] * @as(f64, frac));
        out[i * 2 + 1] = if (ch == 1)
            out[i * 2]
        else
            @floatCast(v_idx[1] * (1.0 - @as(f64, frac)) + v_next[1] * @as(f64, frac));
    }
    return .{ .samples = out, .frames = out_frames, .sample_rate = out_rate };
}

test "decodeWav rejects compressed format tags" {
    var wav: [44]u8 = undefined;
    @memset(&wav, 0);
    @memcpy(wav[0..4], "RIFF");
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 2, .little); // ADPCM
    std.mem.writeInt(u16, wav[22..24], 2, .little);
    std.mem.writeInt(u32, wav[24..28], 44100, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    try std.testing.expectError(error.UnsupportedWavFormat, decodeWav(std.testing.allocator, &wav));
}

test "resampleToStereo48k handles downsampling with finite output" {
    const alloc = std.testing.allocator;
    const frames: usize = 9600; // 0.1s at 96kHz
    var src = try alloc.alloc(f32, frames * 2);
    defer alloc.free(src);
    for (0..frames) |i| {
        const v: f32 = @floatCast(@sin(@as(f64, @floatFromInt(i)) * 2.0 * std.math.pi / 96.0));
        src[i * 2] = v;
        src[i * 2 + 1] = v;
    }
    const d = AudioData{
        .alloc = alloc,
        .samples = src,
        .frames = frames,
        .sample_rate = 96000,
        .channels = 2,
        .duration = 0.1,
    };
    const r = try resampleToStereo48k(alloc, &d);
    defer alloc.free(r.samples);
    try std.testing.expectEqual(@as(usize, 4800), r.frames);
    for (r.samples) |v| try std.testing.expect(std.math.isFinite(v));
    // Peak must not be amplified (regression: b2 was 1.0 for upsampling, doubling amplitude)
    var peak: f32 = 0;
    for (r.samples) |v| peak = @max(peak, @abs(v));
    try std.testing.expect(peak < 1.05);
}

test "resample preserves constant amplitude for upsampling and downsampling" {
    const alloc = std.testing.allocator;
    for ([_]u32{ 44100, 96000 }) |rate| {
        const frames: usize = @intFromFloat(@as(f64, @floatFromInt(rate)) * 0.1);
        const src = try alloc.alloc(f32, frames * 2);
        defer alloc.free(src);
        for (src) |*s| s.* = 0.5;
        const d = AudioData{ .alloc = alloc, .samples = src, .frames = frames, .sample_rate = rate, .channels = 2, .duration = 0.1 };
        const r = try resampleToStereo48k(alloc, &d);
        defer alloc.free(r.samples);
        // Skip initial low-pass filter transient (first 20% of output)
        for (r.samples[r.samples.len / 5 ..]) |v| try std.testing.expectApproxEqAbs(@as(f32, 0.5), v, 0.03);
    }
}
