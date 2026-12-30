//! DAW Mixer & Audio Engine: multi-track mixing with gain/mute/solo/fades/offset
//! plus WASAPI realtime playback and offline WAV rendering.
const std = @import("std");
const model = @import("model.zig");
const audio = @import("audio.zig");
const piano = @import("piano.zig");

pub const OUT_RATE: u32 = 48000;

extern "kernel32" fn AcquireSRWLockExclusive(lock: *usize) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(lock: *usize) callconv(.winapi) void;
extern "kernel32" fn AcquireSRWLockShared(lock: *usize) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockShared(lock: *usize) callconv(.winapi) void;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
fn acquireSrw(l: *usize) void {
    AcquireSRWLockExclusive(l);
}
fn releaseSrw(l: *usize) void {
    ReleaseSRWLockExclusive(l);
}
fn acquireSrwShared(l: *usize) void {
    AcquireSRWLockShared(l);
}
fn releaseSrwShared(l: *usize) void {
    ReleaseSRWLockShared(l);
}

pub const CachedAsset = struct {
    sample_rate: u32,
    duration: f64,
    frames: usize, // stereo 48k frames
    stereo: []f32, // pre-resampled stereo 48kHz interleaved
};

pub const AssetCache = struct {
    alloc: std.mem.Allocator,
    // Heap-allocate entries so returned *CachedAsset pointers survive map rehash
    map: std.StringHashMapUnmanaged(*CachedAsset) = .empty,
    /// Waveform peaks cache per asset id (for drawing without decoding again)
    peaks_map: std.StringHashMapUnmanaged([]f32) = .empty,
    srw_lock: usize = 0, // PSRWLOCK (pointer-sized aligned)
    piano_sp: ?*piano.ScorePlayer = null,
    live_piano: ?*piano.LiveSynth = null,

    pub fn init(alloc: std.mem.Allocator) AssetCache {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *AssetCache) void {
        acquireSrw(&self.srw_lock);
        defer releaseSrw(&self.srw_lock);
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.alloc.free(kv.value_ptr.*.stereo);
            self.alloc.destroy(kv.value_ptr.*);
            self.alloc.free(kv.key_ptr.*);
        }
        self.map.deinit(self.alloc);
        var pit = self.peaks_map.valueIterator();
        while (pit.next()) |p| self.alloc.free(p.*);
        var pkit = self.peaks_map.keyIterator();
        while (pkit.next()) |k| self.alloc.free(k.*);
        self.peaks_map.deinit(self.alloc);
        if (self.piano_sp) |sp| {
            sp.deinit();
            self.alloc.destroy(sp);
            self.piano_sp = null;
        }
    }

    pub fn getPianoScore(self: *AssetCache) *piano.ScorePlayer {
        if (self.piano_sp == null) {
            const sp = self.alloc.create(piano.ScorePlayer) catch @panic("OOM");
            sp.* = piano.ScorePlayer.init(self.alloc) catch @panic("OOM");
            self.piano_sp = sp;
        }
        return self.piano_sp.?;
    }

    pub fn setLivePiano(self: *AssetCache, lp: ?*piano.LiveSynth) void {
        self.live_piano = lp;
    }

    pub fn getPeaks(self: *AssetCache, asset_id: []const u8) ?[]const f32 {
        acquireSrwShared(&self.srw_lock);
        defer releaseSrwShared(&self.srw_lock);
        return self.peaks_map.get(asset_id);
    }

    pub fn setPeaks(self: *AssetCache, alloc: std.mem.Allocator, asset_id: []const u8, peaks: []const f32) void {
        acquireSrw(&self.srw_lock);
        defer releaseSrw(&self.srw_lock);
        // Keys must be owned by the cache: project arena is freed when switching projects.
        if (self.peaks_map.fetchRemove(asset_id)) |kv| {
            self.alloc.free(kv.key);
            self.alloc.free(kv.value);
        }
        const copy = alloc.dupe(f32, peaks) catch return;
        const key = self.alloc.dupe(u8, asset_id) catch {
            alloc.free(copy);
            return;
        };
        self.peaks_map.put(self.alloc, key, copy) catch {
            self.alloc.free(key);
            alloc.free(copy);
        };
    }

    /// Drop all cached waveform peaks (call when replacing the project).
    pub fn clearPeaks(self: *AssetCache) void {
        acquireSrw(&self.srw_lock);
        defer releaseSrw(&self.srw_lock);
        var it = self.peaks_map.iterator();
        while (it.next()) |kv| {
            self.alloc.free(kv.key_ptr.*);
            self.alloc.free(kv.value_ptr.*);
        }
        self.peaks_map.clearRetainingCapacity();
    }

    pub fn loadStereo48k(self: *AssetCache, path: []const u8) !*CachedAsset {
        acquireSrw(&self.srw_lock);
        defer releaseSrw(&self.srw_lock);
        if (self.map.get(path)) |existing| return existing;

        const key = self.alloc.dupe(u8, path) catch return error.OOM;
        const entry = self.alloc.create(CachedAsset) catch {
            self.alloc.free(key);
            return error.OOM;
        };
        entry.* = .{ .sample_rate = OUT_RATE, .duration = 0, .frames = 0, .stereo = &.{} };

        // Decode before inserting into the cache: a failed decode must not leave
        // an empty entry that permanently shadows the file on later attempts.
        var raw = audio.decodeFile(self.alloc, path) catch |e| {
            self.alloc.destroy(entry);
            self.alloc.free(key);
            return e;
        };
        defer raw.deinit();
        const rs = audio.resampleToStereo48k(self.alloc, &raw) catch |e| {
            self.alloc.destroy(entry);
            self.alloc.free(key);
            return e;
        };
        entry.* = .{
            .sample_rate = OUT_RATE,
            .duration = @as(f64, @floatFromInt(rs.frames)) / @as(f64, OUT_RATE),
            .frames = rs.frames,
            .stereo = rs.samples,
        };
        self.map.put(self.alloc, key, entry) catch {
            self.alloc.free(rs.samples);
            self.alloc.destroy(entry);
            self.alloc.free(key);
            return error.OOM;
        };
        return entry;
    }
};

/// Offline mixer: renders `frames` stereo 48kHz frames starting at `start_sec` into `out`.
pub fn renderBlock(project: *model.Project, cache: *AssetCache, start_sec: f64, frames: usize, out: []f32) void {
    @memset(out[0 .. frames * 2], 0);
    const spb = project.secondsPerBeat();
    const end_sec = start_sec + @as(f64, @floatFromInt(frames)) / @as(f64, OUT_RATE);

    // Mix synthesized piano tracks via continuous ScorePlayer (tails cross blocks seamlessly)
    var has_piano = false;
    for (project.tracks.items) |t| if (t.kind == .piano) {
        has_piano = true;
    };
    var any_solo = false;
    for (project.tracks.items) |t| if (t.solo) {
        any_solo = true;
    };

    if (has_piano or cache.piano_sp != null) {
        const sp = cache.getPianoScore();
        // Default every slot to silence: orphaned events/voices from deleted tracks
        // must never sound until the score is refreshed.
        for (0..piano.MAX_TRACK_SLOTS) |slot| sp.engine.track_gains[slot].store(0.0, .seq_cst);
        for (project.tracks.items, 0..) |t, ti| {
            if (ti >= piano.MAX_TRACK_SLOTS) break;
            if (t.kind != .piano) continue;
            const audible = !t.muted and (!any_solo or t.solo);
            const g: f32 = if (audible) std.math.clamp(t.volume, 0.0, 1.5) else 0.0;
            sp.engine.track_gains[ti].store(g, .seq_cst);
        }
        sp.renderBlockAbs(start_sec, out);
    }
    if (cache.live_piano) |lp| {
        lp.renderAdd(out);
    }

    for (project.tracks.items) |t| {
        if (t.muted or (any_solo and !t.solo)) continue;
        if (t.kind == .piano) continue; // piano rendered via ScorePlayer below
        for (t.clips.items) |cl| {
            const cs = cl.start * spb;
            const ce = cl.end() * spb;
            const os = @max(cs, start_sec);
            const oe = @min(ce, end_sec);
            if (oe <= os) continue;
            const asset = project.assets.get(cl.asset_id) orelse continue;
            const cached = cache.loadStereo48k(asset.path) catch continue;
            if (cached.frames == 0) continue;

            const file_start = cl.offset + (os - cs);
            if (file_start >= cached.duration) continue;

            const out_start_f: usize = @intFromFloat(@round((os - start_sec) * OUT_RATE));
            const avail_out = frames -| out_start_f;
            const wanted_f: usize = @intFromFloat(@round((oe - os) * OUT_RATE));
            const n = @min(avail_out, wanted_f);
            if (n == 0) continue;

            const pan = std.math.clamp(t.pan, -1, 1);
            const gain_l: f32 = @floatCast(cl.gain * t.volume * (if (pan > 0) 1.0 - pan else 1.0));
            const gain_r: f32 = @floatCast(cl.gain * t.volume * (if (pan < 0) 1.0 + pan else 1.0));
            const fi_sec = cl.fade_in * spb;
            const fo_sec = cl.fade_out * spb;

            for (0..n) |i| {
                const abs_t = os + @as(f64, @floatFromInt(i)) / @as(f64, OUT_RATE);
                const local_clip_t = abs_t - cs;
                const src_pos = cl.offset + local_clip_t;
                if (src_pos < 0 or src_pos >= cached.duration) continue;
                const src_f: usize = @intFromFloat(src_pos * OUT_RATE);
                if (src_f >= cached.frames) continue;
                var g: f32 = 1.0;
                if (fi_sec > 0 and local_clip_t < fi_sec) g *= @floatCast(local_clip_t / fi_sec);
                const tail = (ce - cs) - local_clip_t;
                if (fo_sec > 0 and tail < fo_sec) g *= @floatCast(@max(0, tail) / fo_sec);
                const idx = (out_start_f + i) * 2;
                out[idx] += cached.stereo[src_f * 2] * g * gain_l;
                out[idx + 1] += cached.stereo[src_f * 2 + 1] * g * gain_r;
            }
        }
    }
}

pub const RenderResult = struct {
    seconds: f64,
    frames: usize,
    peak: f32,
    rms: f32,
};

/// Shared soft limiter used by both offline export and realtime WASAPI output.
pub fn softLimit(v: f32) f32 {
    // Only catch true overs near full scale; normal levels pass through untouched
    // (an aggressive 0.85 threshold caused ~12% THD on loud reference audio).
    const av = @abs(v);
    if (av <= 0.98) return v;
    const ex = (av - 0.98) / 0.10;
    const soft: f32 = 0.98 + 0.015 * (ex / (1.0 + ex));
    return if (v < 0) -soft else soft;
}

pub const LoopSegment = struct { chunk: usize, next_sec: f64, wrapped: bool };

/// Split a render block at the loop boundary so wraps are sample-accurate.
pub fn nextLoopSegment(cur_t: f64, frames_left: usize, loop_start: f64, loop_end: f64) LoopSegment {
    const block_left = @as(f64, @floatFromInt(frames_left)) / @as(f64, OUT_RATE);
    const until_end = loop_end - cur_t;
    if (until_end < block_left) {
        const chunk = @max(1, @as(usize, @intFromFloat(@round(@max(0, until_end) * @as(f64, OUT_RATE)))));
        const next = cur_t + @as(f64, @floatFromInt(chunk)) / @as(f64, OUT_RATE);
        const wrapped = next >= loop_end - 1e-9;
        return .{ .chunk = chunk, .next_sec = if (wrapped) loop_start else next, .wrapped = wrapped };
    }
    return .{ .chunk = frames_left, .next_sec = cur_t + block_left, .wrapped = false };
}

pub fn renderToWav(alloc: std.mem.Allocator, project: *model.Project, cache: *AssetCache, path: []const u8) !RenderResult {
    const total_sec = project.lengthSeconds() + 1.8;
    if (total_sec <= 0.05) return error.EmptyProject;
    const sp = cache.getPianoScore();
    sp.buildFromProject(project) catch return error.OutOfMemory;
    sp.cursor_frame = 0;
    sp.valid_position = false;
    const total_frames: usize = @intFromFloat(total_sec * OUT_RATE);
    const stereo = try alloc.alloc(f32, total_frames * 2);
    defer alloc.free(stereo);

    var peak: f32 = 0;
    var sum_sq: f64 = 0;
    var written: usize = 0;
    const chunk: usize = 8192;
    while (written < total_frames) {
        const n = @min(chunk, total_frames - written);
        renderBlock(project, cache, @as(f64, @floatFromInt(written)) / OUT_RATE, n, stereo[written * 2 ..]);
        for (stereo[written * 2 .. (written + n) * 2]) |v| {
            if (@abs(v) > peak) peak = @abs(v);
            sum_sq += @as(f64, v) * v;
        }
        written += n;
    }
    try audio.writeWavPcm16(alloc, path, stereo, OUT_RATE, 2);
    // Clean block-level peak normalization instead of per-sample soft clipping (no harmonic distortion)
    if (peak > 0.98) {
        const scale: f32 = 0.98 / peak;
        for (stereo) |*v| v.* *= scale;
        peak = 0.98;
        sum_sq *= @as(f64, scale) * @as(f64, scale);
    }
    cache.piano_sp.?.engine.reset();
    const rms: f32 = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(total_frames * 2))));
    return .{ .seconds = @as(f64, @floatFromInt(total_frames)) / OUT_RATE, .frames = total_frames, .peak = peak, .rms = rms };
}

// ==================== WASAPI realtime playback ====================

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };
fn guid(a: u32, b: u16, c: u16, d: [8]u8) GUID {
    return .{ .d1 = a, .d2 = b, .d3 = c, .d4 = d };
}

const CLSID_MMDeviceEnumerator = guid(0xbcde0395, 0xe52f, 0x467c, .{ 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e });
const IID_IMMDeviceEnumerator = guid(0xa95664d2, 0x9614, 0x4f35, .{ 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6 });
const IID_IAudioClient = guid(0x1cb9ad4c, 0xdbfa, 0x4c32, .{ 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2 });
const IID_IAudioRenderClient = guid(0xf294acfc, 0x3146, 0x4483, .{ 0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2 });

const WAVEFORMATEX = extern struct {
    wFormatTag: u16,
    nChannels: u16,
    nSamplesPerSec: u32,
    nAvgBytesPerSec: u32,
    nBlockAlign: u16,
    wBitsPerSample: u16,
    cbSize: u16,
};

extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) i32;
extern "ole32" fn CoTaskMemFree(ptr: ?*anyopaque) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: i32, initial: i32, name: ?[*:0]const u16) ?*anyopaque;
extern "kernel32" fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn CreateThread(attrs: ?*anyopaque, stack: usize, start: *const fn (?*anyopaque) callconv(.winapi) u32, param: ?*anyopaque, flags: u32, tid: ?*u32) ?*anyopaque;
extern "kernel32" fn SetThreadPriority(thread: ?*anyopaque, priority: i32) i32;
extern "kernel32" fn WaitForSingleObjectEx(h: ?*anyopaque, ms: u32, alertable: i32) u32;

fn fnPtr(comptime T: type, addr: usize) T {
    return @ptrFromInt(addr);
}

fn comRelease(obj: *anyopaque) void {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    const f: *const fn (*anyopaque) callconv(.winapi) u32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) u32, vtbl.*[2]);
    _ = f(obj);
}

const AudioSession = struct {
    player: *Player,
};

pub const Player = struct {
    alloc: std.mem.Allocator,
    project: ?*model.Project = null,
    cache: ?*AssetCache = null,
    thread_handle: ?*anyopaque = null,
    stop_flag: std.atomic.Value(bool) = .init(false),
    playing: std.atomic.Value(bool) = .init(false),
    // Track position in frames (integer ms truncates fractional buffer times -> clock drift)
    pos_frames: std.atomic.Value(i64) = .init(0),
    start_sec: f64 = 0,
    loop_enabled: std.atomic.Value(bool) = .init(false),
    loop_start_sec: f64 = 0,
    loop_end_sec: f64 = 0,
    // Master output gain with smooth ramp (avoids clicks on transport / listen-mode changes)
    master_gain: std.atomic.Value(f32) = .init(0),
    master_current: f32 = 0,
    limiter_gain: f32 = 1.0,
    // SRWLOCK protects project/cache pointers while the audio thread reads them
    state_lock: usize = 0,
    allow_engine: bool = true,

    pub fn init(alloc: std.mem.Allocator) Player {
        return .{ .alloc = alloc };
    }

    pub fn isPlaying(self: *Player) bool {
        return self.playing.load(.seq_cst);
    }

    pub fn positionSec(self: *Player) f64 {
        return self.start_sec + @as(f64, @floatFromInt(self.pos_frames.load(.seq_cst))) / @as(f64, OUT_RATE);
    }

    /// Configure seamless loop bounds in seconds. Called under/with state_lock.
    pub fn setLoop(self: *Player, enabled: bool, start_sec: f64, end_sec: f64) void {
        acquireSrw(&self.state_lock);
        defer releaseSrw(&self.state_lock);
        self.loop_enabled.store(enabled, .seq_cst);
        self.loop_start_sec = @max(0, start_sec);
        self.loop_end_sec = @max(self.loop_start_sec + 0.01, end_sec);
    }

    /// Start the ONE persistent WASAPI output stream. Call once at app startup;
    /// never stop/restart on transport actions (prevents buffer underruns and clicks).
    pub fn startEngine(self: *Player) void {
        if (!self.allow_engine or self.thread_handle != null) return;
        self.stop_flag.store(false, .seq_cst);
        const h = CreateThread(null, 0, threadMain, self, 0, null) orelse return;
        // Prevent WASAPI buffer underruns when the 120Hz software UI is busy
        _ = SetThreadPriority(h, 2); // THREAD_PRIORITY_HIGHEST
        self.thread_handle = h;
    }

    /// Shut down the persistent audio stream (call only on app exit).
    pub fn stopEngine(self: *Player) void {
        self.playing.store(false, .seq_cst);
        self.master_gain.store(0, .seq_cst);
        if (self.thread_handle) |h| {
            self.stop_flag.store(true, .seq_cst);
            _ = WaitForSingleObjectEx(h, 2000, 0);
            _ = CloseHandle(h);
            self.thread_handle = null;
        }
    }

    pub fn setSources(self: *Player, project: *model.Project, cache: *AssetCache) void {
        acquireSrw(&self.state_lock);
        defer releaseSrw(&self.state_lock);
        self.setSourcesLocked(project, cache);
    }

    /// Must be called while holding state_lock exclusively.
    pub fn setSourcesLocked(self: *Player, project: *model.Project, cache: *AssetCache) void {
        self.project = project;
        self.cache = cache;
    }

    pub fn lockState(self: *Player) void {
        acquireSrw(&self.state_lock);
    }
    pub fn unlockState(self: *Player) void {
        releaseSrw(&self.state_lock);
    }

    pub fn play(self: *Player, project: *model.Project, cache: *AssetCache, start_sec: f64) !void {
        // Headless/offline mode: do not spin up a real WASAPI stream
        if (!self.allow_engine) {
            acquireSrw(&self.state_lock);
            defer releaseSrw(&self.state_lock);
            const sp = cache.getPianoScore();
            try sp.buildFromProject(project);
            sp.valid_position = false;
            self.setSourcesLocked(project, cache);
            self.start_sec = start_sec;
            self.pos_frames.store(0, .seq_cst);
            self.playing.store(true, .seq_cst);
            self.master_gain.store(1.0, .seq_cst);
            return;
        }
        // Ensure engine is running (single persistent stream)
        self.startEngine();
        // Exclusive lock protects ScorePlayer event rebuild and start_sec from the WASAPI render thread
        acquireSrw(&self.state_lock);
        defer releaseSrw(&self.state_lock);
        const sp = cache.getPianoScore();
        try sp.buildFromProject(project);
        sp.valid_position = false;
        // Pre-decode all project audio assets into cache before starting playback
        // so the realtime render loop never blocks on disk decoding.
        for (project.tracks.items) |t| {
            if (t.kind == .piano) continue;
            for (t.clips.items) |cl| {
                if (project.assets.get(cl.asset_id)) |asset| {
                    _ = cache.loadStereo48k(asset.path) catch {};
                }
            }
        }
        self.setSourcesLocked(project, cache);
        self.start_sec = start_sec;
        self.pos_frames.store(0, .seq_cst);
        self.playing.store(true, .seq_cst);
        self.master_gain.store(1.0, .seq_cst);
    }

    /// Stop transport with a short fade-out; audio thread stays alive outputting silence.
    pub fn stop(self: *Player) void {
        self.playing.store(false, .seq_cst);
        self.master_gain.store(0, .seq_cst);
    }
};

fn threadMain(param: ?*anyopaque) callconv(.winapi) u32 {
    const p: *Player = @ptrCast(@alignCast(param.?));
    audio.comInit();
    // Re-attach when the default output device changes or a WASAPI call fails,
    // so unplugging headphones or a transient device error never kills the audio thread permanently.
    while (!p.stop_flag.load(.seq_cst)) {
        var retry_ms: u32 = 120;
        runWasapi(p) catch |err| {
            if (err != error.DefaultDeviceChanged) {
                std.debug.print("WASAPI error: {s}, retrying...\n", .{@errorName(err)});
                retry_ms = 400;
            }
        };
        if (p.stop_flag.load(.seq_cst)) break;
        // Brief pause before opening the new device so Windows finishes the switch
        Sleep(retry_ms);
    }
    p.playing.store(false, .seq_cst);
    return 0;
}

/// Read the current default render endpoint's unique ID (caller frees the returned UTF-16 slice).
fn defaultRenderDeviceId(enum_ptr: *anyopaque, alloc: std.mem.Allocator) ![]u16 {
    var dev: ?*anyopaque = null;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(enum_ptr));
        const fnp: *const fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) i32, vtbl.*[4]);
        if (fnp(enum_ptr, 0, 1, &dev) < 0 or dev == null) return error.NoAudioDevice;
    }
    defer comRelease(dev.?);
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(dev.?));
    const get_id: *const fn (*anyopaque, *?[*:0]u16) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *?[*:0]u16) callconv(.winapi) i32, vtbl.*[5]);
    var id_ptr: ?[*:0]u16 = null;
    if (get_id(dev.?, &id_ptr) < 0 or id_ptr == null) return error.NoDeviceId;
    const id = id_ptr.?;
    var n: usize = 0;
    while (id[n] != 0) : (n += 1) {}
    const copy = alloc.alloc(u16, n + 1) catch {
        CoTaskMemFree(@ptrCast(id));
        return error.OutOfMemory;
    };
    @memcpy(copy[0..n], id[0..n]);
    copy[n] = 0;
    CoTaskMemFree(@ptrCast(id));
    return copy;
}

fn runWasapi(p: *Player) !void {
    var enum_ptr: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_MMDeviceEnumerator, null, 0x17, &IID_IMMDeviceEnumerator, &enum_ptr) < 0 or enum_ptr == null) return error.NoDeviceEnum;
    const enumerator = enum_ptr.?;
    defer comRelease(enumerator);
    var initial_id: ?[]u16 = defaultRenderDeviceId(enumerator, p.alloc) catch null;
    defer if (initial_id) |id| p.alloc.free(id);

    var device: ?*anyopaque = null;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(enumerator));
        const fnp: *const fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) i32, vtbl.*[4]);
        if (fnp(enumerator, 0, 1, &device) < 0 or device == null) return error.NoAudioDevice;
    }
    const dev = device.?;
    defer comRelease(dev);

    var client: ?*anyopaque = null;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(dev));
        const fnp: *const fn (*anyopaque, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) i32, vtbl.*[3]);
        if (fnp(dev, &IID_IAudioClient, 0x17, null, &client) < 0 or client == null) return error.ActivateFailed;
    }
    const ac = client.?;
    defer comRelease(ac);

    var wfx = WAVEFORMATEX{
        .wFormatTag = 3,
        .nChannels = 2,
        .nSamplesPerSec = OUT_RATE,
        .nAvgBytesPerSec = OUT_RATE * 8,
        .nBlockAlign = 8,
        .wBitsPerSample = 32,
        .cbSize = 0,
    };
    const hr_init = callIAudio(ac, 3, .{ @as(u32, 0), @as(u32, 0x00040000 | 0x80000000 | 0x08000000), @as(i64, 2_000_000), @as(i64, 0), @as(*WAVEFORMATEX, &wfx), @as(?*const GUID, null) });
    if (hr_init < 0) return error.WasapiInitFailed;

    const ev = CreateEventW(null, 0, 0, null) orelse return error.EventFailed;
    defer _ = CloseHandle(ev);
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
        const fnp: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, ?*anyopaque) callconv(.winapi) i32, vtbl.*[13]);
        _ = fnp(ac, ev);
    }

    var render_ptr: ?*anyopaque = null;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
        const fnp: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) i32, vtbl.*[14]);
        if (fnp(ac, &IID_IAudioRenderClient, &render_ptr) < 0 or render_ptr == null) return error.RenderClientFailed;
    }
    const rc = render_ptr.?;
    defer comRelease(rc);

    var buf_size: u32 = 0;
    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
        const fnp: *const fn (*anyopaque, *u32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *u32) callconv(.winapi) i32, vtbl.*[4]);
        const hr_size = fnp(ac, &buf_size);
        if (hr_size < 0 or buf_size == 0) return error.BufferSizeFailed;
    }

    {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
        const fnp: *const fn (*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) i32, vtbl.*[10]);
        _ = fnp(ac);
    }
    defer {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
        const stop_fn: *const fn (*anyopaque) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) i32, vtbl.*[11]);
        _ = stop_fn(ac);
    }

    const chunk: u32 = buf_size;
    const data = p.alloc.alloc(f32, chunk * 2) catch return;
    defer p.alloc.free(data);
    const release_vtbl: *const [*]const usize = @ptrCast(@alignCast(rc));
    const get_buf: *const fn (*anyopaque, u32, *[*]u8) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, *[*]u8) callconv(.winapi) i32, release_vtbl.*[3]);
    const release_buf: *const fn (*anyopaque, u32, u32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, u32, u32) callconv(.winapi) i32, release_vtbl.*[4]);

    // Prefill one full buffer of silence so the stream starts without any underrun pop
    {
        var ptr: [*]u8 = undefined;
        if (get_buf(rc, buf_size, &ptr) >= 0) {
            @memset(@as([*]f32, @ptrCast(@alignCast(ptr)))[0 .. buf_size * 2], 0);
            _ = release_buf(rc, buf_size, 0);
        }
    }

    var last_dev_check: u64 = GetTickCount64();
    while (!p.stop_flag.load(.seq_cst)) {
        const w = WaitForSingleObject(ev, 1000);
        if (w != 0) continue;
        // Detect headphones plugged/unplugged (~0.7s) and re-attach to the new default output
        const now = GetTickCount64();
        if (now -% last_dev_check >= 700) {
            last_dev_check = now;
            if (defaultRenderDeviceId(enumerator, p.alloc)) |cur_id| {
                defer p.alloc.free(cur_id);
                if (initial_id) |base| {
                    if (!std.mem.eql(u16, cur_id, base)) return error.DefaultDeviceChanged;
                } else {
                    // Establish a baseline once a default device becomes available
                    initial_id = p.alloc.dupe(u16, cur_id) catch null;
                }
            } else |_| {}
        }
        var pad: u32 = 0;
        {
            const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
            const fnp: *const fn (*anyopaque, *u32) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, *u32) callconv(.winapi) i32, vtbl.*[6]);
            const hr_pad = fnp(ac, &pad);
            if (hr_pad < 0 or pad > buf_size) continue;
        }
        const avail = buf_size -| pad;
        if (avail == 0) continue;
        // Clamp to our scratch size; never skip ReleaseBuffer for an allocated frame count
        const n_frames: u32 = @min(avail, chunk);
        @memset(data[0 .. n_frames * 2], 0);

        const is_playing = p.playing.load(.seq_cst);
        if (is_playing) {
            // Hold shared lock for the ENTIRE render so UI edits cannot mutate tracks/notes/clips/events mid-render
            acquireSrwShared(&p.state_lock);
            const proj = p.project;
            const cache = p.cache;
            const start_snap = p.start_sec;
            const pos_frames_snap = p.pos_frames.load(.seq_cst);
            const loop_on = p.loop_enabled.load(.seq_cst) and p.loop_end_sec > p.loop_start_sec + 0.01;
            const loop_start = p.loop_start_sec;
            const loop_end = p.loop_end_sec;
            if (proj) |pr| {
                if (cache) |ca| {
                    var t = start_snap + @as(f64, @floatFromInt(pos_frames_snap)) / @as(f64, OUT_RATE);
                    if (loop_on and t >= loop_end) {
                        t = loop_start + @mod(t - loop_start, loop_end - loop_start);
                    }
                    var rendered: u32 = 0;
                    var cur_t = t;
                    var wrapped = false;
                    while (rendered < n_frames) {
                        const seg: LoopSegment = if (loop_on)
                            nextLoopSegment(cur_t, n_frames - rendered, loop_start, loop_end)
                        else
                            .{ .chunk = @as(usize, n_frames - rendered), .next_sec = cur_t + @as(f64, @floatFromInt(n_frames - rendered)) / @as(f64, OUT_RATE), .wrapped = false };
                        renderBlock(pr, ca, cur_t, seg.chunk, data[rendered * 2 .. (rendered + seg.chunk) * 2]);
                        rendered += @intCast(seg.chunk);
                        cur_t = seg.next_sec;
                        if (seg.wrapped) wrapped = true;
                    }
                    if (wrapped) {
                        p.pos_frames.store(@intFromFloat(@round((cur_t - start_snap) * @as(f64, OUT_RATE))), .seq_cst);
                    } else {
                        _ = p.pos_frames.fetchAdd(@as(i64, n_frames), .seq_cst);
                        if (loop_on and cur_t >= loop_end - 1e-9) {
                            p.pos_frames.store(@intFromFloat(@round((loop_start - start_snap) * @as(f64, OUT_RATE))), .seq_cst);
                        }
                    }
                    if (!loop_on and t >= pr.lengthSeconds() + 0.5) {
                        p.playing.store(false, .seq_cst);
                        p.master_gain.store(0, .seq_cst);
                    }
                }
            }
            releaseSrwShared(&p.state_lock);
        }

        // Smooth master fade (≈8ms) to eliminate clicks on start/stop/seek/mode switch
        const target_gain = p.master_gain.load(.seq_cst);
        // Fast-attack / slow-release master gain limiter: preserves waveform shape (no THD)
        var pre_peak: f32 = 0;
        for (data[0 .. n_frames * 2]) |v| pre_peak = @max(pre_peak, @abs(v));
        const wanted: f32 = if (pre_peak > 0.98) 0.98 / pre_peak else 1.0;
        if (wanted < p.limiter_gain) {
            p.limiter_gain = wanted;
        } else {
            p.limiter_gain += (wanted - p.limiter_gain) * 0.01;
        }
        var out_ptr: [*]u8 = undefined;
        const hr_get = get_buf(rc, n_frames, &out_ptr);
        if (hr_get < 0) {
            // AUDCLNT_E_BUFFER_ERROR: recover gracefully with silence, do NOT advance cursor
            continue;
        }
        const dst: [*]f32 = @ptrCast(@alignCast(out_ptr));
        for (0..n_frames) |i| {
            p.master_current += (target_gain - p.master_current) * 0.0025;
            const g = p.master_current;
            for (0..2) |c| {
                dst[i * 2 + c] = softLimit(data[i * 2 + c] * g * p.limiter_gain);
            }
        }
        _ = release_buf(rc, n_frames, 0);
    }
}

fn callIAudio(ac: *anyopaque, slot: usize, args: anytype) i32 {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(ac));
    const a = args;
    const f: *const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1]), @TypeOf(a[2]), @TypeOf(a[3]), @TypeOf(a[4]), @TypeOf(a[5])) callconv(.winapi) i32 = fnPtr(*const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1]), @TypeOf(a[2]), @TypeOf(a[3]), @TypeOf(a[4]), @TypeOf(a[5])) callconv(.winapi) i32, vtbl.*[slot]);
    return f(ac, a[0], a[1], a[2], a[3], a[4], a[5]);
}



test "piano track mute and solo apply live without rebuild" {
    const alloc = std.testing.allocator;
    var p = model.Project.init(alloc);
    defer p.deinit();
    p.bpm = 120;
    const pt = p.addPianoTrack("piano", "#fff");
    const cl = p.addMidiClip(pt, 0, 8);
    try cl.notes.append(p.alloc(), .{ .pitch = 60, .start = 0, .length = 8, .velocity = 110 });

    var cache = AssetCache.init(alloc);
    defer cache.deinit();
    const sp = cache.getPianoScore();
    try sp.buildFromProject(&p);
    sp.valid_position = false;

    const buf = try alloc.alloc(f32, 48000);
    defer alloc.free(buf);

    @memset(buf, 0);
    renderBlock(&p, &cache, 0.0, 24000, buf); // 0..0.5s playing
    var peak_on: f32 = 0;
    for (buf) |v| if (@abs(v) > peak_on) { peak_on = @abs(v); };
    try std.testing.expect(peak_on > 0.05);

    // Mute track mid-note
    pt.muted = true;
    @memset(buf, 0);
    renderBlock(&p, &cache, 0.5, 24000, buf); // 0.5..1.0s muted
    var peak_late_muted: f32 = 0;
    for (buf[24000 * 0 + 12000..]) |v| if (@abs(v) > peak_late_muted) { peak_late_muted = @abs(v); }; // 0.75..1.0s (after 250ms fade)
    try std.testing.expect(peak_late_muted < 0.004);

    // Unmute while the SAME long note is still sounding -> must immediately resume audio!
    pt.muted = false;
    @memset(buf, 0);
    renderBlock(&p, &cache, 1.0, 24000, buf); // 1.0..1.5s unmuted
    var peak_unmuted: f32 = 0;
    for (buf[4800..]) |v| if (@abs(v) > peak_unmuted) { peak_unmuted = @abs(v); }; // after 100ms fade-in
    try std.testing.expect(peak_unmuted > 0.02);
}

test "asset cache peaks keys survive project arena deinit" {
    const alloc = std.testing.allocator;
    var cache = AssetCache.init(alloc);
    defer cache.deinit();
    for (0..24) |i| {
        var p = model.Project.init(alloc);
        const a = p.alloc();
        const asset = a.create(model.Asset) catch unreachable;
        const id = std.fmt.allocPrint(a, "asset-{d}", .{i}) catch unreachable;
        asset.* = .{ .id = id, .path = &.{}, .name = &.{} };
        const peaks = [_]f32{ 0.1, 0.2, 0.3 };
        cache.setPeaks(alloc, asset.id, &peaks);
        try std.testing.expectEqualSlices(f32, &peaks, cache.getPeaks(asset.id).?);
        p.deinit();
    }
    cache.clearPeaks();
    try std.testing.expect(cache.getPeaks("asset-0") == null);
}

test "loop segment splits render block at sample-accurate boundary" {
    // 0.995s + 480 frames (10ms) with loop 0..1.0s -> 240 frames, then wrap to 0.0
    const seg = nextLoopSegment(0.995, 480, 0.0, 1.0);
    try std.testing.expectEqual(@as(usize, 240), seg.chunk);
    try std.testing.expect(seg.wrapped);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), seg.next_sec, 1e-9);
    const seg2 = nextLoopSegment(0.1, 480, 0.0, 1.0);
    try std.testing.expectEqual(@as(usize, 480), seg2.chunk);
    try std.testing.expect(!seg2.wrapped);
}
