//! Save / load .tsproj project files as clean UTF-8 JSON (no C libraries).
const std = @import("std");
const model = @import("model.zig");

const File = struct {
    handle: ?*anyopaque = null,

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
    extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
    extern "kernel32" fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, read: *u32, ov: ?*anyopaque) i32;
    extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;
    extern "kernel32" fn GetFileSizeEx(h: ?*anyopaque, sz: *i64) i32;
    extern "kernel32" fn DeleteFileW(name: [*:0]const u16) i32;
    extern "kernel32" fn MoveFileExW(existing: [*:0]const u16, new_name: ?[*:0]const u16, flags: u32) i32;

    fn openRead(alloc: std.mem.Allocator, path: []const u8) !File {
        const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
        defer alloc.free(wp);
        const h = CreateFileW(wp.ptr, 0x80000000, 7, null, 3, 0x80, null);
        if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.FileNotFound;
        return .{ .handle = h };
    }

    fn openWrite(alloc: std.mem.Allocator, path: []const u8) !File {
        const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
        defer alloc.free(wp);
        const h = CreateFileW(wp.ptr, 0x40000000, 0, null, 2, 0x80, null);
        if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.CreateFailed;
        return .{ .handle = h };
    }

    fn readAll(self: *File, alloc: std.mem.Allocator) ![]u8 {
        var sz: i64 = 0;
        if (GetFileSizeEx(self.handle, &sz) == 0 or sz < 0 or sz > 64 * 1024 * 1024) return error.ReadFailed;
        const buf = try alloc.alloc(u8, @intCast(sz));
        errdefer alloc.free(buf);
        var off: usize = 0;
        while (off < buf.len) {
            var got: u32 = 0;
            const want: u32 = @intCast(@min(buf.len - off, std.math.maxInt(u32)));
            if (ReadFile(self.handle, buf.ptr + off, want, &got, null) == 0 or got == 0) return error.ReadFailed;
            off += got;
        }
        return buf;
    }

    fn writeAll(self: *File, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            var written: u32 = 0;
            const want: u32 = @intCast(@min(bytes.len - off, std.math.maxInt(u32)));
            if (WriteFile(self.handle, bytes.ptr + off, want, &written, null) == 0 or written == 0) return error.WriteFailed;
            off += written;
        }
    }

    fn close(self: *File) void {
        if (self.handle) |h| _ = CloseHandle(h);
        self.handle = null;
    }
};

pub fn readFileBytes(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var f = try File.openRead(alloc, path);
    defer f.close();
    return f.readAll(alloc);
}

pub fn writeFileBytes(alloc: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    var f = try File.openWrite(alloc, path);
    defer f.close();
    try f.writeAll(bytes);
}

/// Escape a UTF-8 string for inclusion inside JSON double quotes.
fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, s.len + 8);
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    var h: [6]u8 = undefined;
                    const txt = std.fmt.bufPrint(&h, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(alloc, txt);
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn save(alloc: std.mem.Allocator, p: *model.Project, path: []const u8) !void {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    const addFmt = struct {
        fn f(list: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
            const s = try std.fmt.allocPrint(a, fmt, args);
            defer a.free(s);
            try list.appendSlice(a, s);
        }
    }.f;
    const proj_name = try jsonEscape(alloc, p.name);
    defer alloc.free(proj_name);
    try addFmt(&out, alloc, "{{\n  \"Name\": \"{s}\",\n  \"Bpm\": {d:.2},\n  \"BeatsPerBar\": {d},\n  \"SampleRate\": {d},\n  \"LoopEnabled\": {},\n  \"LoopStart\": {d:.4},\n  \"LoopEnd\": {d:.4},\n  \"Tracks\": [\n", .{
        proj_name, p.bpm, p.beats_per_bar, p.sample_rate, p.loop_enabled, p.loop_start, p.loop_end,
    });
    for (p.tracks.items, 0..) |t, ti| {
        const t_id = try jsonEscape(alloc, t.id);
        defer alloc.free(t_id);
        const t_name = try jsonEscape(alloc, t.name);
        defer alloc.free(t_name);
        const t_color = try jsonEscape(alloc, t.color);
        defer alloc.free(t_color);
        try addFmt(&out, alloc, "    {{\n      \"Id\": \"{s}\",\n      \"Name\": \"{s}\",\n      \"Color\": \"{s}\",\n      \"Kind\": \"{s}\",\n      \"Volume\": {d:.4},\n      \"Pan\": {d:.4},\n      \"Muted\": {},\n      \"Solo\": {},\n      \"Clips\": [", .{
            t_id, t_name, t_color, if (t.kind == .piano) "piano" else "audio", t.volume, t.pan, t.muted, t.solo,
        });
        for (t.clips.items, 0..) |cl, ci| {
            if (ci > 0) try out.append(alloc, ',');
            const cl_id = try jsonEscape(alloc, cl.id);
            defer alloc.free(cl_id);
            const cl_name = try jsonEscape(alloc, cl.name);
            defer alloc.free(cl_name);
            const cl_asset = try jsonEscape(alloc, cl.asset_id);
            defer alloc.free(cl_asset);
            try addFmt(&out, alloc, "\n        {{\"Id\":\"{s}\",\"Name\":\"{s}\",\"AssetId\":\"{s}\",\"Start\":{d:.4},\"Length\":{d:.4},\"Offset\":{d:.4},\"Gain\":{d:.4},\"FadeIn\":{d:.4},\"FadeOut\":{d:.4},\"Notes\":[", .{
                cl_id, cl_name, cl_asset, cl.start, cl.length, cl.offset, cl.gain, cl.fade_in, cl.fade_out,
            });
            for (cl.notes.items, 0..) |n, ni| {
                if (ni > 0) try out.append(alloc, ',');
                try addFmt(&out, alloc, "{{\"Pitch\":{d},\"Start\":{d:.4},\"Length\":{d:.4},\"Velocity\":{d},\"Muted\":{}}}", .{
                    n.pitch, n.start, n.length, n.velocity, n.muted,
                });
            }
            try out.appendSlice(alloc, "]}");
        }
        if (t.clips.items.len > 0) try out.appendSlice(alloc, "\n      ");
        try addFmt(&out, alloc, "]\n    }}{s}\n", .{if (ti + 1 < p.tracks.items.len) "," else ""});
    }
    try out.appendSlice(alloc, "  ],\n  \"Assets\": {\n");
    var first = true;
    var it = p.assets.iterator();
    while (it.next()) |e| {
        const a = e.value_ptr.*;
        if (!first) try out.appendSlice(alloc, ",\n");
        first = false;
        const a_id = try jsonEscape(alloc, a.id);
        defer alloc.free(a_id);
        const a_path = try jsonEscape(alloc, a.path);
        defer alloc.free(a_path);
        const a_name = try jsonEscape(alloc, a.name);
        defer alloc.free(a_name);
        try addFmt(&out, alloc, "    \"{s}\": {{\"Id\":\"{s}\",\"Path\":\"{s}\",\"Name\":\"{s}\",\"Duration\":{d:.4},\"SampleRate\":{d},\"Channels\":{d}}}", .{
            a_id, a_id, a_path, a_name, a.duration, a.sample_rate, a.channels,
        });
    }
    try out.appendSlice(alloc, "\n  }\n}\n");
    // Atomic save: write to a sibling temp file then replace, so a crash never corrupts the project.
    const tmp_path = std.fmt.allocPrint(alloc, "{s}.tmp", .{path}) catch return error.OutOfMemory;
    defer alloc.free(tmp_path);
    const wide_tmp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, tmp_path);
    defer alloc.free(wide_tmp);
    writeFileBytes(alloc, tmp_path, out.items) catch |e| {
        _ = File.DeleteFileW(wide_tmp.ptr);
        return e;
    };
    const wide_dst = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wide_dst);
    if (File.MoveFileExW(wide_tmp.ptr, wide_dst.ptr, 0x1 | 0x8) == 0) { // REPLACE_EXISTING | WRITE_THROUGH
        _ = File.DeleteFileW(wide_tmp.ptr);
        return error.ReplaceFailed;
    }
}

fn jstr(alloc: std.mem.Allocator, v: ?std.json.Value) []u8 {
    if (v) |val| {
        if (val == .string) return alloc.dupe(u8, val.string) catch &.{};
    }
    return &.{};
}

fn jnum(v: ?std.json.Value) f64 {
    if (v) |val| {
        return switch (val) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
            else => 0,
        };
    }
    return 0;
}

fn jbool(v: ?std.json.Value) bool {
    if (v) |val| if (val == .bool) return val.bool;
    return false;
}

/// Safe finite float -> int conversion with clamping (avoids UB/panic on corrupt JSON numbers).
fn jint(v: ?std.json.Value, min_v: i64, max_v: i64, default_v: i64) i64 {
    const f = jnum(v);
    if (!std.math.isFinite(f)) return default_v;
    const r = @round(f);
    if (r < @as(f64, @floatFromInt(min_v))) return min_v;
    if (r > @as(f64, @floatFromInt(max_v))) return max_v;
    return @intFromFloat(r);
}

fn jfinite(v: ?std.json.Value, min_v: f64, max_v: f64, default_v: f64) f64 {
    const f = jnum(v);
    if (!std.math.isFinite(f)) return default_v;
    return std.math.clamp(f, min_v, max_v);
}

pub fn load(alloc: std.mem.Allocator, path: []const u8) !model.Project {
    const bytes = try readFileBytes(alloc, path);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.BadProject;

    var p = model.Project.init(alloc);
    errdefer p.deinit();
    const a = p.alloc();
    p.name = jstr(a, root.object.get("Name"));
    if (p.name.len == 0) p.name = try a.dupe(u8, "未命名工程");
    const bpm = jnum(root.object.get("Bpm"));
    if (bpm >= 20 and bpm <= 300) p.bpm = bpm;
    p.beats_per_bar = @intCast(jint(root.object.get("BeatsPerBar"), 1, 32, 4));
    p.sample_rate = @intCast(jint(root.object.get("SampleRate"), 8000, 384000, 48000));
    p.loop_enabled = jbool(root.object.get("LoopEnabled"));
    p.loop_start = jfinite(root.object.get("LoopStart"), 0, 1e7, 0);
    p.loop_end = jfinite(root.object.get("LoopEnd"), 0, 1e7, 16);
    if (p.loop_end <= p.loop_start + 0.25) p.loop_end = p.loop_start + 0.25;

    // load assets (without peaks; peaks regenerated on demand)
    if (root.object.get("Assets")) |av| {
        if (av == .object) {
            var ait = av.object.iterator();
            while (ait.next()) |e| {
                const v = e.value_ptr.*;
                if (v != .object) continue;
                const asset = a.create(model.Asset) catch continue;
                const id = jstr(a, v.object.get("Id"));
                asset.* = .{
                    .id = if (id.len > 0) id else a.dupe(u8, e.key_ptr.*) catch continue,
                    .path = jstr(a, v.object.get("Path")),
                    .name = jstr(a, v.object.get("Name")),
                    .duration = jnum(v.object.get("Duration")),
                    .sample_rate = @intCast(jint(v.object.get("SampleRate"), 1, 384000, 48000)),
                    .channels = @intCast(jint(v.object.get("Channels"), 1, 8, 2)),
                };
                p.assets.put(a, asset.id, asset) catch {};
            }
        }
    }

    if (root.object.get("Tracks")) |tv| {
        if (tv == .array) {
            for (tv.array.items) |tr| {
                if (tr != .object) continue;
                const t = a.create(model.Track) catch continue;
                t.* = .{
                    .id = jstr(a, tr.object.get("Id")),
                    .name = jstr(a, tr.object.get("Name")),
                    .color = jstr(a, tr.object.get("Color")),
                    .kind = .audio,
                    .volume = @floatCast(jfinite(tr.object.get("Volume"), 0, 2, 0.85)),
                    .pan = @floatCast(jfinite(tr.object.get("Pan"), -1, 1, 0)),
                    .muted = jbool(tr.object.get("Muted")),
                    .solo = jbool(tr.object.get("Solo")),
                };
                if (tr.object.get("Kind")) |kv| {
                    if (kv == .string and std.mem.eql(u8, kv.string, "piano")) t.kind = .piano;
                    if (kv == .integer and kv.integer == 1) t.kind = .piano;
                }
                if (t.volume <= 0) t.volume = 0.85;
                if (t.color.len == 0) t.color = "#8b5cf6";
                if (tr.object.get("Clips")) |cv| {
                    if (cv == .array) {
                        for (cv.array.items) |clv| {
                            if (clv != .object) continue;
                            const cl = a.create(model.Clip) catch continue;
                            cl.* = .{
                                .id = jstr(a, clv.object.get("Id")),
                                .name = jstr(a, clv.object.get("Name")),
                                .track_id = t.id,
                                .asset_id = jstr(a, clv.object.get("AssetId")),
                                .start = jfinite(clv.object.get("Start"), 0, 1e7, 0),
                                .length = jfinite(clv.object.get("Length"), 0.01, 1e7, 4),
                                .offset = jfinite(clv.object.get("Offset"), 0, 1e7, 0),
                                .gain = @floatCast(jfinite(clv.object.get("Gain"), 0, 4, 1)),
                                .fade_in = jfinite(clv.object.get("FadeIn"), 0, 1e7, 0),
                                .fade_out = jfinite(clv.object.get("FadeOut"), 0, 1e7, 0),
                            };
                            if (cl.length <= 0) cl.length = 4;
                            if (cl.gain <= 0) cl.gain = 1;
                            if (clv.object.get("Notes")) |nv| {
                                if (nv == .array) {
                                    for (nv.array.items) |nj| {
                                        if (nj != .object) continue;
                                        const nstart = jfinite(nj.object.get("Start"), 0, 1e7, 0);
                                        const nlen = jfinite(nj.object.get("Length"), 0.01, 1e7, 0.25);
                                        cl.notes.append(a, .{
                                            .pitch = @intCast(jint(nj.object.get("Pitch"), 0, 127, 60)),
                                            .start = nstart,
                                            .length = nlen,
                                            .velocity = @intCast(jint(nj.object.get("Velocity"), 1, 127, 100)),
                                            .muted = jbool(nj.object.get("Muted")),
                                        }) catch {};
                                    }
                                }
                            }
                            t.clips.append(a, cl) catch {};
                        }
                    }
                }
                p.tracks.append(a, t) catch {};
            }
        }
    }
    return p;
}

extern "kernel32" fn DeleteFileA(name: [*:0]const u8) i32;

test "project save/load round-trip escapes Windows paths and quotes" {
    const alloc = std.testing.allocator;
    var p = model.Project.init(alloc);
    defer p.deinit();
    const pa = p.alloc();
    p.name = pa.dupe(u8, "圣诞 \"结\" \\ 复刻") catch return;
    p.beats_per_bar = 3;
    p.sample_rate = 44100;
    p.loop_enabled = true;
    p.loop_start = 4.5;
    p.loop_end = 20.25;
    const tr = p.addTrack("轨道\\1", "#8b5cf6");
    const asset = pa.create(model.Asset) catch return;
    asset.* = .{
        .id = pa.dupe(u8, "abc123") catch return,
        .path = pa.dupe(u8, "C:\\Users\\furina\\Desktop\\我的项目\\净友 - 圣诞结 [mqms2].ogg") catch return,
        .name = pa.dupe(u8, "净友 \"钢琴版\"") catch return,
        .duration = 12.5,
    };
    try p.assets.put(pa, asset.id, asset);
    const cl = p.addClip(tr, asset, 0);
    try cl.notes.append(pa, .{ .pitch = 60, .start = 0, .length = 0.5, .velocity = 100 });

    const tmp = "test_escape_roundtrip.tsproj";
    defer _ = DeleteFileA(tmp);
    try save(alloc, &p, tmp);
    var loaded = try load(alloc, tmp);
    defer loaded.deinit();

    try std.testing.expectEqualStrings(p.name, loaded.name);
    try std.testing.expectEqual(@as(i32, 3), loaded.beats_per_bar);
    try std.testing.expectEqual(@as(i32, 44100), loaded.sample_rate);
    try std.testing.expect(loaded.loop_enabled);
    try std.testing.expectApproxEqAbs(p.loop_start, loaded.loop_start, 1e-4);
    try std.testing.expectApproxEqAbs(p.loop_end, loaded.loop_end, 1e-4);
    try std.testing.expectEqualStrings("轨道\\1", loaded.tracks.items[0].name);
    const loaded_asset = loaded.assets.get("abc123").?;
    try std.testing.expectEqualStrings(asset.path, loaded_asset.path);
    try std.testing.expectEqualStrings(asset.name, loaded_asset.name);
    try std.testing.expectEqual(@as(usize, 1), loaded.tracks.items[0].clips.items[0].notes.items.len);
}
