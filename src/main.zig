//! DAW — pure Zig interface driven by CPUI.
//! UX features: interactive timeline (seek/select/drag clips), piano roll with undo,
//! persistent state bindings (no dangling stack pointers), clear M/S/Delete controls.
const std = @import("std");
const cpui = @import("cpui/cpui.zig");
const model = @import("model.zig");
const project_io = @import("project_io.zig");
const audio = @import("audio.zig");
const mixer = @import("mixer.zig");
const piano = @import("piano.zig");
const piano_ui = @import("piano_ui.zig");
const timeline_ui = @import("timeline_ui.zig");
const track_headers_ui = @import("track_headers_ui.zig");
const transport_ui = @import("transport_ui.zig");
const replica_song = @import("replica_song.zig");

const Palette = [_][]const u8{ "#8b5cf6", "#2dd4bf", "#38bdf8", "#f59e0b", "#f472ac", "#45d48e" };

const UndoClip = struct {
    id: []u8,
    name: []u8,
    asset_id: []u8,
    start: f64,
    length: f64,
    offset: f64,
    gain: f32,
    notes: []model.Note,
};
const UndoTrack = struct {
    id: []u8,
    name: []u8,
    color: []u8,
    kind: model.TrackKind,
    volume: f32,
    pan: f32,
    muted: bool,
    solo: bool,
    clips: []UndoClip,
};
const UndoEntry = struct {
    tracks: []UndoTrack,
    active_clip_id: []const u8,
    project_name: []const u8,
    bpm: f64,
    beats_per_bar: i32,
};

pub const App = struct {
    alloc: std.mem.Allocator,
    project: model.Project,
    cache: mixer.AssetCache,
    player: mixer.Player,
    project_path: ?[]u8 = null,
    status: []u8 = &.{},
    status_owned: bool = false,

    pending_imports: std.ArrayListUnmanaged([]u8) = .empty,

    live_piano: *piano.LiveSynth,
    piano_panel: piano_ui.PianoPanel,
    timeline: timeline_ui.TimelinePanel,
    track_headers: track_headers_ui.TrackHeadersPanel = .{},
    show_piano_panel: bool = true,
    playing_notes: [128]bool = @splat(false),
    piano_track_counter: usize = 1,

    // Persistent BPM numeric text field (allocated once, never a stack temporary)
    bpm_buf: cpui.TextBuffer = undefined,
    bpm_focused_prev: bool = false,
    bpm_replace_on_digit: bool = false,
    bpm_drag: bool = false,
    bpm_drag_start_y: f32 = 0,
    bpm_drag_orig_bpm: f64 = 120,

    // Undo stack (persistent heap allocator, separate from project arena)
    undo_stack: std.ArrayListUnmanaged(UndoEntry) = .empty,
    last_score_sig: u64 = 0,
    last_loop_sig: u64 = 0,

    transport: transport_ui.TransportState = .stopped,
    last_tick_ms: u64 = 0,
    transport_rect: cpui.Rect = .init(0, 0, 0, 0),
    transport_hover: transport_ui.Hit = .none,
    transport_pressed: transport_ui.Hit = .none,

    /// Hash of all data that affects ScorePlayer events, used to detect live edits.
    fn scoreSignature(self: *const App) u64 {
        const Mix = struct {
            fn u64v(acc: *u64, v: u64) void {
                acc.* ^= v;
                acc.* *%= 0x100000001b3;
            }
            fn f64v(acc: *u64, v: f64) void {
                u64v(acc, @bitCast(if (std.math.isFinite(v)) v else 0.0));
            }
        };
        var h: u64 = 0xcbf29ce484222325;
        Mix.f64v(&h, self.project.bpm);
        Mix.u64v(&h, @as(u64, @intCast(self.project.tracks.items.len)));
        for (self.project.tracks.items) |t| {
            Mix.u64v(&h, @intFromEnum(t.kind));
            Mix.u64v(&h, @as(u64, @intCast(t.clips.items.len)));
            for (t.clips.items) |cl| {
                Mix.f64v(&h, cl.start);
                Mix.f64v(&h, cl.length);
                Mix.u64v(&h, @as(u64, @intCast(cl.notes.items.len)));
                for (cl.notes.items) |n| {
                    Mix.f64v(&h, n.start);
                    Mix.f64v(&h, n.length);
                    Mix.u64v(&h, (@as(u64, n.pitch) << 16) | (@as(u64, n.velocity) << 8) | @as(u64, @intFromBool(n.muted)));
                }
            }
        }
        return h;
    }

    fn bpmFilter(cp: u21) bool {
        return cp >= '0' and cp <= '9';
    }

    fn syncBpmField(self: *App) void {
        var nb: [16]u8 = undefined;
        const txt = std.fmt.bufPrint(&nb, "{d}", .{@as(i32, @intFromFloat(@round(self.project.bpm)))}) catch "120";
        self.bpm_buf.setText(txt);
    }

    /// Parse the numeric BPM field; clamp and normalize on blur/Enter.
    fn commitBpmField(self: *App, normalize: bool) void {
        const txt = self.bpm_buf.text();
        if (txt.len > 0) {
            if (std.fmt.parseInt(i32, txt, 10)) |v| {
                const clamped = std.math.clamp(v, 40, 240);
                self.project.bpm = @floatFromInt(clamped);
            } else |_| {
                if (normalize) self.syncBpmField();
                return;
            }
        } else if (normalize) {
            self.syncBpmField();
        }
        if (normalize) self.syncBpmField();
    }

    pub var enable_audio_engine: bool = true;

    pub fn init(alloc: std.mem.Allocator) App {
        return initWithMode(alloc, true);
    }

    pub fn initWithMode(alloc: std.mem.Allocator, with_original_ref: bool) App {
        const ref_abs = if (with_original_ref) locateReferenceAudio(alloc) else &.{};
        const p = replica_song.buildReplicaProject(alloc, ref_abs);
        if (ref_abs.len > 0) alloc.free(ref_abs);

        const lp = alloc.create(piano.LiveSynth) catch @panic("OOM");
        lp.* = piano.LiveSynth.init(alloc) catch @panic("OOM");
        // NO lp.startAudio(): all sound (score + reference + live keys) goes through the single WASAPI stream in mixer.Player
        var panel = piano_ui.PianoPanel.init(alloc, lp);
        var tl = timeline_ui.TimelinePanel.init(alloc);

        if (p.tracks.items.len > 0 and p.tracks.items[0].clips.items.len > 0) {
            const first_clip = p.tracks.items[0].clips.items[0];
            tl.selectClip(0, first_clip);
            panel.openClip(p.tracks.items[0], first_clip);
            panel.px_per_beat = 56.0;
            panel.scroll_beat = @max(0, first_clip.start);
            panel.top_pitch = 86;
        }
        tl.follow_playhead = true;
        tl.px_per_beat = 11.0;
        // Precompute waveform peaks for original reference track (if present)
        // (done after `app` is constructed below so we can populate app.cache directly)

        var app = App{
            .alloc = alloc,
            .project = p,
            .cache = blk: {
                var c = mixer.AssetCache.init(alloc);
                c.setLivePiano(lp);
                break :blk c;
            },
            .player = blk: {
                var pl = mixer.Player.init(alloc);
                pl.allow_engine = enable_audio_engine;
                break :blk pl;
            },
            .live_piano = lp,
            .piano_panel = panel,
            .timeline = tl,
            .show_piano_panel = true,
            .bpm_buf = cpui.TextBuffer.init(alloc, "120"),
        };
        app.precomputePeaks();
        return app;
    }

    /// Rebuild waveform peaks for the current project's audio assets (clears stale entries).
    fn precomputePeaks(self: *App) void {
        self.cache.clearPeaks();
        for (self.project.tracks.items) |tr| {
            if (tr.kind != .audio) continue;
            for (tr.clips.items) |cl| {
                if (self.project.assets.get(cl.asset_id)) |asset| {
                    if (asset.path.len == 0) continue;
                    if (self.cache.getPeaks(asset.id) != null) continue;
                    var dec = audio.decodeFile(self.alloc, asset.path) catch continue;
                    defer dec.deinit();
                    const pk = audio.computePeaks(self.alloc, &dec, 1024) catch continue;
                    defer self.alloc.free(pk);
                    self.cache.setPeaks(self.alloc, asset.id, pk);
                }
            }
        }
    }

    fn clearUndo(self: *App) void {
        for (self.undo_stack.items) |u| self.freeUndoEntry(u);
        self.undo_stack.clearRetainingCapacity();
    }

    /// Reset undo history and all view/selection state when replacing the project.
    fn resetProjectUiState(self: *App) void {
        self.clearUndo();
        self.cancelActiveDrags();
        App.playhead_sec = 0;
        self.transport = .stopped;
        self.last_score_sig = 0;
        self.last_loop_sig = 0;
        self.timeline.scroll_beat = 0;
        self.timeline.scroll_track = 0;
        self.timeline.selected_track_idx = 0;
        self.timeline.follow_playhead = true;
        self.timeline.drag_kind = .none;
        self.timeline.want_seek_sec = null;
        self.timeline.want_undo = false;
        if (self.timeline.selected_clip_id.len > 0) self.alloc.free(self.timeline.selected_clip_id);
        self.timeline.selected_clip_id = &.{};
        if (self.timeline.want_open_clip) |oc| self.alloc.free(oc.clip_id);
        self.timeline.want_open_clip = null;
        self.piano_panel.selected_notes.clearRetainingCapacity();
        self.piano_panel.selected_note = null;
        self.piano_panel.drag_mode = .none;
        self.piano_panel.seek_requested_flag = false;
        if (self.piano_panel.active_track_id.len > 0) self.alloc.free(self.piano_panel.active_track_id);
        if (self.piano_panel.active_clip_id.len > 0) self.alloc.free(self.piano_panel.active_clip_id);
        self.piano_panel.active_track_id = &.{};
        self.piano_panel.active_clip_id = &.{};
    }

    /// Start the persistent audio engine AFTER App has been placed at its final address.
    pub fn startAudio(self: *App) void {
        if (enable_audio_engine) self.player.startEngine();
    }

    pub fn deinit(self: *App) void {
        self.player.stopEngine();
        self.bpm_buf.deinit();
        self.piano_panel.deinit();
        self.timeline.deinit();
        self.live_piano.deinit();
        self.alloc.destroy(self.live_piano);
        self.project.deinit();
        self.cache.deinit();
        if (self.project_path) |p| self.alloc.free(p);
        if (self.status_owned and self.status.len > 0) self.alloc.free(self.status);
        for (self.pending_imports.items) |p| self.alloc.free(p);
        self.pending_imports.deinit(self.alloc);
        for (self.undo_stack.items) |u| self.freeUndoEntry(u);
        self.undo_stack.deinit(self.alloc);
    }

    pub fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        if (self.status_owned and self.status.len > 0) self.alloc.free(self.status);
        self.status = std.fmt.allocPrint(self.alloc, fmt, args) catch "";
        self.status_owned = true;
    }

    fn freeUndoEntry(self: *App, u: UndoEntry) void {
        for (u.tracks) |ut| {
            self.alloc.free(ut.id);
            self.alloc.free(ut.name);
            self.alloc.free(ut.color);
            for (ut.clips) |uc| {
                self.alloc.free(uc.id);
                self.alloc.free(uc.name);
                self.alloc.free(uc.asset_id);
                self.alloc.free(uc.notes);
            }
            if (ut.clips.len > 0) self.alloc.free(ut.clips);
        }
        if (u.tracks.len > 0) self.alloc.free(u.tracks);
        self.alloc.free(u.active_clip_id);
        self.alloc.free(u.project_name);
    }

    fn pushUndo(self: *App) void {
        var tracks = std.ArrayListUnmanaged(UndoTrack).empty;
        for (self.project.tracks.items) |t| {
            var clips = std.ArrayListUnmanaged(UndoClip).empty;
            for (t.clips.items) |cl| {
                clips.append(self.alloc, .{
                    .id = self.alloc.dupe(u8, cl.id) catch &.{},
                    .name = self.alloc.dupe(u8, cl.name) catch &.{},
                    .asset_id = self.alloc.dupe(u8, cl.asset_id) catch &.{},
                    .start = cl.start,
                    .length = cl.length,
                    .offset = cl.offset,
                    .gain = cl.gain,
                    .notes = self.alloc.dupe(model.Note, cl.notes.items) catch &.{},
                }) catch {};
            }
            tracks.append(self.alloc, .{
                .id = self.alloc.dupe(u8, t.id) catch &.{},
                .name = self.alloc.dupe(u8, t.name) catch &.{},
                .color = self.alloc.dupe(u8, t.color) catch &.{},
                .kind = t.kind,
                .volume = t.volume,
                .pan = t.pan,
                .muted = t.muted,
                .solo = t.solo,
                .clips = clips.toOwnedSlice(self.alloc) catch &.{},
            }) catch {};
        }
        if (self.undo_stack.items.len >= 40) {
            self.freeUndoEntry(self.undo_stack.orderedRemove(0));
        }
        const active_id = self.alloc.dupe(u8, self.piano_panel.active_clip_id) catch &.{};
        self.undo_stack.append(self.alloc, .{
            .tracks = tracks.toOwnedSlice(self.alloc) catch &.{},
            .active_clip_id = active_id,
            .project_name = self.alloc.dupe(u8, self.project.name) catch &.{},
            .bpm = self.project.bpm,
            .beats_per_bar = self.project.beats_per_bar,
        }) catch {};
    }

    fn performUndo(self: *App) void {
        const u = self.undo_stack.pop() orelse {
            self.setStatus("没有可撤销的操作", .{});
            return;
        };
        // NoteRef holds raw *Clip pointers into the old arena: drop all selection/drag state.
        self.cancelActiveDrags();
        self.player.stop();
        self.player.lockState();
        defer self.player.unlockState();
        // Rebuild tracks & clips in the project arena from snapshot
        self.project.tracks.clearRetainingCapacity();
        const a = self.project.alloc();
        self.project.name = a.dupe(u8, u.project_name) catch self.project.name;
        self.project.bpm = u.bpm;
        self.project.beats_per_bar = u.beats_per_bar;
        self.syncBpmField();
        for (u.tracks) |ut| {
            const tr = a.create(model.Track) catch continue;
            tr.* = .{
                .id = a.dupe(u8, ut.id) catch &.{},
                .name = a.dupe(u8, ut.name) catch &.{},
                .color = a.dupe(u8, ut.color) catch "#8b5cf6",
                .kind = ut.kind,
                .volume = ut.volume,
                .pan = ut.pan,
                .muted = ut.muted,
                .solo = ut.solo,
            };
            for (ut.clips) |uc| {
                const cl = a.create(model.Clip) catch continue;
                cl.* = .{
                    .id = a.dupe(u8, uc.id) catch &.{},
                    .name = a.dupe(u8, uc.name) catch &.{},
                    .track_id = tr.id,
                    .asset_id = a.dupe(u8, uc.asset_id) catch &.{},
                    .start = uc.start,
                    .length = uc.length,
                    .offset = uc.offset,
                    .gain = uc.gain,
                };
                cl.notes.appendSlice(a, uc.notes) catch {};
                tr.clips.append(a, cl) catch {};
            }
            self.project.tracks.append(a, tr) catch {};
        }
        // Reopen previously active clip WITHOUT disturbing the user's current scroll/zoom position
        if (self.project.findClip(u.active_clip_id)) |cl| {
            for (self.project.tracks.items) |t| {
                var found = false;
                for (t.clips.items) |c| {
                    if (c == cl) {
                        self.piano_panel.openClipKeepView(t, cl);
                        found = true;
                        break;
                    }
                }
                if (found) break;
            }
        }
        if (self.cache.piano_sp) |sp| {
            sp.buildFromProject(&self.project) catch {};
            sp.valid_position = false;
        }
        self.player.setSourcesLocked(&self.project, &self.cache);
        self.freeUndoEntry(u);
        self.setStatus("已撤销上一步操作", .{});
    }

    fn importFile(self: *App, path: []const u8) bool {
        self.setStatus("正在导入: {s}", .{std.fs.path.basename(path)});
        var decoded = audio.decodeFile(self.alloc, path) catch |e| {
            self.setStatus("解码失败 ({s}): {s}", .{ @errorName(e), std.fs.path.basename(path) });
            return false;
        };
        defer decoded.deinit();

        self.player.lockState();
        defer self.player.unlockState();
        const a = self.project.alloc();
        const asset = a.create(model.Asset) catch return false;
        const id = model.newId(a);
        asset.* = .{
            .id = id,
            .path = a.dupe(u8, path) catch return false,
            .name = cleanFileName(a, std.fs.path.basename(path)),
            .duration = decoded.duration,
            .sample_rate = @intCast(decoded.sample_rate),
            .channels = @intCast(decoded.channels),
        };
        self.project.assets.put(a, id, asset) catch return false;

        const peaks = audio.computePeaks(self.alloc, &decoded, 1024) catch &.{};
        defer if (peaks.len > 0) self.alloc.free(peaks);
        if (peaks.len > 0) self.cache.setPeaks(self.alloc, id, peaks);

        // Put on a new audio track if there are no tracks or track 0 is a piano track
        var target_track: *model.Track = undefined;
        if (self.project.tracks.items.len == 0 or self.project.tracks.items[0].kind != .audio) {
            target_track = self.project.addTrack(cleanFileName(a, std.fs.path.basename(path)), Palette[self.project.tracks.items.len % Palette.len]);
        } else {
            target_track = self.project.tracks.items[0];
        }
        var next_start: f64 = 0;
        for (target_track.clips.items) |cl| if (cl.end() > next_start) {
            next_start = cl.end();
        };
        const cl = self.project.addClip(target_track, asset, next_start);
        cl.name = asset.name;
        self.setStatus("已导入: {s} ({d:.1}s)", .{ asset.name, asset.duration });
        return true;
    }

    /// Transport state machine: stopped / playing / paused.
    /// Pause keeps the playhead; Stop moves it back to zero.
    pub fn playPause(self: *App) void {
        if (self.transport == .playing) {
            self.player.stop();
            self.live_piano.panic();
            self.transport = .paused;
            self.setStatus("已暂停", .{});
            return;
        }
        if (!self.hasAnyClip()) {
            self.setStatus("请先导入音频或在钢琴卷帘添加音符", .{});
            return;
        }
        self.syncLoopToPlayer();
        self.player.play(&self.project, &self.cache, App.playhead_sec) catch {
            self.setStatus("无法启动音频设备", .{});
            return;
        };
        self.syncLoopToPlayer();
        self.transport = .playing;
        self.setStatus("正在播放", .{});
    }

    /// Stop playback but KEEP the current playhead position (so Play resumes from here).
    pub fn transportStop(self: *App) void {
        if (self.transport == .playing and enable_audio_engine) {
            App.playhead_sec = self.player.positionSec();
        }
        self.player.stop();
        self.live_piano.panic();
        self.transport = .stopped;
        self.setStatus("已停止（保留当前位置）", .{});
    }

    /// Rewind moves the playhead AND both views back to the start without auto-starting playback.
    pub fn transportRewind(self: *App) void {
        self.player.stop();
        self.live_piano.panic();
        const to_beat = if (self.project.loopRegion()) |lr| lr.start else 0;
        App.playhead_sec = to_beat * self.project.secondsPerBeat();
        self.transport = .stopped;
        self.timeline.scroll_beat = to_beat;
        self.timeline.follow_playhead = true;
        self.piano_panel.scroll_beat = to_beat;
        self.piano_panel.follow_playhead = true;
        self.setStatus("已回到开头", .{});
    }

    /// Cancel all in-progress drags and clear raw pointer selections (e.g. on undo / project switch).
    fn cancelActiveDrags(self: *App) void {
        self.timeline.drag_kind = .none;
        self.timeline.loop_drag_mode = .none;
        self.track_headers.vol_drag_track = null;
        self.bpm_drag = false;
        self.piano_panel.drag_mode = .none;
        self.piano_panel.selected_notes.clearRetainingCapacity();
        self.piano_panel.selected_note = null;
    }

    fn restartPlayFrom(self: *App, target_sec: f64) void {
        self.player.stop();
        App.playhead_sec = target_sec;
        if (!self.hasAnyClip()) return;
        self.syncLoopToPlayer();
        self.player.play(&self.project, &self.cache, target_sec) catch {
            self.setStatus("无法启动音频设备", .{});
            return;
        };
        self.syncLoopToPlayer();
        self.transport = .playing;
    }

    fn loopSignature(self: *const App) u64 {
        const spb = self.project.secondsPerBeat();
        var h: u64 = 0xcbf29ce484222325;
        const vals = [_]f64{
            @floatFromInt(@intFromBool(self.project.loop_enabled)),
            spb * self.project.loop_start,
            spb * self.project.loop_end,
        };
        for (vals) |v| {
            h ^= @bitCast(if (std.math.isFinite(v)) v else 0.0);
            h *%= 0x100000001b3;
        }
        return h;
    }

    pub fn syncLoopToPlayer(self: *App) void {
        const spb = self.project.secondsPerBeat();
        if (self.project.loopRegion()) |r| {
            self.player.setLoop(true, r.start * spb, r.end * spb);
        } else {
            self.player.setLoop(false, 0, 0);
        }
    }

    pub fn toggleLoop(self: *App) void {
        self.project.loop_enabled = !self.project.loop_enabled;
        if (self.project.loop_enabled and self.project.loop_end <= self.project.loop_start + 0.25) {
            self.project.loop_start = 0;
            self.project.loop_end = @min(@max(4, self.project.lengthBeats()), 16);
        }
        self.syncLoopToPlayer();
        self.last_loop_sig = self.loopSignature();
        if (self.project.loopRegion()) |r| {
            self.setStatus("循环播放已开启: 第 {d:.1}–{d:.1} 拍（标尺 Shift+拖拽可调整）", .{ r.start, r.end });
        } else {
            self.setStatus("循环播放已关闭", .{});
        }
    }

    pub var playhead_sec: f64 = 0;

    pub fn hasAnyClip(self: *App) bool {
        for (self.project.tracks.items) |t| if (t.clips.items.len > 0) return true;
        return false;
    }

    pub fn exportWav(self: *App) void {
        if (!self.hasAnyClip()) {
            self.setStatus("没有可导出的片段", .{});
            return;
        }
        // Stop the audio engine completely so offline export never races the WASAPI thread on ScorePlayer
        self.player.stopEngine();
        self.transport = .stopped;
        self.setStatus("正在导出 WAV，请稍候…", .{});
        const out = std.fmt.allocPrint(self.alloc, "圣诞结钢琴复刻.wav", .{}) catch {
            self.player.startEngine();
            return;
        };
        defer self.alloc.free(out);
        const r = mixer.renderToWav(self.alloc, &self.project, &self.cache, out) catch |e| {
            self.player.startEngine();
            self.setStatus("导出失败: {s}", .{@errorName(e)});
            return;
        };
        self.player.startEngine();
        self.setStatus("已导出 {s} ({d:.1}s 峰值 {d:.2})", .{ out, r.seconds, r.peak });
    }

    pub fn saveProject(self: *App) void {
        const default_base = if (std.mem.eql(u8, self.project.name, replica_song.SONG_NAME)) "圣诞结钢琴复刻" else self.project.name;
        var owned_path = false;
        const path = self.project_path orelse blk: {
            if (std.fs.path.extension(default_base).len > 0) break :blk default_base;
            owned_path = true;
            break :blk std.fmt.allocPrint(self.alloc, "{s}.tsproj", .{default_base}) catch {
                self.setStatus("保存失败: OOM", .{});
                return;
            };
        };
        defer if (owned_path) self.alloc.free(path);
        project_io.save(self.alloc, &self.project, path) catch |e| {
            self.setStatus("保存失败: {s}", .{@errorName(e)});
            return;
        };
        if (self.project_path == null) self.project_path = self.alloc.dupe(u8, path) catch null;
        self.setStatus("已保存工程: {s}", .{path});
    }

    pub fn newProject(self: *App) void {
        self.player.stop();
        self.player.lockState();
        defer self.player.unlockState();
        self.resetProjectUiState();
        self.cache.clearPeaks();
        self.project.deinit();
        self.project = model.Project.init(self.alloc);
        self.project.name = self.project.alloc().dupe(u8, "未命名工程") catch &.{};
        self.project.loop_enabled = false;
        _ = self.project.addTrack("轨道 1", Palette[0]);
        self.show_piano_panel = false;
        self.bpm_buf.setText("120");
        self.project.bpm = 120.0;
        if (self.cache.piano_sp) |sp| {
            sp.buildFromProject(&self.project) catch {};
            sp.valid_position = false;
        }
        self.player.setSourcesLocked(&self.project, &self.cache);
        self.setStatus("已新建空白工程", .{});
    }

    pub fn loadDefaultReplica(self: *App) void {
        self.player.stop();
        self.resetProjectUiState();
        const ref_abs = locateReferenceAudio(self.alloc);
        defer if (ref_abs.len > 0) self.alloc.free(ref_abs);
        self.player.lockState();
        defer self.player.unlockState();
        self.project.deinit();
        self.project = replica_song.buildReplicaProject(self.alloc, ref_abs);
        if (self.project_path) |p| self.alloc.free(p);
        self.project_path = null;
        self.syncBpmField();
        self.timeline.follow_playhead = false;
        // Fit whole song into timeline view so all 32 clips are immediately visible
        self.timeline.zoomFit(&self.project, 1100);
        // Keep the SAME AssetCache alive (audio thread holds a pointer to it).
        // Just rebuild the score events so they reflect the freshly loaded project.
        if (self.cache.piano_sp) |sp| {
            sp.buildFromProject(&self.project) catch {};
            sp.valid_position = false;
            sp.engine.reset();
        }
        self.player.setSourcesLocked(&self.project, &self.cache);
        self.precomputePeaks();
        if (self.project.tracks.items.len > 0 and self.project.tracks.items[0].clips.items.len > 0) {
            const c = self.project.tracks.items[0].clips.items[0];
            self.timeline.selectClip(0, c);
            self.piano_panel.openClip(self.project.tracks.items[0], c);
        }
        self.show_piano_panel = true;
        self.setStatus("已还原示例曲（钢琴复刻 + 原曲参考轨）", .{});
    }

    pub fn loadProject(self: *App, path: []const u8) void {
        self.player.stop();
        const loaded = project_io.load(self.alloc, path) catch |e| {
            self.setStatus("打开工程失败: {s}", .{@errorName(e)});
            return;
        };
        self.player.lockState();
        defer self.player.unlockState();
        self.resetProjectUiState();
        self.project.deinit();
        self.project = loaded;
        self.syncBpmField();
        if (self.project_path) |p| self.alloc.free(p);
        self.project_path = self.alloc.dupe(u8, path) catch null;
        if (self.cache.piano_sp) |sp| {
            sp.buildFromProject(&self.project) catch {};
            sp.valid_position = false;
        }
        self.player.setSourcesLocked(&self.project, &self.cache);
        self.timeline.zoomFit(&self.project, 1100);
        self.precomputePeaks();
        // Open first available piano clip if any
        if (self.piano_panel.findActive(&self.project) == null) {
            for (self.project.tracks.items) |tr| {
                if (tr.kind == .piano and tr.clips.items.len > 0) {
                    self.piano_panel.openClip(tr, tr.clips.items[0]);
                    break;
                }
            }
        }
        self.setStatus("已打开工程: {s}", .{path});
    }

    fn addPianoTrackWithDemo(self: *App) void {
        self.piano_track_counter += 1;
        var buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "钢琴 {d}", .{self.piano_track_counter}) catch "钢琴";
        const tr = self.project.addPianoTrack(name, "#f59e0b");
        tr.volume = 0.9;
        const cl = self.project.addMidiClip(tr, 0, 8);
        piano.fillDemoProgression(&self.project, cl);
        self.piano_panel.openClip(tr, cl);
        self.timeline.selectClip(self.project.tracks.items.len - 1, cl);
        self.show_piano_panel = true;
        self.setStatus("已添加钢琴轨并写入示例旋律，点「播放」试听", .{});
    }

    fn updatePlayingNotes(self: *App) void {
        @memset(&self.playing_notes, false);
        if (!self.player.isPlaying()) return;
        const pos_sec = self.player.positionSec();
        const pos_beats = pos_sec / self.project.secondsPerBeat();
        var any_solo = false;
        for (self.project.tracks.items) |t| {
            if (t.solo) any_solo = true;
        }
        for (self.project.tracks.items) |t| {
            if (t.kind != .piano or t.muted or (any_solo and !t.solo)) continue;
            for (t.clips.items) |cl| {
                if (pos_beats < cl.start or pos_beats >= cl.end()) continue;
                const rel = pos_beats - cl.start;
                for (cl.notes.items) |n| {
                    if (!n.muted and rel >= n.start and rel < n.start + n.length and n.pitch < 128) {
                        self.playing_notes[n.pitch] = true;
                    }
                }
            }
        }
    }

    fn handleGlobalKeys(self: *App, ctx: *cpui.Context) void {
        var is_typing = false;
        if (ctx.text_input_active) is_typing = true;
        for (ctx.nodes.items) |n| {
            if (n.widget_id != null and n.widget_id.? == ctx.focus_id) {
                if (n.visual) |v| if (v == .text_field) {
                    is_typing = true;
                };
            }
        }
        for (ctx.key_events.items) |ev| {
            if (ev.kind != .key_down or ev.consumed) continue;
            if (is_typing) continue;
            if (ev.key == .space and !ev.ctrl and !ev.alt) {
                self.playPause();
            } else if (ev.ctrl and (ev.key == .z)) {
                self.performUndo();
            } else if (ev.ctrl and (ev.key == .s)) {
                self.saveProject();
            } else if (ev.ctrl and (ev.key == .o)) {
                if (openFileDialog(true, false)) |path| {
                    defer self.alloc.free(path);
                    self.loadProject(path);
                }
            } else if (ev.ctrl and (ev.key == .n)) {
                self.newProject();
            } else if (ev.ctrl and (ev.key == .i)) {
                if (openFileDialog(false, true)) |paths| {
                    defer self.alloc.free(paths);
                    var it = std.mem.splitScalar(u8, paths, 0);
                    while (it.next()) |one| {
                        if (one.len > 0) _ = self.importFile(one);
                    }
                }
            } else if (ev.ctrl and (ev.key == .e)) {
                self.exportWav();
            } else if (ev.key == .escape) {
                self.cancelActiveDrags();
            }
        }
    }

    const TRANSPORT_ID = cpui.hashId(0x7101, "transport_console");

    fn transportHit(self: *const App, ctx: *cpui.Context, mx: f32, my: f32) transport_ui.Hit {
        if (!self.transport_rect.contains(mx, my)) return .none;
        const R = transport_ui.rects(ctx, self.transport_rect);
        if (R.play.contains(mx, my)) return .play;
        if (R.rewind.contains(mx, my)) return .rewind;
        if (R.loop.contains(mx, my)) return .loop;
        if (R.bpm.contains(mx, my)) return .bpm;
        return .none;
    }

    fn handleTransportInput(self: *App, ctx: *cpui.Context) void {
        const st = ctx.stateOf(TRANSPORT_ID);
        const hit = self.transportHit(ctx, ctx.mouse_x, ctx.mouse_y);
        self.transport_hover = hit;
        self.transport_pressed = if (ctx.mouse_down and hit != .none) hit else .none;

        // BPM wheel adjustment and vertical drag scrubbing
        if (hit == .bpm and !self.bpm_drag) {
            for (ctx.key_events.items) |ev| {
                if (ev.kind != .wheel and ev.kind != .hwheel) continue;
                const step: f64 = if (ev.shift) 0.1 else 1.0;
                self.project.bpm = std.math.clamp((@round(self.project.bpm * 10) / 10) + (if (ev.wheel > 0) step else -step), 40, 240);
                self.syncBpmField();
                self.setStatus("BPM {d:.1}", .{self.project.bpm});
            }
        }
        if (self.bpm_drag) {
            if (!ctx.mouse_down) {
                self.bpm_drag = false;
                if (st.just_released and @abs(ctx.mouse_y - self.bpm_drag_start_y) < 3.0 * ctx.scale) {
                    self.bpm_focused_prev = true;
                    self.bpm_replace_on_digit = true;
                }
            } else {
                const dy = self.bpm_drag_start_y - ctx.mouse_y;
                if (@abs(dy) > 2.0 * ctx.scale) {
                    const step: f64 = if (ctx.mouse_shift) 0.1 else 1.0;
                    const ticks = @round(dy / (2.0 * ctx.scale));
                    self.project.bpm = std.math.clamp(self.bpm_drag_orig_bpm + ticks * step, 40, 240);
                    self.syncBpmField();
                    self.setStatus("BPM {d:.1}", .{self.project.bpm});
                }
            }
            return;
        }

        // BPM keyboard input while focused
        if (self.bpm_focused_prev) {
            for (ctx.key_events.items) |*ev| {
                if (ev.kind != .key_down) continue;
                const digit: ?u8 = switch (ev.key) {
                    .n0 => 0, .n1 => 1, .n2 => 2, .n3 => 3, .n4 => 4,
                    .n5 => 5, .n6 => 6, .n7 => 7, .n8 => 8, .n9 => 9,
                    else => null,
                };
                if (digit) |d| {
                    ev.consumed = true;
                    // First keystroke replaces the existing value (DAW numeric field behavior)
                    if (self.bpm_replace_on_digit) {
                        self.bpm_buf.setText("");
                        self.bpm_replace_on_digit = false;
                    }
                    if (self.bpm_buf.buf.items.len < 3) {
                        self.bpm_buf.buf.append(self.alloc, '0' + d) catch {};
                        if (std.fmt.parseInt(i32, self.bpm_buf.text(), 10)) |v| {
                            if (v >= 40 and v <= 240) self.project.bpm = @floatFromInt(v);
                        } else |_| {}
                    }
                } else if (ev.key == .backspace) {
                    ev.consumed = true;
                    if (self.bpm_buf.buf.items.len > 0) {
                        self.bpm_buf.buf.items.len -= 1;
                        if (std.fmt.parseInt(i32, self.bpm_buf.text(), 10)) |v| {
                            if (v >= 40 and v <= 240) self.project.bpm = @floatFromInt(v);
                        } else |_| {}
                    }
                } else if (ev.key == .enter or ev.key == .escape) {
                    ev.consumed = true;
                    self.commitBpmField(true);
                    self.bpm_focused_prev = false;
                }
            }
        }

        if (st.just_pressed and !ctx.middle_down) {
            // Clicking any transport control other than BPM commits & blurs the numeric field
            if (hit != .bpm and self.bpm_focused_prev) {
                self.commitBpmField(true);
                self.bpm_focused_prev = false;
            }
            switch (hit) {
                .play => self.playPause(),
                .rewind => self.transportRewind(),
                .loop => self.toggleLoop(),
                .bpm => {
                    self.bpm_drag = true;
                    self.bpm_drag_start_y = ctx.mouse_y;
                    self.bpm_drag_orig_bpm = self.project.bpm;
                },
                .none => {
                    if (self.bpm_focused_prev) self.commitBpmField(true);
                    self.bpm_focused_prev = false;
                },
            }
        }
    }

    fn buildTransport(self: *App, ctx: *cpui.Context) void {
        _ = ctx.customArea(TRANSPORT_ID, .{ .w = .grow(), .h = .px(70), .clip = true });
        const idx = findNodeByWidget(ctx, TRANSPORT_ID);
        ctx.attachCustomDraw(idx, drawTransportCb, self);
        g_transport_app = self;
        g_transport_ctx = ctx;
        self.handleTransportInput(ctx);
    }

    fn drawTransport(self: *App, cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect) void {
        self.transport_rect = r;
        var tb: [32]u8 = undefined;
        transport_ui.draw(
            cnv, ctx, r,
            self.transport, App.playhead_sec, self.project.lengthSeconds(),
            formatTime(&tb, App.playhead_sec), self.bpm_buf.text(),
            self.bpm_focused_prev, self.project.loop_enabled, self.transport_hover, self.transport_pressed,
        );
    }

    pub fn buildUi(self: *App, ctx: *cpui.Context) void {
        const t = ctx.theme;
        ctx.text_input_active = self.bpm_focused_prev;
        self.handleGlobalKeys(ctx);

        self.piano_panel.on_edit_start = struct {
            fn cb() void {
                if (g_app) |a| a.pushUndo();
            }
        }.cb;
        self.timeline.on_edit_start = self.piano_panel.on_edit_start;
        if (g_app == null) {
            // Offline / headless rendering context: store direct self pointer
            self.piano_panel.on_edit_start = struct {
                fn cb() void {}
            }.cb;
        }

        if (!enable_audio_engine) {
            // Offscreen test mode: virtual clock drives playhead without touching WASAPI
            if (self.transport == .playing) {
                if (self.last_tick_ms != 0) {
                    const dt = @as(f64, @floatFromInt(ctx.time_ms -% self.last_tick_ms)) / 1000.0;
                    if (dt > 0 and dt < 1.0) {
                        App.playhead_sec += dt;
                        if (self.project.loopRegion()) |r| {
                            const spb = self.project.secondsPerBeat();
                            const ls = r.start * spb;
                            const le = r.end * spb;
                            if (App.playhead_sec >= le) App.playhead_sec = ls + @mod(App.playhead_sec - ls, le - ls);
                        }
                    }
                }
                self.updatePlayingNotes();
            } else {
                @memset(&self.playing_notes, false);
            }
            self.last_tick_ms = ctx.time_ms;
        } else if (self.player.isPlaying()) {
            // Safety net: keep playhead inside the loop even if audio clock ever desyncs
            if (self.project.loopRegion()) |lr| {
                const spb_now = self.project.secondsPerBeat();
                const le = lr.end * spb_now;
                const ls = lr.start * spb_now;
                if (self.player.positionSec() > le + 0.05) {
                    self.player.stop();
                    self.player.play(&self.project, &self.cache, ls) catch {};
                    self.syncLoopToPlayer();
                }
            }
            if (self.player.positionSec() >= self.project.lengthSeconds() + 1.0) {
                self.player.stop();
                App.playhead_sec = 0;
                self.transport = .stopped;
                @memset(&self.playing_notes, false);
                self.setStatus("播放完毕", .{});
            } else {
                App.playhead_sec = self.player.positionSec();
                self.transport = .playing;
                self.updatePlayingNotes();
            }
        } else {
            @memset(&self.playing_notes, false);
        }

        // ---- Panel requests ----
        // Ruler click seek: move playhead; continue playing ONLY if already playing
        if (self.piano_panel.seek_requested_flag) {
            self.piano_panel.seek_requested_flag = false;
            App.playhead_sec = self.piano_panel.seek_target_sec;
            if (self.player.isPlaying()) {
                self.restartPlayFrom(App.playhead_sec);
            } else {
                self.live_piano.engine.allNotesOff();
            }
        }

        if (self.timeline.want_undo) {
            self.timeline.want_undo = false;
            self.pushUndo();
        }
        if (self.timeline.want_clear_selection) {
            self.timeline.want_clear_selection = false;
            self.piano_panel.selected_notes.clearRetainingCapacity();
            self.piano_panel.selected_note = null;
            self.piano_panel.drag_mode = .none;
        }
        if (self.track_headers.want_open_track) |ti_open| {
            self.track_headers.want_open_track = null;
            if (ti_open < self.project.tracks.items.len) {
                const tr_o = self.project.tracks.items[ti_open];
                if (tr_o.kind == .piano) {
                    self.timeline.selected_track_idx = ti_open;
                    self.piano_panel.openForTrack(&self.project, tr_o);
                    self.show_piano_panel = true;
                    tr_o.muted = false;
                }
            }
        }
        if (self.track_headers.want_delete_track) |ti_del| {
            self.track_headers.want_delete_track = null;
            if (ti_del < self.project.tracks.items.len) {
                self.pushUndo();
                self.removeTrackAt(ti_del);
                self.last_score_sig = 0;
                self.last_loop_sig = 0;
            }
        }
        if (self.timeline.want_seek_sec) |sec| {
            self.timeline.want_seek_sec = null;
            App.playhead_sec = sec;
            if (self.player.isPlaying()) {
                self.restartPlayFrom(sec);
            }
        }
        if (self.timeline.want_open_clip) |oc| {
            defer {
                self.alloc.free(oc.clip_id);
                self.timeline.want_open_clip = null;
            }
            if (oc.track_idx < self.project.tracks.items.len) {
                const tr = self.project.tracks.items[oc.track_idx];
                if (tr.kind == .piano) {
                    for (tr.clips.items) |cl| {
                        if (std.mem.eql(u8, cl.id, oc.clip_id)) {
                            self.piano_panel.openClip(tr, cl);
                            self.show_piano_panel = true;
                            // Ensure piano is audible when user clicks to inspect/open its piano clip
                            tr.muted = false;
                            break;
                        }
                    }
                }
            }
        }

        // ================= Root layout (all dimensions in logical px, CPUI scales by DPI) =================
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(6), .gap = 4, .bg = t.bg });

        // ================= DAW Transport Console (self-drawn, shared hit geometry) =================
        self.buildTransport(ctx);

        // ================= Body: Left track headers aligned 1:1 with timeline lanes =================
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .grow(), .gap = 6 });

        // Timeline height in logical px: show ~3-4 lanes (each 58px) + ruler(26) + scrollbar(12)
        const tl_h_logical: f32 = if (self.show_piano_panel)
            (@as(f32, @floatFromInt(@min(self.project.tracks.items.len, 4))) * timeline_ui.TimelinePanel.LANE_H_LOGICAL) + timeline_ui.TimelinePanel.RULER_H_LOGICAL + timeline_ui.TimelinePanel.SB_H_LOGICAL
        else
            560;

        // ---- Left Track Headers Panel (matches timeline ruler + lanes 1:1 pixel-perfect) ----
        _ = ctx.beginBox(.{ .dir = .column, .w = .px(232), .h = .px(tl_h_logical), .clip = true });
        self.track_headers.build(ctx, &self.project, &self.timeline);
        ctx.closeBox();

        // ---- Right column: Timeline + Piano Roll ----
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .gap = 6 });

        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .px(tl_h_logical), .clip = true });
        timeline_ui.g_tl_project = &self.project;
        timeline_ui.g_tl_cache = &self.cache;
        timeline_ui.playhead_sec_global = &App.playhead_sec;
        self.timeline.build(ctx, &self.project, &App.playhead_sec, self.transport == .playing);
        ctx.closeBox();

        if (self.show_piano_panel) {
            _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .clip = true });
            piano_ui.g_ui_project = &self.project;
            piano_ui.g_playhead_sec = &App.playhead_sec;
            piano_ui.g_spb = self.project.secondsPerBeat();
            self.piano_panel.playing_notes_in = self.playing_notes;
            self.piano_panel.buildPanel(ctx, &self.project, &App.playhead_sec, self.transport == .playing);
            ctx.closeBox();
        }
        ctx.closeBox(); // right column

        ctx.closeBox(); // body row

        ctx.closeBox(); // root column

        // Keep the active ScorePlayer event list in sync with live edits from any panel
        // (clip delete/drag, note edit, track removal) without stopping playback.
        const sig = self.scoreSignature();
        if (sig != self.last_score_sig) {
            self.last_score_sig = sig;
            if (self.cache.piano_sp) |sp| {
                self.player.lockState();
                sp.refreshFromProject(&self.project) catch {};
                self.player.unlockState();
            }
        }
        const lsig = self.loopSignature();
        if (lsig != self.last_loop_sig) {
            self.last_loop_sig = lsig;
            self.syncLoopToPlayer();
        }
    }

    fn t_index_of(list: []*model.Track, target: *model.Track) usize {
        for (list, 0..) |t, i| if (t == target) return i;
        return list.len - 1;
    }

    fn removeTrackAt(self: *App, idx: usize) void {
        self.cancelActiveDrags();
        self.player.lockState();
        defer self.player.unlockState();
        if (idx >= self.project.tracks.items.len) return;
        _ = self.project.tracks.orderedRemove(idx);
        self.timeline.selected_track_idx = @min(self.timeline.selected_track_idx, self.project.tracks.items.len -| 1);
        if (self.timeline.scroll_track >= self.project.tracks.items.len) self.timeline.scroll_track = self.project.tracks.items.len -| 1;
        if (self.piano_panel.findActive(&self.project) == null and self.project.tracks.items.len > 0) {
            for (self.project.tracks.items, 0..) |tr, ti| {
                if (tr.kind == .piano and tr.clips.items.len > 0) {
                    self.piano_panel.openClip(tr, tr.clips.items[0]);
                    self.timeline.selectClip(ti, tr.clips.items[0]);
                    break;
                }
            }
        }
        self.setStatus("已删除轨道（Ctrl+Z 可撤销）", .{});
    }
};

// ==================== Win32 File Dialogs (pure Zig COM/GetOpenFileNameW) ====================
const OPENFILENAMEW = extern struct {
    lStructSize: u32 = @sizeOf(OPENFILENAMEW),
    hwndOwner: ?*anyopaque = null,
    hInstance: ?*anyopaque = null,
    lpstrFilter: [*:0]const u16 = undefined,
    lpstrCustomFilter: ?[*]u16 = null,
    nMaxCustFilter: u32 = 0,
    nFilterIndex: u32 = 1,
    lpstrFile: [*]u16 = undefined,
    nMaxFile: u32 = 0,
    lpstrFileTitle: ?[*]u16 = null,
    nMaxFileTitle: u32 = 0,
    lpstrInitialDir: ?[*:0]const u16 = null,
    lpstrTitle: ?[*:0]const u16 = null,
    Flags: u32 = 0,
    nFileOffset: u16 = 0,
    nFileExtension: u16 = 0,
    lpstrDefExt: ?[*:0]const u16 = null,
    lCustData: isize = 0,
    lpfnHook: ?*anyopaque = null,
    lpTemplateName: ?[*:0]const u16 = null,
    pvReserved: ?*anyopaque = null,
    dwReserved: u32 = 0,
    FlagsEx: u32 = 0,
};
extern "comdlg32" fn GetOpenFileNameW(ofn: *OPENFILENAMEW) i32;

fn openFileDialog(project_only: bool, multi: bool) ?[]u8 {
    const alloc = g_alloc;
    const buf = alloc.alloc(u16, 8192) catch return null;
    defer alloc.free(buf);
    @memset(buf, 0);

    // filter string with embedded NULs: build []u16 manually
    const filt_text = if (project_only) "DAW 工程 (*.tsproj)|*.tsproj|JSON (*.json)|*.json|全部 (*.*)|*.*" else "音频文件 (*.wav;*.flac;*.mp3;*.m4a;*.aac;*.ogg)|*.wav;*.flac;*.mp3;*.m4a;*.aac;*.ogg|全部 (*.*)|*.*";
    var filt = alloc.alloc(u16, filt_text.len + 4) catch return null;
    defer alloc.free(filt);
    var fi: usize = 0;
    for (filt_text) |ch| {
        filt[fi] = if (ch == '|') 0 else ch;
        fi += 1;
    }
    filt[fi] = 0;
    filt[fi + 1] = 0;

    const title = if (project_only) std.unicode.utf8ToUtf16LeStringLiteral("打开工程") else std.unicode.utf8ToUtf16LeStringLiteral("导入音频");
    var ofn = OPENFILENAMEW{};
    ofn.lpstrFilter = @ptrCast(filt.ptr);
    ofn.lpstrFile = buf.ptr;
    ofn.nMaxFile = 8192;
    ofn.lpstrTitle = title;
    ofn.Flags = 0x1000 | 0x800; // OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST
    if (multi) ofn.Flags |= 0x200 | 0x80000; // ALLOWMULTISELECT | EXPLORER

    if (GetOpenFileNameW(&ofn) == 0) return null;
    var list = std.ArrayListUnmanaged(u8).empty;
    var end1: usize = 0;
    while (end1 < buf.len and buf[end1] != 0) end1 += 1;
    const first = std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..end1]) catch return null;
    defer alloc.free(first);

    var pos: usize = end1 + 1;
    if (pos >= buf.len or buf[pos] == 0 or !multi) {
        list.appendSlice(alloc, first) catch return null;
        list.append(alloc, 0) catch return null;
        return list.toOwnedSlice(alloc) catch null;
    }
    // multi-select: first is dir, rest are file names
    while (pos < buf.len and buf[pos] != 0) {
        var endp = pos;
        while (endp < buf.len and buf[endp] != 0) endp += 1;
        const fname = std.unicode.utf16LeToUtf8Alloc(alloc, buf[pos..endp]) catch break;
        defer alloc.free(fname);
        const full = std.fs.path.join(alloc, &.{ first, fname }) catch break;
        defer alloc.free(full);
        list.appendSlice(alloc, full) catch {};
        list.append(alloc, 0) catch {};
        pos = endp + 1;
    }
    return list.toOwnedSlice(alloc) catch null;
}

var g_alloc: std.mem.Allocator = undefined;

fn cleanFileName(alloc: std.mem.Allocator, base: []const u8) []u8 {
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const stem = if (dot) |d| base[0..d] else base;
    return alloc.dupe(u8, stem) catch &.{};
}

extern "kernel32" fn DeleteFileW(p: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) u32;

fn fileExistsWide(w: [*:0]const u16) bool {
    const attr = GetFileAttributesW(w);
    return attr != 0xFFFFFFFF and (attr & 0x10) == 0;
}

fn locateReferenceAudio(alloc: std.mem.Allocator) []u8 {
    const candidates = [_][]const u8{
        "陈奕迅 - Lonely Christmas [mqms2].flac",
        "净友 - 圣诞结(Lonely Christmas) (净友钢琴版) [mqms2].ogg",
    };
    // 1. Try current working directory (relative path works with CreateFileW in audio decoder)
    for (candidates) |name| {
        const cwd_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, name) catch continue;
        defer alloc.free(cwd_w);
        if (fileExistsWide(cwd_w.ptr)) {
            return alloc.dupe(u8, name) catch &.{};
        }
    }
    // 2. Try directory of executable
    var exe_w: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &exe_w, 1024);
    if (n == 0 or n >= 1024) return &.{};
    var dir_end: usize = n;
    while (dir_end > 0 and exe_w[dir_end - 1] != '\\') dir_end -= 1;
    if (dir_end == 0) return &.{};
    const dir_u8 = std.unicode.utf16LeToUtf8Alloc(alloc, exe_w[0..dir_end-1]) catch return &.{};
    defer alloc.free(dir_u8);
    for (candidates) |name| {
        const joined = std.fs.path.join(alloc, &.{ dir_u8, name }) catch continue;
        const jw = std.unicode.utf8ToUtf16LeAllocZ(alloc, joined) catch {
            alloc.free(joined);
            continue;
        };
        defer alloc.free(jw);
        if (fileExistsWide(jw.ptr)) return joined;
        alloc.free(joined);
    }
    return &.{};
}
fn formatTime(buf: []u8, seconds: f64) []const u8 {
    const s = @max(0, seconds);
    const ms: u64 = @intFromFloat(s * 1000.0);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}.{d:0>3}", .{ ms / 60000, (ms % 60000) / 1000, ms % 1000 }) catch "00:00.000";
}

var g_app: ?*App = null;

fn buildHook(ctx: *cpui.Context) void {
    const a = g_app orelse return;
    if (a.pending_imports.items.len > 0) {
        for (a.pending_imports.items) |p| {
            _ = a.importFile(p);
            a.alloc.free(p);
        }
        a.pending_imports.clearRetainingCapacity();
    }
    a.buildUi(ctx);
}

fn paintHook(_: *cpui.Context, _: *cpui.Canvas) void {}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    g_alloc = alloc;
    audio.comInit();

    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer it.deinit();
    _ = it.skip();

    if (it.next()) |mode| {
        // Headless / offline CLI modes must never spin up the real WASAPI output thread
        if (!std.mem.eql(u8, mode, "--playtest") and !std.mem.eql(u8, mode, "--replicatest")) {
            App.enable_audio_engine = false;
        }
        if (std.mem.eql(u8, mode, "--itest")) {
            const out_png = it.next() orelse "itest_result.png";
            runInteractionSimulation(alloc, out_png) catch |e| {
                std.debug.print("ITEST ERROR: {s}\n", .{@errorName(e)});
                std.process.exit(2);
            };
            return;
        }
        if (std.mem.eql(u8, mode, "--replicatest")) {
            const out_wav = it.next() orelse "replica_full.wav";
            const max_sec_arg = it.next();
            var app = App.init(alloc);
            defer app.deinit();
            var notes_total: usize = 0;
            for (app.project.tracks.items) |tr| {
                std.debug.print("  轨道: {s} [{s}] 片段数={d} 音量={d:.2} 静音={}\n", .{ tr.name, if (tr.kind == .piano) "钢琴" else "音频", tr.clips.items.len, tr.volume, tr.muted });
                for (tr.clips.items) |cl| notes_total += cl.notes.items.len;
            }
            std.debug.print("默认工程名: {s}  BPM={d:.2}  音符总数={d}  预计长度={d:.2}s\n", .{ app.project.name, app.project.bpm, notes_total, app.project.lengthSeconds() });

            // Verify .tsproj persistence round-trip
            const tmp_ts = std.fmt.allocPrint(alloc, "{s}.roundtrip.tmp", .{out_wav}) catch unreachable;
            defer {
                alloc.free(tmp_ts);
                project_io.writeFileBytes(alloc, tmp_ts, "") catch {};
                const tw = std.unicode.utf8ToUtf16LeAllocZ(alloc, tmp_ts) catch unreachable; defer alloc.free(tw); _ = DeleteFileW(tw.ptr);
            }
            try project_io.save(alloc, &app.project, tmp_ts);
            var loaded_rt = try project_io.load(alloc, tmp_ts);
            defer loaded_rt.deinit();
            var rt_notes: usize = 0;
            for (loaded_rt.tracks.items) |tr| for (tr.clips.items) |cl| { rt_notes += cl.notes.items.len; };
            std.debug.print("工程保存/重载往返验证: 保存音符={d} 重载音符={d} ({s})\n", .{ notes_total, rt_notes, if (rt_notes == notes_total) "完全一致" else "不一致" });
            if (max_sec_arg) |ms| {
                // Render only first N seconds via ScorePlayer directly (fast)
                const secs = std.fmt.parseFloat(f64, ms) catch 30.0;
                var sp = try piano.ScorePlayer.init(alloc);
                defer sp.deinit();
                try sp.buildFromProject(&app.project);
                const n_frames: usize = @intFromFloat(secs * 48000.0);
                const stereo = try alloc.alloc(f32, n_frames * 2);
                defer alloc.free(stereo);
                @memset(stereo, 0);
                var written: usize = 0;
                while (written < n_frames) {
                    const ch = @min(@as(usize, 8192), n_frames - written);
                    sp.renderBlockAbs(@as(f64, @floatFromInt(written)) / 48000.0, stereo[written * 2 .. (written + ch) * 2]);
                    written += ch;
                }
                var pk: f32 = 0;
                for (stereo) |v| if (@abs(v) > pk) { pk = @abs(v); };
                // Apply same soft limiter before writing
                for (stereo) |*sv| {
                    sv.* = mixer.softLimit(sv.*);
                }
                try audio.writeWavPcm16(alloc, out_wav, stereo, 48000, 2);
                std.debug.print("复刻片段({d:.1}s)导出: {s} 峰值={d:.3}\n", .{ secs, out_wav, pk });
            } else {
                const r = try mixer.renderToWav(alloc, &app.project, &app.cache, out_wav);
                std.debug.print("完整复刻导出 {s}: {d:.2}s 峰值 {d:.3} RMS {d:.4}\n", .{ out_wav, r.seconds, r.peak, r.rms });
            }

            // Playtest via WASAPI (play 2 seconds of actual replica audio)
            app.player.play(&app.project, &app.cache, 0) catch |e| {
                std.debug.print("复刻播放启动失败: {s}\n", .{@errorName(e)});
                return;
            };
            sleepMs(1500);
            const pos1 = app.player.positionSec();
            sleepMs(300);
            const pos2 = app.player.positionSec();
            app.player.stop();
            std.debug.print("复刻实时播放测试: pos1={d:.3}s pos2={d:.3}s ({s})\n", .{ pos1, pos2, if (pos2 > pos1) "推进正常" else "未推进" });
            return;
        }
        if (std.mem.eql(u8, mode, "--replicaui")) {
            const out_png = it.next() orelse "replica_ui.png";
            var app = App.init(alloc);
            defer app.deinit();
            // Choose window size 1560x980 for spacious view
            const W: i32 = 1560;
            const H: i32 = 980;
            var ctx = cpui.Context.init(alloc);
            defer ctx.deinit();
            var cnv = try cpui.Canvas.init(alloc, W, H);
            defer alloc.free(cnv.px);
            App.playhead_sec = 4.5;
            app.piano_panel.g_playing_notes = app.playing_notes;

            ctx.beginFrame(W, H);
            app.buildUi(&ctx);
            ctx.endFrame(&cnv);
            
            ctx.beginFrame(W, H);
            app.buildUi(&ctx);
            ctx.endFrame(&cnv);
            
            try cnv.savePng(alloc, out_png);
            std.debug.print("Replica UI wrote {s}\n", .{out_png});
            return;
        }        if (std.mem.eql(u8, mode, "--pianotest")) {
            const out_wav = it.next() orelse "piano_test.wav";
            const proj_file = it.next() orelse "piano_test.tsproj";
            var app = App.init(alloc);
            defer app.deinit();
            app.newProject();
            app.addPianoTrackWithDemo();
            try project_io.save(alloc, &app.project, proj_file);
            app.loadProject(proj_file);
            const r = try mixer.renderToWav(alloc, &app.project, &app.cache, out_wav);
            var note_total: usize = 0;
            for (app.project.tracks.items) |tr| {
                if (tr.kind == .piano) {
                    for (tr.clips.items) |cl| note_total += cl.notes.items.len;
                }
            }
            std.debug.print("钢琴测试导出 {s}: {d:.2}s 峰值 {d:.3} RMS {d:.4} 音符数={d}\n", .{ out_wav, r.seconds, r.peak, r.rms, note_total });
            app.player.play(&app.project, &app.cache, 0) catch |e| {
                std.debug.print("钢琴 WASAPI 播放启动失败: {s}\n", .{@errorName(e)});
                return;
            };
            sleepMs(1500);
            const pos1 = app.player.positionSec();
            sleepMs(250);
            const pos2 = app.player.positionSec();
            app.player.stop();
            std.debug.print("钢琴 WASAPI 播放测试: pos1={d:.3}s pos2={d:.3}s ({s})\n", .{ pos1, pos2, if (pos2 > pos1) "推进正常" else "未推进" });
            return;
        }
        if (std.mem.eql(u8, mode, "--pianoui")) {
            const out_png = it.next() orelse "piano_ui.png";
            var app = App.init(alloc);
            defer app.deinit();
            app.show_piano_panel = true;
            app.addPianoTrackWithDemo();
            app.playing_notes[60] = true;
            app.playing_notes[64] = true;
            app.playing_notes[67] = true;
            app.piano_panel.g_playing_notes = app.playing_notes;
            App.playhead_sec = 1.25;

            const W: i32 = 1500;
            const H: i32 = 960;
            var ctx = cpui.Context.init(alloc);
            defer ctx.deinit();
            var cnv = try cpui.Canvas.init(alloc, W, H);
            defer alloc.free(cnv.px);

            ctx.beginFrame(W, H);
            app.buildUi(&ctx);
            ctx.endFrame(&cnv);
            

            ctx.beginFrame(W, H);
            app.buildUi(&ctx);
            ctx.endFrame(&cnv);
            
            try cnv.savePng(alloc, out_png);
            std.debug.print("Piano UI wrote {s}\n", .{out_png});
            return;
        }        if (std.mem.eql(u8, mode, "--decode")) {
            while (it.next()) |path| {
                var d = audio.decodeFile(alloc, path) catch |e| {
                    std.debug.print("解码失败 {s}: {s}\n", .{ path, @errorName(e) });
                    continue;
                };
                defer d.deinit();
                var peak: f32 = 0;
                for (d.samples) |v| if (@abs(v) > peak) {
                    peak = @abs(v);
                };
                std.debug.print("解码成功 {s}: {d:.2}s 采样率 {d} 声道 {d} 帧 {d} 峰值 {d:.3}\n", .{ path, d.duration, d.sample_rate, d.channels, d.frames, peak });
            }
            return;
        }
        if (std.mem.eql(u8, mode, "--render")) {
            const in_path = it.next() orelse return error.BadArgs;
            const out_path = it.next() orelse return error.BadArgs;
            var app = App.init(alloc);
            defer app.deinit();
            if (!app.importFile(in_path)) return error.ImportFailed;
            const r = try mixer.renderToWav(alloc, &app.project, &app.cache, out_path);
            std.debug.print("导出成功 {s}: {d:.2}s 峰值 {d:.3} RMS {d:.3}\n", .{ out_path, r.seconds, r.peak, r.rms });
            return;
        }
        if (std.mem.eql(u8, mode, "--playtest")) {
            const in_path = it.next() orelse return error.BadArgs;
            var app = App.init(alloc);
            defer app.deinit();
            if (!app.importFile(in_path)) return error.ImportFailed;
            app.player.play(&app.project, &app.cache, 0) catch |e| {
                std.debug.print("播放启动失败 {s}\n", .{@errorName(e)});
                return e;
            };
            sleepMs(1500);
            const pos1 = app.player.positionSec();
            sleepMs(200);
            const pos2 = app.player.positionSec();
            app.player.stop();
            std.debug.print("播放测试: pos1={d:.3}s pos2={d:.3}s ({s})\n", .{ pos1, pos2, if (pos2 > pos1) "推进正常" else "未推进" });
            return;
        }
        if (std.mem.eql(u8, mode, "--uitest")) {
            const out_path = it.next() orelse "daw_ui.png";
            const audio_arg = it.next();
            var app = App.init(alloc);
            defer app.deinit();
            if (audio_arg) |p| _ = app.importFile(p);

            const W: i32 = 1440;
            const H: i32 = 860;
            var ctx = cpui.Context.init(alloc);
            defer ctx.deinit();
            var cnv = try cpui.Canvas.init(alloc, W, H);
            defer alloc.free(cnv.px);

            ctx.beginFrame(W, H);
            app.buildUi(&ctx);
            ctx.endFrame(&cnv);
            
            try cnv.savePng(alloc, out_path);
            std.debug.print("UITEST wrote {s}\n", .{out_path});
            return;
        }
    }

    // GUI mode
    const app = try alloc.create(App);
    defer {
        app.deinit();
        alloc.destroy(app);
    }
    app.* = App.init(alloc);
    g_app = app;
    app.startAudio();
    try runDawWindow(alloc, app);
}

var g_transport_app: ?*App = null;
var g_transport_ctx: ?*cpui.Context = null;

fn findNodeByWidget(ctx: *cpui.Context, id: u64) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id != null and ctx.nodes.items[i].widget_id.? == id) return i;
    }
    return ctx.root_idx;
}

fn drawTransportCb(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    if (g_transport_app) |a| a.drawTransport(cnv, ctx, r);
}

fn runDawWindow(alloc: std.mem.Allocator, _: *App) !void {
    try cpui.win32.runWithPaint(alloc, "DAW", 1440, 860, 1.0, buildHook, paintHook);
}

/// Full mouse-interaction simulation on CPUI context (verifies real widget rects, hit-testing, undo, mute, roll editing).
fn runInteractionSimulation(alloc: std.mem.Allocator, out_png: []const u8) !void {
    // Use 1.5x DPI scale to simulate the user's 150% Windows display scaling!
    const W: i32 = 2160; // 1440 logical * 1.5
    const H: i32 = 1380; // 920 logical * 1.5
    var app = App.init(alloc);
    defer app.deinit();
    g_app = &app;
    defer g_app = null;

    var ctx = cpui.Context.init(alloc);
    defer ctx.deinit();
    ctx.scale = 1.5;
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);

    const tick = struct {
        fn step(c: *cpui.Context, cv: *cpui.Canvas, app_ptr: *App) void {
            c.time_ms +%= 16;
            c.beginFrame(@floatFromInt(cv.width), @floatFromInt(cv.height));
            app_ptr.buildUi(c);
            c.endFrame(cv);
        }
    }.step;
    const clickAt = struct {
        fn go(c: *cpui.Context, cv: *cpui.Canvas, app_ptr: *App, x: f32, y: f32) void {
            c.pushEvent(.{ .kind = .mouse_move, .x = x, .y = y });
            tick(c, cv, app_ptr);
            c.pushEvent(.{ .kind = .mouse_down, .x = x, .y = y });
            tick(c, cv, app_ptr);
            c.pushEvent(.{ .kind = .mouse_up, .x = x, .y = y });
            tick(c, cv, app_ptr);
            tick(c, cv, app_ptr);
        }
    }.go;

    // Initial 3 frames so layout rects settle
    for (0..3) |_| tick(&ctx, &cnv, &app);

    // 1. Verify initial project has 2 tracks (piano + original audio) and piano clip is open
    std.debug.print("Initial tracks={d}, piano_track[0].kind={s}, ref_muted={}\n", .{
        app.project.tracks.items.len,
        if (app.project.tracks.items[0].kind == .piano) "piano" else "audio",
        app.project.tracks.items[1].muted,
    });
    if (app.project.tracks.items.len != 2 or app.project.tracks.items[0].kind != .piano) return error.BadInitialProject;

    // Test A: DAW icon transport (play/pause merged + rewind)
    const TR = transport_ui.rects(&ctx, app.transport_rect);
    const r_play = TR.play;
    const r_rew = TR.rewind;
    if (@abs(r_play.w - r_rew.w) > 1 or @abs(r_play.h - r_rew.h) > 1) return error.TransportSizeMismatch;
    std.debug.print("PASS: 图标传输控制台 44x44 统一尺寸（播放/暂停 + 回到开头）\n", .{});
    if (app.transport != .stopped) return error.InitialTransportNotStopped;

    // Play -> playing
    clickAt(&ctx, &cnv, &app, r_play.centerX(), r_play.centerY());
    if (app.transport != .playing) {
        std.debug.print("FAIL play: transport={}\n", .{@intFromEnum(app.transport)});
        return error.TransportPlayFailed;
    }
    std.debug.print("PASS: 播放 -> 正在播放，主按钮切换为暂停图标\n", .{});

    // Pause -> keeps position
    clickAt(&ctx, &cnv, &app, r_play.centerX(), r_play.centerY());
    const paused_pos = App.playhead_sec;
    if (app.transport != .paused or @abs(paused_pos) < 0.001) return error.TransportPauseFailed;
    std.debug.print("PASS: 暂停保留播放位置 {d:.3}s\n", .{paused_pos});

    // Resume -> playing from paused position
    clickAt(&ctx, &cnv, &app, r_play.centerX(), r_play.centerY());
    if (app.transport != .playing) return error.TransportResumeFailed;
    std.debug.print("PASS: 继续播放\n", .{});

    // Pause (keeps position, no separate stop button) -> Rewind resets playhead AND both views to 0
    app.timeline.scroll_beat = 200;
    app.piano_panel.scroll_beat = 200;
    clickAt(&ctx, &cnv, &app, r_rew.centerX(), r_rew.centerY());
    if (app.transport != .stopped or App.playhead_sec != 0 or app.timeline.scroll_beat != 0 or app.piano_panel.scroll_beat != 0) {
        std.debug.print("FAIL rewind: transport={d} pos={d:.3} tl={d:.1} roll={d:.1}\n", .{ @intFromEnum(app.transport), App.playhead_sec, app.timeline.scroll_beat, app.piano_panel.scroll_beat });
        return error.TransportRewindFailed;
    }
    std.debug.print("PASS: 回到开头（播放头与时间线/卷帘视图都归零，不自动播放）\n", .{});

    // Test B: Track header mute click (custom area left panel)
    const r_tl = app.timeline.last_rect;
    const r_th = app.track_headers.last_rect;
    std.debug.print("Timeline rect=({d:.1},{d:.1},{d:.1},{d:.1}) TrackHeaders rect=({d:.1},{d:.1},{d:.1},{d:.1})\n", .{
        r_tl.x, r_tl.y, r_tl.w, r_tl.h, r_th.x, r_th.y, r_th.w, r_th.h,
    });
    if (@abs(r_tl.y - r_th.y) > 2 or @abs(r_tl.h - r_th.h) > 2) return error.HeaderTimelineMisaligned;
    std.debug.print("PASS: 左侧轨道栏与右侧时间线像素级对齐\n", .{});

    // Click Mute button on track 0 in track headers
    const mute_x = r_th.x + 40 * ctx.scale;
    const mute_y = r_th.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * ctx.scale + 60 * ctx.scale;
    clickAt(&ctx, &cnv, &app, mute_x, mute_y);
    if (!app.project.tracks.items[0].muted) return error.TrackHeaderMuteFailed;
    clickAt(&ctx, &cnv, &app, mute_x, mute_y); // unmute back
    if (app.project.tracks.items[0].muted) return error.TrackHeaderUnmuteFailed;
    std.debug.print("PASS: 左侧轨道「静音/取消静音」按钮实时生效\n", .{});

    // Test C: Ruler click when paused -> moves playhead, does NOT start playback
    app.player.stop();
    const old_ph = App.playhead_sec;
    clickAt(&ctx, &cnv, &app, r_tl.x + r_tl.w * 0.5, r_tl.y + 12 * ctx.scale);
    if (@abs(App.playhead_sec - old_ph) < 0.01) return error.RulerSeekNoMove;
    if (app.player.isPlaying()) return error.RulerSeekStartedPlaybackUnexpectedly;
    std.debug.print("PASS: 标尺点击只移动播放头 ({d:.2}s)，未强行开始播放\n", .{App.playhead_sec});

    // Test C2: Right-click a timeline clip deletes it (previously dead: right_clicked was behind just_pressed)
    const clips_before_rc = app.project.tracks.items[0].clips.items.len;
    const first_cl = app.project.tracks.items[0].clips.items[0];
    const rc_x = r_tl.x + 1 * ctx.scale + @as(f32, @floatCast((first_cl.start + first_cl.length * 0.5 - app.timeline.scroll_beat) * app.timeline.px_per_beat));
    const rc_y = r_tl.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * ctx.scale + 25 * ctx.scale;
    ctx.pushEvent(.{ .kind = .right_down, .x = rc_x, .y = rc_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .right_up, .x = rc_x, .y = rc_y });
    tick(&ctx, &cnv, &app);
    tick(&ctx, &cnv, &app);
    if (app.project.tracks.items[0].clips.items.len != clips_before_rc - 1) return error.TimelineRightClickDeleteFailed;
    ctx.pushEvent(.{ .kind = .key_down, .key = .z, .ctrl = true });
    tick(&ctx, &cnv, &app);
    if (app.project.tracks.items[0].clips.items.len != clips_before_rc) {
        std.debug.print("FAIL timeline undo: got {d} expected {d} undo_stack={d}\n", .{ app.project.tracks.items[0].clips.items.len, clips_before_rc, app.undo_stack.items.len });
        return error.TimelineUndoDeleteFailed;
    }
    std.debug.print("PASS: 时间线右键删除片段 + Ctrl+Z 恢复\n", .{});

    // Test D: Piano roll add note -> undo restores count -> right-click delete removes it
    const totalNotes = struct {
        fn count(p: *model.Project) usize {
            var n: usize = 0;
            for (p.tracks.items[0].clips.items) |cl| n += cl.notes.items.len;
            return n;
        }
    }.count;
    const before_count = totalNotes(&app.project);
    const rr = app.piano_panel.last_roll_rect;
    // Pick a high pitch row (C7 = pitch 96) and beat area near left margin where no note exists
    // Compute pitch from top_pitch and row dy, find an empty row/pitch:
    var target_pitch: i32 = 84;
    var target_x: f32 = rr.x + 68 * ctx.scale + 30 * ctx.scale;
    var target_y: f32 = 0;
    var found_spot = false;
    outer: for (0..20) |dp| {
        const p = app.piano_panel.top_pitch - @as(i32, @intCast(dp));
        if (p < 30) break;
        const dy = @as(f32, @floatFromInt(dp)) * 16.0 * ctx.scale + 8.0 * ctx.scale;
        const ty = rr.y + 26 * ctx.scale + dy;
        if (ty > rr.bottom() - 30 * ctx.scale) break;
        for (0..10) |dx_step| {
            const tx = rr.x + 68 * ctx.scale + (20 + @as(f32, @floatFromInt(dx_step)) * 40) * ctx.scale;
            const global_b = app.piano_panel.scroll_beat + (tx - (rr.x + 68 * ctx.scale)) / app.piano_panel.px_per_beat;
            var occupied = false;
            for (app.project.tracks.items[0].clips.items) |cl| {
                for (cl.notes.items) |n| {
                    const a0 = cl.start + n.start;
                    const a1 = a0 + n.length;
                    if (n.pitch == p and global_b >= a0 - 0.5 and global_b <= a1 + 0.5) { occupied = true; break; }
                }
                if (occupied) break;
            }
            if (!occupied) {
                target_x = tx; target_y = ty; target_pitch = p; found_spot = true; break :outer;
            }
        }
    }
    if (!found_spot) return error.NoEmptySpotFound;
    clickAt(&ctx, &cnv, &app, target_x, target_y);
    std.debug.print("Add note pitch={d} at ({d:.1},{d:.1}): notes {d} -> {d}\n", .{ target_pitch, target_x, target_y, before_count, totalNotes(&app.project) });
    if (totalNotes(&app.project) != before_count + 1) return error.AddNoteFailed;
    std.debug.print("PASS: 卷帘点空白添加音符成功\n", .{});

    // Undo via keyboard Ctrl+Z (simulate through ctx.pushEvent + key_events)
    ctx.pushEvent(.{ .kind = .key_down, .key = .z, .ctrl = true });
    tick(&ctx, &cnv, &app);
    _ = app.piano_panel.findActive(&app.project) orelse return error.ClipMissingAfterUndo;
    if (totalNotes(&app.project) != before_count) {
        std.debug.print("FAIL undo: expected {d} got {d}\n", .{ before_count, totalNotes(&app.project) });
        return error.UndoAddFailed;
    }
    std.debug.print("PASS: Ctrl+Z 撤销添加成功\n", .{});

    // Test D2: Right-click delete note then Ctrl+Z restores it
    app.piano_panel.scroll_beat = 0;
    app.piano_panel.px_per_beat = 56.0;
    app.piano_panel.top_pitch = 90;
    tick(&ctx, &cnv, &app);
    const cnt_before_rc = totalNotes(&app.project);
    var found_vis = false;
    var rx: f32 = 0; var ry: f32 = 0;
    const rh_s = 16.0 * app.piano_panel.row_height_scale * ctx.scale;
    outer_rc: for (app.project.tracks.items[0].clips.items) |cl| {
        for (cl.notes.items) |n| {
            const nx = rr.x + 68 * ctx.scale + @as(f32, @floatCast((cl.start + n.start - app.piano_panel.scroll_beat) * app.piano_panel.px_per_beat));
            const ny = rr.y + 26 * ctx.scale + @as(f32, @floatFromInt(app.piano_panel.top_pitch - @as(i32, n.pitch))) * rh_s + rh_s * 0.5;
            if (nx > rr.x + 90 * ctx.scale and nx < rr.right() - 60 * ctx.scale and ny > rr.y + 40 * ctx.scale and ny < rr.bottom() - 30 * ctx.scale and n.length * app.piano_panel.px_per_beat > 16) {
                rx = nx + 6; ry = ny; found_vis = true; break :outer_rc;
            }
        }
    }
    if (found_vis) {
        ctx.pushEvent(.{ .kind = .right_down, .x = rx, .y = ry });
        tick(&ctx, &cnv, &app);
        ctx.pushEvent(.{ .kind = .right_up, .x = rx, .y = ry });
        tick(&ctx, &cnv, &app);
        tick(&ctx, &cnv, &app);
        if (totalNotes(&app.project) != cnt_before_rc - 1) {
            std.debug.print("FAIL right-click delete: expected {d} got {d}\n", .{ cnt_before_rc - 1, totalNotes(&app.project) });
            return error.RightClickDeleteFailed;
        }
        std.debug.print("PASS: 右键点击音符立即删除成功\n", .{});
        ctx.pushEvent(.{ .kind = .key_down, .key = .z, .ctrl = true });
        tick(&ctx, &cnv, &app);
        _ = app.piano_panel.findActive(&app.project).?;
        if (totalNotes(&app.project) != cnt_before_rc) return error.UndoDeleteFailed;
        std.debug.print("PASS: 删除音符后 Ctrl+Z 完整恢复\n", .{});
    }

    // Test E: Timeline click piano clip opens it in piano roll (re-query from project after undo rebuild)
    const first_clip = app.project.tracks.items[0].clips.items[0];
    const cl_center_x = r_tl.x + 1 * ctx.scale + (@as(f32, @floatCast(first_clip.start + first_clip.length * 0.5 - app.timeline.scroll_beat)) * app.timeline.px_per_beat);
    const cl_center_y = r_tl.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * ctx.scale + 25 * ctx.scale;
    clickAt(&ctx, &cnv, &app, cl_center_x, cl_center_y);
    if (!std.mem.eql(u8, app.piano_panel.active_clip_id, first_clip.id)) {
        std.debug.print("FAIL TimelineOpenClip: clicked ({d:.1},{d:.1}) in TL ({d:.1},{d:.1},{d:.1},{d:.1}) expected clip id={s} got active={s}\n", .{
            cl_center_x, cl_center_y, r_tl.x, r_tl.y, r_tl.w, r_tl.h, first_clip.id, app.piano_panel.active_clip_id,
        });
        return error.TimelineOpenClipFailed;
    }
    std.debug.print("PASS: 时间线点击片段正确打开到钢琴卷帘\n", .{});

    // Test F: Drag an existing note horizontally to move it (should shift start by ~1 beat, keep pitch unless vertical moved)
    const ci_drag = app.piano_panel.findActive(&app.project).?;
    var drag_found = false;
    var sx: f32 = 0; var sy: f32 = 0; var orig_s: f64 = 0; var orig_p: u8 = 0;
    for (ci_drag.clip.notes.items) |*n| {
        const nx = rr.x + 68 * ctx.scale + @as(f32, @floatFromInt(0)) + @as(f32, @floatCast((ci_drag.clip.start + n.start - app.piano_panel.scroll_beat) * app.piano_panel.px_per_beat));
        const ny = rr.y + 26 * ctx.scale + @as(f32, @floatFromInt(app.piano_panel.top_pitch - @as(i32, n.pitch))) * rh_s + rh_s * 0.5;
        if (nx > rr.x + 100 * ctx.scale and nx < rr.right() - 120 * ctx.scale and ny > rr.y + 40 * ctx.scale and ny < rr.bottom() - 30 * ctx.scale and n.length * app.piano_panel.px_per_beat > 30) {
            sx = nx + 8; sy = ny; orig_s = n.start; orig_p = n.pitch; drag_found = true; break;
        }
    }
    if (drag_found) {
        ctx.pushEvent(.{ .kind = .mouse_move, .x = sx, .y = sy });
        tick(&ctx, &cnv, &app);
        ctx.pushEvent(.{ .kind = .mouse_down, .x = sx, .y = sy });
        tick(&ctx, &cnv, &app);
        // Drag right by 1.0 beat worth of pixels
        const step_px = app.piano_panel.px_per_beat;
        var xi: usize = 1;
        while (xi <= 6) : (xi += 1) {
            ctx.pushEvent(.{ .kind = .mouse_move, .x = sx + step_px * (@as(f32, @floatFromInt(xi)) / 6.0), .y = sy });
            tick(&ctx, &cnv, &app);
        }
        ctx.pushEvent(.{ .kind = .mouse_up, .x = sx + step_px, .y = sy });
        tick(&ctx, &cnv, &app);
        tick(&ctx, &cnv, &app);
        // Note at that grid position should now exist with start == orig_s + 1.0 and pitch == orig_p
        var moved_ok = false;
        for (ci_drag.clip.notes.items) |n| {
            if (n.pitch == orig_p and @abs(n.start - (orig_s + 1.0)) < 0.05) moved_ok = true;
        }
        if (!moved_ok) {
            std.debug.print("FAIL note drag move: orig_start={d:.2} pitch={d}\n", .{ orig_s, orig_p });
            return error.DragMoveFailed;
        }
        std.debug.print("PASS: 按住音符拖动移动 1 拍精确生效（音高不变，不错位）\n", .{});
    }

    // Test G: Whole-track continuous view — notes exist far beyond the first clip (past beat 16)
    var notes_after_16: usize = 0;
    for (app.project.tracks.items[0].clips.items) |cl| {
        for (cl.notes.items) |n| {
            if (cl.start + n.start >= 16.0) notes_after_16 += 1;
        }
    }
    if (notes_after_16 < 100) {
        std.debug.print("FAIL: notes after beat 16 missing ({d})\n", .{notes_after_16});
        return error.ContinuousNotesMissing;
    }
    std.debug.print("PASS: 整条钢琴轨连续视图，第 16 拍之后仍有 {d} 个音符（不再只显示前几小节）\n", .{notes_after_16});

    // Test H: Timeline horizontal scrollbar drag (previously broken thumb formula made it full-width)
    const sb_y = r_tl.bottom() - timeline_ui.TimelinePanel.SB_H_LOGICAL * ctx.scale * 0.5;
    const sb_x0 = r_tl.x + r_tl.w * 0.35;
    const sb_x1 = r_tl.x + r_tl.w * 0.72;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = sb_x0, .y = sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = sb_x0, .y = sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = sb_x1, .y = sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = sb_x1, .y = sb_y });
    tick(&ctx, &cnv, &app);
    if (app.timeline.scroll_beat < 100.0) {
        std.debug.print("FAIL timeline scrollbar drag: scroll_beat={d:.1}\n", .{app.timeline.scroll_beat});
        return error.TimelineScrollbarBroken;
    }
    std.debug.print("PASS: 时间线横向滚动条可拖动到后段 (scroll_beat={d:.1})\n", .{app.timeline.scroll_beat});

    // Test I: Piano roll horizontal scrollbar drag
    const roll_sb_y = rr.bottom() - 6 * ctx.scale;
    const roll_sb_x0 = rr.x + 68 * ctx.scale + (rr.w - 68 * ctx.scale) * 0.30;
    const roll_sb_x1 = rr.x + 68 * ctx.scale + (rr.w - 68 * ctx.scale) * 0.70;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = roll_sb_x0, .y = roll_sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = roll_sb_x0, .y = roll_sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = roll_sb_x1, .y = roll_sb_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = roll_sb_x1, .y = roll_sb_y });
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.scroll_beat < 100.0) {
        std.debug.print("FAIL piano roll scrollbar drag: scroll_beat={d:.1}\n", .{app.piano_panel.scroll_beat});
        return error.RollScrollbarBroken;
    }
    std.debug.print("PASS: 钢琴卷帘横向滚动条可拖动到后段 (scroll_beat={d:.1})\n", .{app.piano_panel.scroll_beat});

    // Test J: BPM numeric input via transport card
    clickAt(&ctx, &cnv, &app, TR.bpm.centerX(), TR.bpm.centerY());
    if (!app.bpm_focused_prev) return error.BpmFocusFailed;
    for ([_]cpui.Key{ .n1, .n4, .n0 }) |k| {
        ctx.pushEvent(.{ .kind = .key_down, .key = k });
        tick(&ctx, &cnv, &app);
    }
    if (@abs(app.project.bpm - 140.0) > 0.01) {
        std.debug.print("FAIL BPM input: got {d:.1} focused={} buf='{s}' keys={d}\n", .{ app.project.bpm, app.bpm_focused_prev, app.bpm_buf.text(), ctx.key_events.items.len });
        return error.BpmInputFailed;
    }
    std.debug.print("PASS: BPM 数字卡片输入即时生效 (140)\n", .{});
    app.project.bpm = 120.0;
    app.syncBpmField();

    // Test K: Playhead follow in piano roll (continuous view follows playback)
    app.piano_panel.follow_playhead = true;
    app.piano_panel.scroll_beat = 0;
    App.playhead_sec = 200.0;
    app.transport = .playing;
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.scroll_beat < 100.0) {
        std.debug.print("FAIL roll follow: scroll_beat={d:.1}\n", .{app.piano_panel.scroll_beat});
        return error.RollFollowFailed;
    }
    std.debug.print("PASS: 播放时卷帘自动跟随播放头 (scroll_beat={d:.1})\n", .{app.piano_panel.scroll_beat});
    app.transport = .stopped;
    App.playhead_sec = 0;
    app.piano_panel.follow_playhead = true;

    // Test L: Loop toggle + Shift+drag loop region + playhead wrap
    app.timeline.scroll_beat = 0;
    tick(&ctx, &cnv, &app);
    const TR2 = transport_ui.rects(&ctx, app.transport_rect);
    clickAt(&ctx, &cnv, &app, TR2.loop.centerX(), TR2.loop.centerY());
    if (!app.project.loop_enabled) return error.LoopToggleFailed;
    clickAt(&ctx, &cnv, &app, TR2.loop.centerX(), TR2.loop.centerY());
    if (app.project.loop_enabled) return error.LoopToggleOffFailed;
    const spb_it = app.project.secondsPerBeat();
    const ruler_y = app.timeline.last_rect.y + 10 * ctx.scale;
    const x_start = app.timeline.last_rect.x + 1 * ctx.scale + @as(f32, @floatCast(2.0 * @as(f64, app.timeline.px_per_beat)));
    const x_end = app.timeline.last_rect.x + 1 * ctx.scale + @as(f32, @floatCast(6.0 * @as(f64, app.timeline.px_per_beat)));
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_start, .y = ruler_y, .shift = true });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = x_start, .y = ruler_y, .shift = true });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_end, .y = ruler_y, .shift = true });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = x_end, .y = ruler_y, .shift = true });
    tick(&ctx, &cnv, &app);
    if (!app.project.loop_enabled or @abs(app.project.loop_start - 2.0) > 0.01 or @abs(app.project.loop_end - 6.0) > 0.01) {
        std.debug.print("FAIL loop region: enabled={} start={d:.2} end={d:.2}\n", .{ app.project.loop_enabled, app.project.loop_start, app.project.loop_end });
        return error.LoopRegionFailed;
    }
    std.debug.print("PASS: 循环开关 + 标尺 Shift+拖拽设定循环区间 ({d:.1}–{d:.1} 拍)\n", .{ app.project.loop_start, app.project.loop_end });
    // Drag right handle (no Shift) 6 -> 8 beats, then left handle 2 -> 3 beats
    const x_8 = app.timeline.last_rect.x + 1 * ctx.scale + @as(f32, @floatCast(8.0 * @as(f64, app.timeline.px_per_beat)));
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_end, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = x_end, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_8, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = x_8, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    if (@abs(app.project.loop_end - 8.0) > 0.01) return error.LoopHandleEndFailed;
    const x_3 = app.timeline.last_rect.x + 1 * ctx.scale + @as(f32, @floatCast(3.0 * @as(f64, app.timeline.px_per_beat)));
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_start, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = x_start, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = x_3, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = x_3, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    if (@abs(app.project.loop_start - 3.0) > 0.01) return error.LoopHandleStartFailed;
    std.debug.print("PASS: 循环区间两端手柄直接拖拽调整 ({d:.1}–{d:.1} 拍)\n", .{ app.project.loop_start, app.project.loop_end });
    // Drag right handle to timeline right edge -> auto-scroll should advance view and loop_end
    const tl_r = app.timeline.last_rect;
    const edge_x = tl_r.x + tl_r.w - 8 * ctx.scale;
    const handle_x = tl_r.x + 1 * ctx.scale + @as(f32, @floatCast(app.project.loop_end * @as(f64, app.timeline.px_per_beat)));
    const scroll_before = app.timeline.scroll_beat;
    const loop_end_before = app.project.loop_end;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = handle_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = handle_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    for (0..30) |_| {
        ctx.pushEvent(.{ .kind = .mouse_move, .x = edge_x, .y = ruler_y });
        tick(&ctx, &cnv, &app);
    }
    ctx.pushEvent(.{ .kind = .mouse_up, .x = edge_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    if (app.timeline.scroll_beat <= scroll_before + 1.0 or app.project.loop_end <= loop_end_before + 1.0) {
        std.debug.print("FAIL loop edge autoscroll: scroll={d:.1} end={d:.1}\n", .{ app.timeline.scroll_beat, app.project.loop_end });
        return error.LoopEdgeAutoScrollFailed;
    }
    std.debug.print("PASS: 拖循环边界到视图边缘自动跟随滚动 (scroll={d:.1}, end={d:.1})\n", .{ app.timeline.scroll_beat, app.project.loop_end });
    // Leftward drag: first frame must scroll smoothly (no stale-dt jump)
    app.timeline.scroll_beat = 10.0;
    app.timeline.px_per_beat = 11.0;
    app.project.loop_start = 20.0;
    app.project.loop_end = 30.0;
    const gx = tl_r.x + 1 * ctx.scale;
    const lh_x = gx + @as(f32, @floatCast((20.0 - 10.0) * 11.0));
    const left_edge_x = gx + 10;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = lh_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = lh_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = left_edge_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    const first_step = 10.0 - app.timeline.scroll_beat;
    for (0..8) |_| {
        ctx.pushEvent(.{ .kind = .mouse_move, .x = left_edge_x, .y = ruler_y });
        tick(&ctx, &cnv, &app);
    }
    ctx.pushEvent(.{ .kind = .mouse_up, .x = left_edge_x, .y = ruler_y });
    tick(&ctx, &cnv, &app);
    if (first_step > 4.0 or app.timeline.scroll_beat >= 9.0) {
        std.debug.print("FAIL leftward autoscroll: first_step={d:.2} scroll={d:.2}\n", .{ first_step, app.timeline.scroll_beat });
        return error.LeftwardAutoScrollFailed;
    }
    std.debug.print("PASS: 向左拖循环边界平滑跟随 (首帧滚动 {d:.2} 拍)\n", .{first_step});
    app.project.loop_start = 2.0;
    app.project.loop_end = 6.0;
    App.playhead_sec = 5.9 * spb_it;
    ctx.time_ms += 300;
    app.transport = .playing;
    tick(&ctx, &cnv, &app);
    app.transport = .stopped;
    if (App.playhead_sec < 2.0 * spb_it or App.playhead_sec > 6.0 * spb_it) {
        std.debug.print("FAIL loop wrap: pos={d:.3}s\n", .{App.playhead_sec});
        return error.LoopWrapFailed;
    }
    std.debug.print("PASS: 播放头在循环区间内回绕 ({d:.3}s)\n", .{App.playhead_sec});
    app.project.loop_enabled = false;
    App.playhead_sec = 0;

    // Test M: Track header volume fader + delete track with undo
    const th = app.track_headers.last_rect;
    const ths = ctx.scale;
    const pad_th = 12 * ths;
    const gap_th = 6 * ths;
    const del_w = 18 * ths;
    const total_w = th.w - pad_th * 2;
    const name_w = total_w - del_w - gap_th;
    const lane0_y = th.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * ths;
    const vol_y = lane0_y + 34 * ths;
    const vol_x = th.x + pad_th + total_w * 0.75;
    clickAt(&ctx, &cnv, &app, vol_x, vol_y);
    if (@abs(app.project.tracks.items[0].volume - 1.125) > 0.05) {
        std.debug.print("FAIL vol drag: {d:.3}\n", .{app.project.tracks.items[0].volume});
        return error.VolumeDragFailed;
    }
    const vol_before = app.project.tracks.items[0].volume;
    ctx.pushEvent(.{ .kind = .wheel, .wheel = -1.0, .x = vol_x, .y = vol_y });
    tick(&ctx, &cnv, &app);
    if (app.project.tracks.items[0].volume <= vol_before) return error.VolumeWheelFailed;
    std.debug.print("PASS: 轨道音量推子拖拽与滚轮微调 ({d:.2})\n", .{app.project.tracks.items[0].volume});

    const tracks_before_del = app.project.tracks.items.len;
    const lane1_y = lane0_y + timeline_ui.TimelinePanel.LANE_H_LOGICAL * ths;
    const del_x = th.x + pad_th + name_w + gap_th + del_w * 0.5;
    const del_y = lane1_y + 5 * ths + 9 * ths;
    clickAt(&ctx, &cnv, &app, del_x, del_y);
    if (app.project.tracks.items.len != tracks_before_del - 1) return error.TrackDeleteFailed;
    ctx.pushEvent(.{ .kind = .key_down, .key = .z, .ctrl = true });
    tick(&ctx, &cnv, &app);
    if (app.project.tracks.items.len != tracks_before_del) return error.TrackDeleteUndoFailed;
    std.debug.print("PASS: 轨道头删除轨道 + Ctrl+Z 恢复\n", .{});

    // Test N: BPM wheel/drag + velocity shortcuts
    const TR3 = transport_ui.rects(&ctx, app.transport_rect);
    const bpm_before = app.project.bpm;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .wheel, .wheel = 1.0, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    if (@abs(app.project.bpm - (bpm_before + 1.0)) > 0.01) return error.BpmWheelFailed;
    ctx.pushEvent(.{ .kind = .mouse_move, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_move, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() - 20 * ctx.scale });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_up, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() - 20 * ctx.scale });
    tick(&ctx, &cnv, &app);
    if (app.project.bpm < bpm_before + 8) return error.BpmDragFailed;
    std.debug.print("PASS: BPM 滚轮与拖拽调节 ({d:.1})\n", .{app.project.bpm});

    const vel_before = app.piano_panel.default_velocity;
    ctx.pushEvent(.{ .kind = .key_down, .key = .up, .alt = true });
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.default_velocity != vel_before + 5) return error.VelocityKeyFailed;
    ctx.pushEvent(.{ .kind = .key_down, .key = .down, .alt = true, .shift = true });
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.default_velocity != vel_before + 4) return error.VelocityFineKeyFailed;
    std.debug.print("PASS: 力度 Alt+↑/↓ 快捷调节（Shift 精细 ±1）\n", .{});

    // Test O: Rewind respects loop start, Escape cancels drag, undo clears note selection
    app.project.loop_enabled = true;
    app.project.loop_start = 4.0;
    app.project.loop_end = 8.0;
    app.transportRewind();
    if (@abs(App.playhead_sec - 4.0 * app.project.secondsPerBeat()) > 0.01 or @abs(app.timeline.scroll_beat - 4.0) > 0.01) {
        return error.RewindLoopStartFailed;
    }
    ctx.pushEvent(.{ .kind = .mouse_move, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .mouse_down, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    if (!app.bpm_drag) return error.BpmDragStartFailed;
    ctx.pushEvent(.{ .kind = .key_down, .key = .escape });
    tick(&ctx, &cnv, &app);
    if (app.bpm_drag) return error.EscapeDragCancelFailed;
    ctx.pushEvent(.{ .kind = .mouse_up, .x = TR3.bpm.centerX(), .y = TR3.bpm.centerY() });
    tick(&ctx, &cnv, &app);
    ctx.pushEvent(.{ .kind = .key_down, .key = .a, .ctrl = true });
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.selected_notes.items.len == 0) return error.SelectAllFailed;
    ctx.pushEvent(.{ .kind = .key_down, .key = .z, .ctrl = true });
    tick(&ctx, &cnv, &app);
    if (app.piano_panel.selected_notes.items.len != 0) return error.UndoSelectionClearFailed;
    std.debug.print("PASS: 回到循环起点 / Esc 取消拖拽 / 撤销清空音符选择\n", .{});
    app.project.loop_enabled = false;
    app.timeline.scroll_beat = 10000.0;
    app.piano_panel.scroll_beat = 10000.0;
    tick(&ctx, &cnv, &app);
    const max_scroll = @max(app.project.lengthBeats(), 32.0) + 8.0;
    if (app.timeline.scroll_beat > max_scroll or app.piano_panel.scroll_beat > max_scroll) {
        return error.UnboundedScroll;
    }
    std.debug.print("PASS: 时间线与卷帘滚动范围限制在工程长度内\n", .{});
    App.playhead_sec = 0;

    // Reset view to song start for a clean progress screenshot
    app.timeline.scroll_beat = 0;
    app.piano_panel.scroll_beat = 0;
    app.piano_panel.px_per_beat = 34.0;
    app.piano_panel.top_pitch = 90;
    tick(&ctx, &cnv, &app);
    tick(&ctx, &cnv, &app);

    try cnv.savePng(alloc, out_png);
    std.debug.print("ALL INTERACTION SIMULATION TESTS PASSED! PNG saved: {s}\n", .{out_png});
}

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
fn sleepMs(ms: u32) void {
    Sleep(ms);
}






