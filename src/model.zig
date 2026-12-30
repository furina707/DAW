//! DAW core data model: Project -> Tracks -> Clips -> Audio Assets.
const std = @import("std");

pub fn newId(alloc: std.mem.Allocator) []u8 {
    var bytes: [6]u8 = undefined;
    fillRandom(&bytes);
    const out = alloc.alloc(u8, 12) catch @panic("OOM");
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return out;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

var g_id_counter: std.atomic.Value(u64) = .init(1);

fn fillRandom(buf: []u8) void {
    var qpc: i64 = 0;
    _ = QueryPerformanceCounter(&qpc);
    const seq = g_id_counter.fetchAdd(1, .seq_cst);
    var seed: u64 = @as(u64, @bitCast(qpc)) ^ (@as(u64, GetCurrentProcessId()) << 32) ^ (seq *% 0x9E3779B97F4A7C15) ^ GetTickCount64();
    for (buf) |*b| {
        seed ^= seed >> 12;
        seed ^= seed << 25;
        seed ^= seed >> 27;
        seed *%= 0x2545F4914F6CDD1D;
        b.* = @truncate(seed >> 24);
    }
}

pub const Asset = struct {
    id: []u8,
    path: []u8,
    name: []u8,
    duration: f64 = 0,
    sample_rate: i32 = 48000,
    channels: i32 = 2,
    peaks: []f32 = &.{}, // normalized waveform peaks (buckets)
};

pub const TrackKind = enum(u8) { audio = 0, piano = 1 };

/// MIDI note inside a piano clip. Times are in beats relative to clip start.
pub const Note = struct {
    pitch: u8 = 60, // MIDI note number (60 = C4)
    start: f64 = 0, // beats relative to clip start
    length: f64 = 1, // beats
    velocity: u8 = 100, // 1..127
    muted: bool = false,
};

pub const Clip = struct {
    id: []u8,
    name: []u8,
    track_id: []u8,
    asset_id: []u8,
    start: f64 = 0, // in beats
    length: f64 = 4, // in beats
    offset: f64 = 0, // seconds into source asset
    gain: f32 = 1.0,
    fade_in: f64 = 0, // beats
    fade_out: f64 = 0, // beats
    notes: std.ArrayListUnmanaged(Note) = .empty, // non-empty / piano track => MIDI notes

    pub fn end(self: *const Clip) f64 {
        return self.start + self.length;
    }
};

pub const Track = struct {
    id: []u8,
    name: []u8,
    color: []const u8 = "#8b5cf6",
    kind: TrackKind = .audio,
    volume: f32 = 0.85,
    pan: f32 = 0.0,
    muted: bool = false,
    solo: bool = false,
    clips: std.ArrayListUnmanaged(*Clip) = .empty,
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    name: []u8,
    bpm: f64 = 120,
    beats_per_bar: i32 = 4,
    sample_rate: i32 = 48000,
    loop_enabled: bool = false,
    loop_start: f64 = 0, // beats
    loop_end: f64 = 16,  // beats
    tracks: std.ArrayListUnmanaged(*Track) = .empty,
    assets: std.StringArrayHashMapUnmanaged(*Asset) = .empty,

    pub fn init(backing: std.mem.Allocator) Project {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .name = &.{},
        };
    }

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }

    pub fn alloc(self: *Project) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn secondsPerBeat(self: *const Project) f64 {
        return 60.0 / @max(20.0, self.bpm);
    }

    /// Valid loop region in beats, or null when loop is disabled / degenerate.
    pub fn loopRegion(self: *const Project) ?struct { start: f64, end: f64 } {
        if (!self.loop_enabled) return null;
        const s = @max(0, self.loop_start);
        const e = @max(s + 0.25, self.loop_end);
        return .{ .start = s, .end = e };
    }

    pub fn lengthBeats(self: *const Project) f64 {
        var m: f64 = 0;
        for (self.tracks.items) |t| {
            for (t.clips.items) |cl| if (cl.end() > m) {
                m = cl.end();
            };
        }
        return m;
    }

    pub fn lengthSeconds(self: *const Project) f64 {
        return self.lengthBeats() * self.secondsPerBeat();
    }

    pub fn totalClips(self: *const Project) usize {
        var n: usize = 0;
        for (self.tracks.items) |t| n += t.clips.items.len;
        return n;
    }

    pub fn addTrack(self: *Project, name: []const u8, color: []const u8) *Track {
        return self.addTrackKind(name, color, .audio);
    }

    pub fn addTrackKind(self: *Project, name: []const u8, color: []const u8, kind: TrackKind) *Track {
        const a = self.alloc();
        const t = a.create(Track) catch @panic("OOM");
        t.* = .{
            .id = newId(a),
            .name = a.dupe(u8, name) catch @panic("OOM"),
            .color = a.dupe(u8, color) catch @panic("OOM"),
            .kind = kind,
        };
        self.tracks.append(a, t) catch @panic("OOM");
        return t;
    }

    pub fn addPianoTrack(self: *Project, name: []const u8, color: []const u8) *Track {
        return self.addTrackKind(name, color, .piano);
    }

    /// Create a MIDI clip on a piano track. Length is in beats.
    pub fn addMidiClip(self: *Project, track: *Track, start_beat: f64, length_beats: f64) *Clip {
        const a = self.alloc();
        const cl = a.create(Clip) catch @panic("OOM");
        cl.* = .{
            .id = newId(a),
            .name = a.dupe(u8, "钢琴片段") catch @panic("OOM"),
            .track_id = track.id,
            .asset_id = &.{},
            .start = @max(0, start_beat),
            .length = @max(0.25, length_beats),
        };
        track.clips.append(a, cl) catch @panic("OOM");
        return cl;
    }

    pub fn findNoteAt(clip: *const Clip, beat_in_clip: f64, pitch: u8) ?usize {
        for (clip.notes.items, 0..) |n, i| {
            if (n.pitch == pitch and beat_in_clip >= n.start - 1e-6 and beat_in_clip < n.start + n.length) return i;
        }
        return null;
    }

    pub fn addClip(self: *Project, track: *Track, asset: *Asset, start_beat: f64) *Clip {
        const a = self.alloc();
        const cl = a.create(Clip) catch @panic("OOM");
        const spb = self.secondsPerBeat();
        const beats = @max(0.25, @round(@max(0.05, asset.duration) / spb * 4) / 4);
        cl.* = .{
            .id = newId(a),
            .name = a.dupe(u8, asset.name) catch @panic("OOM"),
            .track_id = track.id,
            .asset_id = asset.id,
            .start = @round(start_beat * 4) / 4,
            .length = beats,
        };
        track.clips.append(a, cl) catch @panic("OOM");
        return cl;
    }

    pub fn removeTrack(self: *Project, index: usize) void {
        if (index >= self.tracks.items.len) return;
        _ = self.tracks.orderedRemove(index);
    }

    pub fn removeClip(self: *Project, clip: *Clip) bool {
        for (self.tracks.items) |t| {
            for (t.clips.items, 0..) |c, i| {
                if (c == clip) {
                    _ = t.clips.orderedRemove(i);
                    return true;
                }
            }
        }
        return false;
    }

    pub fn findClip(self: *Project, id: []const u8) ?*Clip {
        for (self.tracks.items) |t| {
            for (t.clips.items) |c| if (std.mem.eql(u8, c.id, id)) return c;
        }
        return null;
    }

    pub fn assetExists(self: *Project, path: []const u8) ?*Asset {
        var it = self.assets.iterator();
        while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(e.value_ptr.*.path, path)) return e.value_ptr.*;
        }
        return null;
    }
};

pub fn parseHexColor(s: []const u8) u32 {
    if (s.len != 7 or s[0] != '#') return 0x8b5cf6;
    return std.fmt.parseInt(u32, s[1..7], 16) catch 0x8b5cf6;
}

pub const track_colors = [_][]const u8{
    "#8b5cf6", "#2dd4bf", "#38bdf8", "#f59e0b", "#f472ac", "#45d48e",
};
