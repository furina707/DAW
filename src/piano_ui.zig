//! Continuous whole-track Piano Roll + playable virtual keyboard for DAW.
//! All clips of the active piano track are shown as ONE continuous timeline of notes
//! (absolute beat coordinates), so scrolling reveals the entire song without switching clips.
//! Editing maps back to the owning clip via NoteRef{clip, idx}.
const std = @import("std");
const cpui = @import("cpui/cpui.zig");
const model = @import("model.zig");
const piano = @import("piano.zig");

extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?*anyopaque;
extern "user32" fn GetActiveWindow() callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

const ROLL_ID = cpui.hashId(0x9A10, "piano_roll_area");
const KB_ID = cpui.hashId(0x9A10, "piano_kb_area");
const KB_MIN: u8 = 36; // C2
const KB_MAX: u8 = 108; // C8

fn kbRect(ctx: *cpui.Context, r: cpui.Rect) cpui.Rect {
    const s = ctx.scale;
    return .init(r.x + 10 * s, r.y + 3 * s, @max(10, r.w - 20 * s), @max(10, r.h - 9 * s));
}

const DragMode = enum { none, move_notes, resize_note, draw_note, box_select, scroll_hbar, strip_play, pan_view };
pub const ActiveClip = struct { track: *model.Track, clip: *model.Clip };
const NoteRef = struct { clip: *model.Clip, idx: usize };

pub const PianoPanel = struct {
    alloc: std.mem.Allocator,
    live: *piano.LiveSynth,

    active_track_id: []u8 = &.{},
    active_clip_id: []u8 = &.{},

    tool: enum { draw, select } = .draw,
    px_per_beat: f32 = 56.0,
    scroll_beat: f64 = 0,
    top_pitch: i32 = 90,
    row_height_scale: f32 = 1.0,
    selected_note: ?NoteRef = null,
    selected_notes: std.ArrayListUnmanaged(NoteRef) = .empty,
    snap_beats: f64 = 0.5,
    default_velocity: u8 = 100,
    velocity_edit: f32 = 100,
    computer_octave: i32 = 4,

    // Drag state
    drag_mode: DragMode = .none,
    drag_ref: NoteRef = .{ .clip = undefined, .idx = 0 },
    drag_anchor_beat: f64 = 0,
    drag_anchor_pitch: i32 = 60,
    drag_last_pitch: u8 = 0,
    drag_moved: usize = 0,
    drag_undo_pushed: bool = false,
    vel_drag_undo_pushed: bool = false,
    vel_edit_frame: bool = false,
    last_auto_scroll_ms: u64 = 0,
    // Snapshot at drag start so moving never drifts
    orig_starts: std.ArrayListUnmanaged(f64) = .empty, // ABSOLUTE beats
    orig_pitches: std.ArrayListUnmanaged(u8) = .empty,
    orig_clips: std.ArrayListUnmanaged(*model.Clip) = .empty,

    box_x0: f32 = 0,
    box_y0: f32 = 0,
    box_x1: f32 = 0,
    box_y1: f32 = 0,

    pan_start_x: f32 = 0,
    pan_start_y: f32 = 0,
    pan_orig_scroll: f64 = 0,
    pan_orig_top_pitch: i32 = 90,

    kb_held_by_mouse: ?u8 = null,
    mouse_keys: [128]bool = @splat(false),
    kb_keys: [128]bool = @splat(false),
    kb_map_pitch: [256]u8 = @splat(0),
    kb_map_used: [256]bool = @splat(false),
    preview_pitch: ?u8 = null,
    preview_min_until_ms: u64 = 0,
    sustain_pedal: bool = false,

    on_edit_start: ?*const fn () void = null,
    seek_requested_flag: bool = false,
    seek_target_sec: f64 = 0,
    follow_playhead: bool = true,

    last_roll_rect: cpui.Rect = .init(0, 0, 0, 0),
    last_kb_rect: cpui.Rect = .init(0, 0, 0, 0),
    playing_notes_in: [128]bool = @splat(false),
    g_playing_notes: [128]bool = @splat(false),
    hint: []u8 = &.{},

    pub fn init(alloc: std.mem.Allocator, live: *piano.LiveSynth) PianoPanel {
        return .{ .alloc = alloc, .live = live };
    }

    pub fn deinit(self: *PianoPanel) void {
        self.releaseAllKeys();
        self.live.setSustain(false);
        self.selected_notes.deinit(self.alloc);
        self.orig_starts.deinit(self.alloc);
        self.orig_pitches.deinit(self.alloc);
        self.orig_clips.deinit(self.alloc);
        if (self.active_track_id.len > 0) self.alloc.free(self.active_track_id);
        if (self.active_clip_id.len > 0) self.alloc.free(self.active_clip_id);
        if (self.hint.len > 0) self.alloc.free(self.hint);
    }

    fn setHint(self: *PianoPanel, msg: []const u8) void {
        if (self.hint.len > 0) self.alloc.free(self.hint);
        self.hint = self.alloc.dupe(u8, msg) catch &.{};
    }

    fn releaseAllKeys(self: *PianoPanel) void {
        for (0..128) |p| {
            if (self.mouse_keys[p] or self.kb_keys[p]) {
                self.mouse_keys[p] = false;
                self.kb_keys[p] = false;
                self.live.noteOff(@intCast(p));
            }
        }
        self.preview_pitch = null;
        self.kb_held_by_mouse = null;
    }

    fn setStr(dst: *[]u8, alloc: std.mem.Allocator, s: []const u8) void {
        const copy = alloc.dupe(u8, s) catch return;
        if (dst.len > 0) alloc.free(dst.*);
        dst.* = copy;
    }

    pub fn findTrack(self: *PianoPanel, project: *model.Project) ?*model.Track {
        for (project.tracks.items) |t| {
            if (t.kind == .piano and std.mem.eql(u8, t.id, self.active_track_id)) return t;
        }
        return null;
    }

    /// Kept for App compatibility: returns the currently focused clip on the active track.
    pub fn findActive(self: *PianoPanel, project: *model.Project) ?ActiveClip {
        const tr = self.findTrack(project) orelse return null;
        for (tr.clips.items) |c| {
            if (std.mem.eql(u8, c.id, self.active_clip_id)) return .{ .track = tr, .clip = c };
        }
        return if (tr.clips.items.len > 0) .{ .track = tr, .clip = tr.clips.items[0] } else null;
    }

    pub fn openClipKeepView(self: *PianoPanel, track: *model.Track, clip: *model.Clip) void {
        setStr(&self.active_track_id, self.alloc, track.id);
        setStr(&self.active_clip_id, self.alloc, clip.id);
        self.selected_notes.clearRetainingCapacity();
        self.selected_note = null;
    }

    pub fn openClip(self: *PianoPanel, track: *model.Track, clip: *model.Clip) void {
        const same = std.mem.eql(u8, self.active_track_id, track.id);
        setStr(&self.active_track_id, self.alloc, track.id);
        setStr(&self.active_clip_id, self.alloc, clip.id);
        self.selected_notes.clearRetainingCapacity();
        self.selected_note = null;
        if (!same) {
            self.scroll_beat = @max(0, clip.start);
            self.px_per_beat = 56.0;
            self.top_pitch = 90;
        }
    }

    pub fn openForTrack(self: *PianoPanel, project: *model.Project, track: *model.Track) void {
        if (track.kind != .piano) return;
        const target = if (track.clips.items.len > 0) track.clips.items[0] else blk: {
            if (self.on_edit_start) |cb| cb();
            break :blk project.addMidiClip(track, 0, 8);
        };
        self.openClip(track, target);
    }

    fn pressKey(self: *PianoPanel, pitch: u8, velocity: u8, is_kb: bool) void {
        if (pitch > 127) return;
        const arr = if (is_kb) &self.kb_keys else &self.mouse_keys;
        if (arr[pitch]) return;
        arr[pitch] = true;
        self.live.noteOn(pitch, velocity);
    }

    fn releaseKey(self: *PianoPanel, pitch: u8, is_kb: bool) void {
        if (pitch > 127) return;
        const arr = if (is_kb) &self.kb_keys else &self.mouse_keys;
        if (!arr[pitch]) return;
        arr[pitch] = false;
        if (!self.mouse_keys[pitch] and !self.kb_keys[pitch]) self.live.noteOff(pitch);
    }

    fn startAudition(self: *PianoPanel, pitch: u8, vel: u8) void {
        if (self.preview_pitch) |old_p| {
            if (old_p != pitch) self.releaseKey(old_p, false);
        }
        self.preview_pitch = pitch;
        self.preview_min_until_ms = GetTickCount64() + 380;
        self.pressKey(pitch, vel, false);
    }

    fn stopAuditionIfDue(self: *PianoPanel) void {
        if (self.preview_pitch) |p| {
            if (GetTickCount64() >= self.preview_min_until_ms and self.drag_mode == .none and self.kb_held_by_mouse == null) {
                self.releaseKey(p, false);
                self.preview_pitch = null;
            }
        }
    }

    fn snap(self: *const PianoPanel, b: f64, fine: bool) f64 {
        const s = if (fine) 0.03125 else self.snap_beats;
        return @round(b / s) * s;
    }

    fn snapFloor(self: *const PianoPanel, b: f64, fine: bool) f64 {
        const s = if (fine) 0.03125 else self.snap_beats;
        return @max(0, @floor(b / s + 1e-6) * s);
    }

    fn computerKeyOffset(key: cpui.Key) ?i32 {
        const k: u16 = @intFromEnum(key);
        return switch (k) {
            'Z' => 0, 'S' => 1, 'X' => 2, 'D' => 3, 'C' => 4, 'V' => 5, 'G' => 6,
            'B' => 7, 'H' => 8, 'N' => 9, 'J' => 10, 'M' => 11,
            'Q' => 12, '2' => 13, 'W' => 14, '3' => 15, 'E' => 16, 'R' => 17,
            '5' => 18, 'T' => 19, '6' => 20, 'Y' => 21, '7' => 22, 'U' => 23,
            'I' => 24, '9' => 25, 'O' => 26, '0' => 27, 'P' => 28,
            else => null,
        };
    }

    fn isTypingInField(ctx: *cpui.Context) bool {
        if (ctx.text_input_active) return true;
        if (ctx.focus_id == 0) return false;
        for (ctx.nodes.items) |n| {
            if (n.widget_id != null and n.widget_id.? == ctx.focus_id) {
                if (n.visual) |v| if (v == .text_field) return true;
            }
        }
        return false;
    }

    fn handleComputerKeyboard(self: *PianoPanel, ctx: *cpui.Context) void {
        const shift_down = (@as(u16, @bitCast(GetKeyState(0x10))) & 0x8000) != 0;
        if (shift_down != self.sustain_pedal) {
            self.sustain_pedal = shift_down;
            self.live.setSustain(shift_down);
        }
        if (GetForegroundWindow() != GetActiveWindow()) {
            self.releaseAllKeys();
            return;
        }
        const typing = isTypingInField(ctx);
        for (ctx.key_events.items) |ev| {
            if (ev.consumed) continue;
            if (ev.ctrl or ev.alt) continue;
            if (ev.kind == .key_down and !typing) {
                if (computerKeyOffset(ev.key)) |off| {
                    const pitch_i: i32 = (@as(i32, self.computer_octave) + 1) * 12 + off;
                    if (pitch_i >= 21 and pitch_i <= 108) {
                        const p: u8 = @intCast(pitch_i);
                        if (!self.kb_keys[p]) {
                            self.pressKey(p, 104, true);
                            self.rememberKeyMap(ev.key, p);
                        }
                    }
                }
            } else if (ev.kind == .key_up) {
                if (self.recallKeyMap(ev.key)) |p| self.releaseKey(p, true);
            }
        }
    }

    fn rememberKeyMap(self: *PianoPanel, key: cpui.Key, pitch: u8) void {
        const slot = @intFromEnum(key) % self.kb_map_pitch.len;
        self.kb_map_pitch[slot] = pitch;
        self.kb_map_used[slot] = true;
    }

    fn recallKeyMap(self: *PianoPanel, key: cpui.Key) ?u8 {
        const slot = @intFromEnum(key) % self.kb_map_pitch.len;
        if (!self.kb_map_used[slot]) return null;
        self.kb_map_used[slot] = false;
        return self.kb_map_pitch[slot];
    }

    fn isSelected(self: *const PianoPanel, ref: NoteRef) bool {
        for (self.selected_notes.items) |r| {
            if (r.clip == ref.clip and r.idx == ref.idx) return true;
        }
        return false;
    }

    fn toggleSelect(self: *PianoPanel, ref: NoteRef) void {
        for (self.selected_notes.items, 0..) |r, pos| {
            if (r.clip == ref.clip and r.idx == ref.idx) {
                _ = self.selected_notes.orderedRemove(pos);
                self.selected_note = if (self.selected_notes.items.len > 0) self.selected_notes.items[self.selected_notes.items.len - 1] else null;
                return;
            }
        }
        self.selected_notes.append(self.alloc, ref) catch {};
        self.selected_note = ref;
    }

    fn clearSelection(self: *PianoPanel) void {
        self.selected_notes.clearRetainingCapacity();
        self.selected_note = null;
    }

    /// Apply velocity to default and all selected notes (single undo snapshot per gesture).
    fn applyVelocityValue(self: *PianoPanel, val: f32) void {
        if (!self.vel_drag_undo_pushed) {
            if (self.on_edit_start) |cb| cb();
            self.vel_drag_undo_pushed = true;
        }
        self.vel_edit_frame = true;
        self.velocity_edit = std.math.clamp(val, 20, 127);
        const v: u8 = @intFromFloat(@round(self.velocity_edit));
        self.default_velocity = v;
        for (self.selected_notes.items) |sr| {
            if (sr.idx < sr.clip.notes.items.len) sr.clip.notes.items[sr.idx].velocity = v;
        }
    }

    fn deleteSelectedNotes(self: *PianoPanel) void {
        if (self.selected_notes.items.len == 0) return;
        self.drag_mode = .none;
        self.drag_undo_pushed = false;
        // Sort descending by index so orderedRemove never invalidates remaining indices of the same clip
        std.sort.heap(NoteRef, self.selected_notes.items, {}, struct {
            fn gt(_: void, a: NoteRef, b: NoteRef) bool { return a.idx > b.idx; }
        }.gt);
        for (self.selected_notes.items) |r| {
            if (r.idx < r.clip.notes.items.len) _ = r.clip.notes.orderedRemove(r.idx);
        }
        self.clearSelection();
    }

    fn deleteNoteRef(self: *PianoPanel, ref: NoteRef) void {
        self.drag_mode = .none;
        self.drag_undo_pushed = false;
        if (self.on_edit_start) |cb| cb();
        // Rebuild selection dropping removed ref
        if (ref.idx < ref.clip.notes.items.len) _ = ref.clip.notes.orderedRemove(ref.idx);
        var out: usize = 0;
        for (self.selected_notes.items) |r| {
            if (r.clip == ref.clip and r.idx == ref.idx) continue;
            self.selected_notes.items[out] = if (r.clip == ref.clip and r.idx > ref.idx)
                .{ .clip = r.clip, .idx = r.idx - 1 }
            else
                r;
            out += 1;
        }
        self.selected_notes.items.len = out;
        self.selected_note = if (out > 0) self.selected_notes.items[0] else null;
        self.setHint("已删除音符（Ctrl+Z 可撤销）");
    }

    fn rowH(self: *PianoPanel, ctx: *cpui.Context) f32 {
        return 16.0 * ctx.scale * self.row_height_scale;
    }

    fn pitchAtDy(self: *PianoPanel, ctx: *cpui.Context, dy: f32) i32 {
        return self.top_pitch - @as(i32, @intFromFloat(@floor(dy / self.rowH(ctx))));
    }

    /// Find a note at absolute beat & pitch across ALL clips of the track.
    fn hitNote(self: *PianoPanel, track: *model.Track, abs_beat: f64, pitch: u8, mx: f32, grid_x: f32, s: f32) ?struct { ref: NoteRef, resize: bool } {
        var ci = track.clips.items.len;
        while (ci > 0) {
            ci -= 1;
            const cl = track.clips.items[ci];
            var ni = cl.notes.items.len;
            while (ni > 0) {
                ni -= 1;
                const n = cl.notes.items[ni];
                if (n.pitch != pitch) continue;
                const a0 = cl.start + n.start;
                const a1 = a0 + n.length;
                if (abs_beat >= a0 - 0.03 and abs_beat <= a1 + 0.05) {
                    const note_right_x = grid_x + @as(f32, @floatCast((a1 - self.scroll_beat) * @as(f64, self.px_per_beat)));
                    const resize = mx >= note_right_x - 8.0 * s and n.length * self.px_per_beat >= 10;
                    return .{ .ref = .{ .clip = cl, .idx = ni }, .resize = resize };
                }
            }
        }
        return null;
    }

    fn pushOrigForSelection(self: *PianoPanel) void {
        self.orig_starts.clearRetainingCapacity();
        self.orig_pitches.clearRetainingCapacity();
        self.orig_clips.clearRetainingCapacity();
        for (self.selected_notes.items) |r| {
            if (r.idx >= r.clip.notes.items.len) continue;
            const n = r.clip.notes.items[r.idx];
            self.orig_starts.append(self.alloc, r.clip.start + n.start) catch {};
            self.orig_pitches.append(self.alloc, n.pitch) catch {};
            self.orig_clips.append(self.alloc, r.clip) catch {};
        }
    }

    /// Locate (or extend) a clip that covers the given absolute beat so a new note can be stored.
    fn clipForAbsBeat(self: *PianoPanel, project: *model.Project, track: *model.Track, abs_beat: f64) ?*model.Clip {
        for (track.clips.items) |cl| {
            if (abs_beat >= cl.start - 1e-6 and abs_beat <= cl.end() + 1e-6) return cl;
        }
        // If beat falls in a gap after the last clip, extend the last clip to cover it
        var last: ?*model.Clip = null;
        var max_end: f64 = -1;
        for (track.clips.items) |cl| {
            if (cl.end() > max_end) { max_end = cl.end(); last = cl; }
        }
        if (last) |cl| {
            if (abs_beat >= max_end) {
                cl.length = abs_beat - cl.start + self.snap_beats * 2;
                return cl;
            }
        }
        // Otherwise create a new clip starting at this beat
        const cl = project.addMidiClip(track, @max(0, self.snapFloor(abs_beat, false)), 8);
        return cl;
    }

    // ==================== UI Build ====================

    pub fn buildPanel(self: *PianoPanel, ctx: *cpui.Context, project: *model.Project, playhead_sec: *f64, is_playing: bool) void {
        self.g_playing_notes = self.playing_notes_in;
        self.handleComputerKeyboard(ctx);
        self.stopAuditionIfDue();

        const track = self.findTrack(project);

        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .clip = true });

        // ---- Minimal single toolbar ----
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .pad = .xy(8, 2), .gap = 6, .align_items = .center });

        if (cpui.button(ctx, "画笔", if (self.tool == .draw) .accent else .normal).clicked) self.tool = .draw;
        if (cpui.button(ctx, "框选", if (self.tool == .select) .accent else .normal).clicked) self.tool = .select;

        cpui.separator(ctx, true);
        if (cpui.button(ctx, "1/4", if (@abs(self.snap_beats - 1.0) < 0.01) .accent else .normal).clicked) self.snap_beats = 1.0;
        if (cpui.button(ctx, "1/8", if (@abs(self.snap_beats - 0.5) < 0.01) .accent else .normal).clicked) self.snap_beats = 0.5;
        if (cpui.button(ctx, "1/16", if (@abs(self.snap_beats - 0.25) < 0.01) .accent else .normal).clicked) self.snap_beats = 0.25;

        cpui.separator(ctx, true);
        if (cpui.button(ctx, "删除", .normal).clicked and self.selected_notes.items.len > 0) {
            if (self.on_edit_start) |cb| cb();
            self.deleteSelectedNotes();
        }

        self.velocity_edit = @floatFromInt(if (self.selected_note) |sr|
            if (sr.idx < sr.clip.notes.items.len) sr.clip.notes.items[sr.idx].velocity else self.default_velocity
        else
            self.default_velocity);
        const vel_slider = cpui.sliderEx(ctx, cpui.hashId(0x9A10, "vel"), "力度", &self.velocity_edit, 20, 127, 1, 190, true);
        if (vel_slider.changed) self.applyVelocityValue(self.velocity_edit);
        if (vel_slider.hovered) {
            for (ctx.key_events.items) |ev| {
                if (ev.kind != .wheel and ev.kind != .hwheel) continue;
                const step: f32 = if (ev.shift) 1 else 5;
                self.applyVelocityValue(self.velocity_edit + (if (ev.wheel > 0) step else -step));
            }
        }
        ctx.closeBox(); // toolbar

        // Keyboard shortcuts
        if (!isTypingInField(ctx)) {
            for (ctx.key_events.items) |*ev| {
                if (ev.kind != .key_down or ev.consumed) continue;
                if (ev.ctrl and ev.key == .a and track != null) {
                    self.clearSelection();
                    for (track.?.clips.items) |cl| {
                        for (cl.notes.items, 0..) |_, ni| self.selected_notes.append(self.alloc, .{ .clip = cl, .idx = ni }) catch {};
                    }
                } else if (ev.key == .delete and self.selected_notes.items.len > 0) {
                    if (self.on_edit_start) |cb| cb();
                    self.deleteSelectedNotes();
                } else if (ev.alt and (ev.key == .up or ev.key == .down)) {
                    const step: f32 = if (ev.shift) 1 else 5;
                    self.applyVelocityValue(self.velocity_edit + (if (ev.key == .up) step else -step));
                    ev.consumed = true;
                }
            }
        }

        _ = ctx.customArea(ROLL_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
        const roll_idx = findNodeByWidget(ctx, ROLL_ID);
        self.handleRollInput(ctx, project, track);
        ctx.attachCustomDraw(roll_idx, drawRollCb, self);

        _ = ctx.customArea(KB_ID, .{ .w = .grow(), .h = .px(86), .clip = true });
        const kb_idx = findNodeByWidget(ctx, KB_ID);
        self.handleKeyboardInput(ctx);
        ctx.attachCustomDraw(kb_idx, drawKeyboardCb, self);

        ctx.closeBox(); // outer panel

        if (!self.vel_edit_frame) self.vel_drag_undo_pushed = false;
        self.vel_edit_frame = false;

        if (self.follow_playhead and is_playing) {
            const pos_b = playhead_sec.* / project.secondsPerBeat();
            const view_b = @as(f64, self.last_roll_rect.w / self.px_per_beat);
            if (pos_b < self.scroll_beat or pos_b > self.scroll_beat + view_b * 0.85) {
                self.scroll_beat = @max(0, pos_b - view_b * 0.1);
            }
        }
    }

    fn contentBeats(self: *PianoPanel, project: *model.Project, grid_w: f32) f64 {
        const view = @as(f64, grid_w / self.px_per_beat);
        const loop_end = if (project.loopRegion()) |lr| lr.end else 0;
        return @max(@as(f64, 32), @max(@max(project.lengthBeats(), loop_end) + 8, view));
    }

    fn clampScroll(self: *PianoPanel, project: *model.Project, grid_w: f32) void {
        const view = @as(f64, grid_w / self.px_per_beat);
        const max_off = @max(0, self.contentBeats(project, grid_w) - view);
        self.scroll_beat = std.math.clamp(self.scroll_beat, 0, max_off);
    }

    fn handleRollInput(self: *PianoPanel, ctx: *cpui.Context, project: *model.Project, track: ?*model.Track) void {
        const rect = self.last_roll_rect;
        if (rect.w < 20 or rect.h < 20) return;
        const s = ctx.scale;
        const strip_w = 68 * s;
        const ruler_h = 26 * s;
        const scroll_h = 12 * s;
        const rh = self.rowH(ctx);
        const grid_x = rect.x + strip_w;
        const grid_y = rect.y + ruler_h;
        const grid_w = @max(10, rect.w - strip_w);
        const grid_h = @max(10, rect.h - ruler_h - scroll_h);
        self.clampScroll(project, grid_w);
        const visible_rows: i32 = @intFromFloat(@floor(grid_h / rh));

        const mx = ctx.mouse_x;
        const my = ctx.mouse_y;
        const hovered = rect.contains(mx, my);

        // Wheel
        if (hovered) {
            for (ctx.key_events.items) |*ev| {
                if (ev.kind != .wheel and ev.kind != .hwheel) continue;
                if (ev.alt) {
                    const step: f32 = if (ev.shift) 1 else 5;
                    self.applyVelocityValue(self.velocity_edit + (if (ev.wheel > 0) step else -step));
                    ev.consumed = true;
                    continue;
                }
                self.follow_playhead = false;
                if (ev.kind == .hwheel) {
                    self.scroll_beat = @max(0, self.scroll_beat + ev.wheel * 2.0);
                } else if (ev.ctrl) {
                    const beat_before = self.scroll_beat + @as(f64, mx - grid_x) / self.px_per_beat;
                    self.px_per_beat = std.math.clamp(self.px_per_beat * (if (ev.wheel > 0) @as(f32, 1.15) else @as(f32, 0.87)), 12, 240);
                    self.scroll_beat = @max(0, beat_before - @as(f64, mx - grid_x) / self.px_per_beat);
                } else if (ev.shift) {
                    self.scroll_beat = @max(0, self.scroll_beat - ev.wheel * 2.0);
                } else {
                    const delta_rows: i32 = if (ev.wheel < 0) 3 else -3;
                    self.top_pitch = @intCast(std.math.clamp(self.top_pitch + delta_rows, visible_rows - 1, 116));
                }
            }
        }

        // Middle-button pan
        if (ctx.middle_down and (hovered or self.drag_mode == .pan_view)) {
            if (self.drag_mode != .pan_view) {
                self.drag_mode = .pan_view;
                self.pan_start_x = mx;
                self.pan_start_y = my;
                self.pan_orig_scroll = self.scroll_beat;
                self.pan_orig_top_pitch = self.top_pitch;
            }
        }
        if (self.drag_mode == .pan_view) {
            if (!ctx.middle_down) {
                self.drag_mode = .none;
            } else {
                self.scroll_beat = @max(0, self.pan_orig_scroll - @as(f64, (mx - self.pan_start_x) / self.px_per_beat));
                const drows = @divTrunc(@as(i32, @intFromFloat(self.pan_start_y - my)), @as(i32, @intFromFloat(@max(4, rh))));
                self.top_pitch = @intCast(std.math.clamp(self.pan_orig_top_pitch + drows, visible_rows - 1, 116));
            }
            return;
        }

        const st = ctx.stateOf(ROLL_ID);

        // Right-click delete across whole track
        if (st.right_clicked and track != null and mx >= grid_x and my >= grid_y and my < grid_y + grid_h) {
            const abs_b = self.scroll_beat + @as(f64, mx - grid_x) / self.px_per_beat;
            const p = self.pitchAtDy(ctx, my - grid_y);
            if (p >= 0 and p <= 127) {
                if (self.hitNote(track.?, abs_b, @intCast(p), mx, grid_x, s)) |hit| {
                    self.deleteNoteRef(hit.ref);
                }
            }
        }

        if (self.drag_mode == .strip_play) {
            if (!ctx.mouse_down) {
                self.releaseKey(self.drag_last_pitch, false);
                self.drag_mode = .none;
            } else {
                const p = self.pitchAtDy(ctx, my - grid_y);
                if (p >= 21 and p <= 127 and self.drag_last_pitch != p) {
                    self.releaseKey(self.drag_last_pitch, false);
                    self.drag_last_pitch = @intCast(p);
                    self.startAudition(@intCast(p), self.default_velocity);
                }
            }
            return;
        }

        if (self.drag_mode == .scroll_hbar) {
            if (!ctx.mouse_down) {
                self.drag_mode = .none;
            } else {
                const content_beats = self.contentBeats(project, grid_w);
                const view_beats = @as(f64, grid_w / self.px_per_beat);
                const thumb_w: f32 = @max(32, @min(grid_w - 20, grid_w * @as(f32, @floatCast(view_beats / content_beats))));
                const max_off = @max(0, content_beats - view_beats);
                const ratio = std.math.clamp((mx - grid_x - thumb_w * 0.5) / @max(1, grid_w - 20 - thumb_w), 0, 1);
                self.scroll_beat = ratio * max_off;
                self.follow_playhead = false;
            }
            return;
        }

        // Box selection across whole track
        if (self.drag_mode == .box_select) {
            if (!ctx.mouse_down) {
                self.drag_mode = .none;
            } else {
                self.box_x1 = std.math.clamp(mx, grid_x, grid_x + grid_w);
                self.box_y1 = std.math.clamp(my, grid_y, grid_y + grid_h);
                self.clearSelection();
                if (track) |tr| {
                    for (tr.clips.items) |cl| {
                        for (cl.notes.items, 0..) |n, ni| {
                            const nx0 = grid_x + @as(f32, @floatCast((cl.start + n.start - self.scroll_beat) * self.px_per_beat));
                            const nx1 = nx0 + @as(f32, @floatCast(n.length * self.px_per_beat));
                            const ny0 = grid_y + @as(f32, @floatFromInt(self.top_pitch - @as(i32, n.pitch))) * rh;
                            const ny1 = ny0 + rh;
                            if (nx1 >= self.box_x0 and nx0 <= self.box_x1 and ny1 >= self.box_y0 and ny0 <= self.box_y1) {
                                self.selected_notes.append(self.alloc, .{ .clip = cl, .idx = ni }) catch {};
                                self.selected_note = .{ .clip = cl, .idx = ni };
                            }
                        }
                    }
                }
            }
            return;
        }

        // Ongoing note operations
        if (self.drag_mode != .none) {
            if (!ctx.mouse_down or track == null) {
                self.drag_mode = .none;
            } else {
                const tr = track.?;
                _ = tr;
                self.drag_moved += 1;
                // Auto-scroll while dragging notes near the horizontal edges
                {
                    const dt = std.math.clamp(@as(f64, @floatFromInt(ctx.time_ms -% self.last_auto_scroll_ms)) / 1000.0, 0, 0.032);
                    self.last_auto_scroll_ms = ctx.time_ms;
                    const edge = 40 * ctx.scale;
                    var dir: f64 = 0;
                    if (mx >= grid_x + grid_w - edge) {
                        dir = @as(f64, (mx - (grid_x + grid_w - edge)) / edge);
                    } else if (mx <= grid_x + edge) {
                        dir = -@as(f64, (grid_x + edge - mx) / edge);
                    }
                    if (dir != 0) {
                        self.scroll_beat = @max(0, self.scroll_beat + dir * (@as(f64, grid_w) / @as(f64, self.px_per_beat)) * 1.2 * dt);
                        self.clampScroll(project, grid_w);
                    }
                }
                const cur_abs_b = self.scroll_beat + @as(f64, mx - grid_x) / self.px_per_beat;
                const fine = (@as(u16, @bitCast(GetKeyState(0x10))) & 0x8000) != 0;
                switch (self.drag_mode) {
                    .move_notes => {
                        const db = cur_abs_b - self.drag_anchor_beat;
                        const dp = self.pitchAtDy(ctx, my - grid_y) - self.drag_anchor_pitch;
                        if (!self.drag_undo_pushed and (@abs(db) > 0.01 or dp != 0)) {
                            if (self.on_edit_start) |cb| cb();
                            self.drag_undo_pushed = true;
                        }
                        for (self.selected_notes.items, 0..) |ref, pos| {
                            if (pos >= self.orig_starts.items.len or pos >= self.orig_clips.items.len) continue;
                            if (ref.idx >= ref.clip.notes.items.len) continue;
                            const n = &ref.clip.notes.items[ref.idx];
                            const cl = ref.clip;
                            const raw_abs = self.orig_starts.items[pos] + db;
                            // Snap in absolute beat space so notes crossing clip boundaries align cleanly
                            const snapped_abs = if (fine) raw_abs else @round(raw_abs / self.snap_beats) * self.snap_beats;
                            const new_rel = @max(0, @round((snapped_abs - cl.start) * 64) / 64);
                            n.start = new_rel;
                            const new_p = std.math.clamp(@as(i32, self.orig_pitches.items[pos]) + dp, 21, 108);
                            n.pitch = @intCast(new_p);
                            if (n.start + n.length > cl.length) cl.length = @ceil(n.start + n.length);
                        }
                        if (self.selected_note) |ref| {
                            if (ref.idx < ref.clip.notes.items.len) {
                                const n = ref.clip.notes.items[ref.idx];
                                if (self.preview_pitch == null or self.preview_pitch.? != n.pitch) {
                                    self.startAudition(n.pitch, n.velocity);
                                }
                            }
                        }
                    },
                    .resize_note, .draw_note => {
                        // Push undo BEFORE the first length mutation so Ctrl+Z restores
                        // the original note length rather than an already-resized value.
                        if (!self.drag_undo_pushed and self.drag_mode == .resize_note) {
                            if (self.on_edit_start) |cb| cb();
                            self.drag_undo_pushed = true;
                        }
                        const ref = self.drag_ref;
                        if (ref.idx < ref.clip.notes.items.len) {
                            const n = &ref.clip.notes.items[ref.idx];
                            const abs_end = cur_abs_b;
                            var new_len = self.snap(abs_end - (ref.clip.start + n.start), fine);
                            const min_len = if (fine) 0.125 else self.snap_beats;
                            if (new_len < min_len) new_len = min_len;
                            n.length = new_len;
                            if (n.start + n.length > ref.clip.length) ref.clip.length = @ceil((n.start + n.length) * 2) / 2;
                        }
                    },
                    else => {},
                }
            }
            return;
        }

        if (!st.just_pressed or ctx.middle_down) return;

        // 1. Ruler click -> seek only
        if (my < grid_y and my >= rect.y and mx >= grid_x) {
            const b = self.scroll_beat + @as(f64, mx - grid_x) / self.px_per_beat;
            self.seek_requested_flag = true;
            self.seek_target_sec = @max(0, b) * project.secondsPerBeat();
            return;
        }

        // 2. Left piano key strip -> audition with glide
        if (mx < grid_x and my >= grid_y and my < grid_y + grid_h) {
            const p = self.pitchAtDy(ctx, my - grid_y);
            if (p >= 21 and p <= 127) {
                self.drag_mode = .strip_play;
                self.drag_last_pitch = @intCast(p);
                self.startAudition(@intCast(p), self.default_velocity);
            }
            return;
        }

        // 3. Bottom scrollbar
        if (my >= rect.bottom() - scroll_h - 2 and mx >= grid_x) {
            const content_beats = self.contentBeats(project, grid_w);
            const view_beats = @as(f64, grid_w / self.px_per_beat);
            const thumb_w: f32 = @max(32, @min(grid_w - 20, grid_w * @as(f32, @floatCast(view_beats / content_beats))));
            const max_off = @max(0, content_beats - view_beats);
            const ratio = std.math.clamp((mx - grid_x - thumb_w * 0.5) / @max(1, grid_w - 20 - thumb_w), 0, 1);
            self.scroll_beat = ratio * max_off;
            self.follow_playhead = false;
            self.drag_mode = .scroll_hbar;
            return;
        }

        // 4. Grid interaction (whole track, absolute beats)
        if (mx >= grid_x and my >= grid_y and my < grid_y + grid_h and track != null) {
            const tr = track.?;
            const abs_b = self.scroll_beat + @as(f64, mx - grid_x) / self.px_per_beat;
            const row_pitch = self.pitchAtDy(ctx, my - grid_y);
            const ctrl = (@as(u16, @bitCast(GetKeyState(0x11))) & 0x8000) != 0;

            const hit = if (row_pitch >= 0 and row_pitch <= 127)
                self.hitNote(tr, abs_b, @intCast(row_pitch), mx, grid_x, s)
            else
                null;

            if (hit) |h| {
                const ref = h.ref;
                const n = ref.clip.notes.items[ref.idx];
                if (ctrl) {
                    self.toggleSelect(ref);
                } else if (!self.isSelected(ref)) {
                    self.clearSelection();
                    self.selected_notes.append(self.alloc, ref) catch {};
                    self.selected_note = ref;
                }
                self.drag_ref = ref;
                self.drag_anchor_beat = abs_b;
                self.drag_anchor_pitch = row_pitch;
                self.last_auto_scroll_ms = ctx.time_ms;
                self.pushOrigForSelection();
                self.drag_moved = 0;
                self.drag_undo_pushed = false;

                self.drag_mode = if (self.tool == .draw and h.resize and !ctrl) .resize_note else .move_notes;
                self.startAudition(n.pitch, n.velocity);
            } else if (self.tool == .select) {
                if (!ctrl) self.clearSelection();
                self.drag_mode = .box_select;
                self.box_x0 = mx;
                self.box_y0 = my;
                self.box_x1 = mx;
                self.box_y1 = my;
            } else if (row_pitch >= 21 and row_pitch <= 108 and abs_b >= 0) {
                if (self.on_edit_start) |cb| cb();
                self.clearSelection();
                const default_len = self.snap_beats;
                const abs_start = self.snapFloor(abs_b, false);
                const cl = self.clipForAbsBeat(project, tr, abs_start) orelse return;
                const rel_start = @max(0, abs_start - cl.start);
                if (findNoteAt(cl, rel_start + 0.001, @intCast(row_pitch))) |existing| {
                    const r = NoteRef{ .clip = cl, .idx = existing };
                    self.selected_notes.append(self.alloc, r) catch {};
                    self.selected_note = r;
                    self.drag_ref = r;
                } else {
                    cl.notes.append(project.alloc(), .{
                        .pitch = @intCast(row_pitch),
                        .start = rel_start,
                        .length = default_len,
                        .velocity = self.default_velocity,
                        .muted = false,
                    }) catch return;
                    const r = NoteRef{ .clip = cl, .idx = cl.notes.items.len - 1 };
                    self.selected_notes.append(self.alloc, r) catch {};
                    self.selected_note = r;
                    self.drag_ref = r;
                }
                if (rel_start + default_len > cl.length) cl.length = @ceil((rel_start + default_len) * 2) / 2;
                self.drag_anchor_beat = abs_b;
                self.last_auto_scroll_ms = ctx.time_ms;
                self.drag_mode = .draw_note;
                self.startAudition(@intCast(row_pitch), self.default_velocity);
            }
        }
    }

    fn handleKeyboardInput(self: *PianoPanel, ctx: *cpui.Context) void {
        const rect = self.last_kb_rect;
        if (rect.w < 20 or rect.h < 10) return;
        const kb_state = ctx.stateOf(KB_ID);
        const mx = ctx.mouse_x;
        const my = ctx.mouse_y;
        const kr = kbRect(ctx, rect);
        const in_kb = kr.contains(mx, my);

        const white_count = countWhiteKeys(KB_MIN, KB_MAX);
        const kw = kr.w / @as(f32, @floatFromInt(white_count));

        if (kb_state.just_pressed and in_kb and !ctx.middle_down) {
            if (hitKeyboardKey(kr, mx, my, KB_MIN, KB_MAX, kw)) |pitch| {
                self.startAudition(pitch, self.default_velocity);
                self.kb_held_by_mouse = pitch;
            }
        }
        if (self.kb_held_by_mouse) |held| {
            if (!ctx.mouse_down) {
                self.releaseKey(held, false);
                self.kb_held_by_mouse = null;
            } else if (!in_kb) {
                self.releaseKey(held, false);
                self.kb_held_by_mouse = null;
            } else if (in_kb) {
                if (hitKeyboardKey(kr, mx, my, KB_MIN, KB_MAX, kw)) |p| {
                    if (p != held) {
                        self.releaseKey(held, false);
                        self.startAudition(p, self.default_velocity);
                        self.kb_held_by_mouse = p;
                    }
                }
            }
        }
    }

    // ==================== Draw ====================

    fn drawRollCb(cnv: *cpui.Canvas, ctx: *cpui.Context, rect: cpui.Rect, user: ?*anyopaque) void {
        const self: *PianoPanel = @ptrCast(@alignCast(user.?));
        self.last_roll_rect = rect;
        if (g_ui_project) |proj| self.drawRoll(cnv, ctx, rect, proj);
    }

    fn drawKeyboardCb(cnv: *cpui.Canvas, ctx: *cpui.Context, rect: cpui.Rect, user: ?*anyopaque) void {
        const self: *PianoPanel = @ptrCast(@alignCast(user.?));
        self.last_kb_rect = rect;
        self.drawKeyboard(cnv, ctx, rect);
    }

    fn drawRoll(self: *PianoPanel, cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, project: *model.Project) void {
        const track = self.findTrack(project);
        const s = ctx.scale;
        const strip_w = 68 * s;
        const ruler_h = 26 * s;
        const scroll_h = 12 * s;
        const rh = self.rowH(ctx);
        const grid_x = r.x + strip_w;
        const grid_y = r.y + ruler_h;
        const grid_w = @max(10, r.w - strip_w);
        const grid_h = @max(10, r.h - ruler_h - scroll_h);
        const old_clip = cnv.pushClip(r);
        defer cnv.setClip(old_clip);

        cnv.fillRect(r, 0x101622);
        const bottom_pitch = self.top_pitch - @as(i32, @intFromFloat(@floor(grid_h / rh))) + 1;

        // Pitch rows
        const lo1: usize = @intCast(@max(0, bottom_pitch));
        const hi1: usize = @intCast(@min(127, self.top_pitch));
        for (lo1..hi1 + 1) |pu_us| {
            const pu: u8 = @intCast(pu_us);
            const row_idx = self.top_pitch - @as(i32, pu);
            const y = grid_y + @as(f32, @floatFromInt(row_idx)) * rh;
            cnv.fillRect(cpui.Rect.init(grid_x, y, grid_w, rh), if (isBlackKey(pu)) 0x111826 else 0x192233);
            if (pu % 12 == 0) cnv.fillRect(cpui.Rect.init(grid_x, y + rh - 1, grid_w, 1.2), 0x35476c);
        }

        // Continuous grid lines (whole song, no clip borders)
        const start_beat_f = self.scroll_beat;
        const end_beat_f = self.scroll_beat + @as(f64, grid_w) / self.px_per_beat;
        const bpb: f64 = @floatFromInt(@max(1, project.beats_per_bar));

        if (self.px_per_beat * self.snap_beats >= 7) {
            var sb = @floor(start_beat_f / self.snap_beats) * self.snap_beats;
            while (sb <= end_beat_f) : (sb += self.snap_beats) {
                const x = grid_x + @as(f32, @floatCast((sb - self.scroll_beat) * @as(f64, self.px_per_beat)));
                if (@abs(@round(sb) - sb) > 1e-5) cnv.fillRect(cpui.Rect.init(x, grid_y, 1, grid_h), 0x1b2538);
            }
        }
        var b = @floor(start_beat_f);
        while (b <= end_beat_f) : (b += 1) {
            const x = grid_x + @as(f32, @floatCast((b - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const is_bar = @abs(@mod(b, bpb)) < 1e-6;
            cnv.fillRect(cpui.Rect.init(x, grid_y, if (is_bar) 1.5 else 1, grid_h), if (is_bar) 0x475b86 else 0x2b3954);
            const bar_px = self.px_per_beat * bpb;
            const step_bars: i64 = if (bar_px >= 70) 1 else if (bar_px >= 35) 2 else if (bar_px >= 18) 4 else 8;
            const bar_i = @as(i64, @intFromFloat(b / bpb));
            if (is_bar and @mod(bar_i, step_bars) == 0) {
                var nb: [16]u8 = undefined;
                const lbl = std.fmt.bufPrint(&nb, "{d}", .{bar_i + 1}) catch "";
                _ = ctx.fonts.draw(cnv, x + 4 * s, r.y + 5 * s, lbl, ctx.s(11), 0xd7e0f5, true);
                if (bar_px * @as(f32, @floatFromInt(step_bars)) >= 140) {
                    const sub_lbl = std.fmt.bufPrint(&nb, ".{d}", .{@as(i64, @intFromFloat(@mod(b, bpb))) + 1}) catch "";
                    _ = ctx.fonts.draw(cnv, x + 4 * s + ctx.fonts.measure(lbl, ctx.s(11), true), r.y + 6 * s, sub_lbl, ctx.s(9), 0x8c9ab8, false);
                }
            }
        }

        // Notes from ALL clips of this track, positioned in absolute beats
        if (track) |tr| {
            const col = if (tr.clips.items.len > 0) model.parseHexColor(tr.color) else @as(u32, 0xf59e0b);
            for (tr.clips.items) |cl| {
                for (cl.notes.items, 0..) |n, ni| {
                    if (n.muted) continue;
                    const abs_start = cl.start + n.start;
                    const abs_end = abs_start + n.length;
                    if (abs_end < self.scroll_beat or abs_start > end_beat_f) continue;
                    if (n.pitch > self.top_pitch or n.pitch < bottom_pitch) continue;

                    const nx = grid_x + @as(f32, @floatCast((abs_start - self.scroll_beat) * @as(f64, self.px_per_beat)));
                    const nw = @max(4, @as(f32, @floatCast(n.length * @as(f64, self.px_per_beat))));
                    const ny = grid_y + @as(f32, @floatFromInt(self.top_pitch - @as(i32, n.pitch))) * rh + 1;
                    const nh = @max(4, rh - 2);

                    const is_sel = self.isSelected(.{ .clip = cl, .idx = ni });
                    const nr = cpui.Rect.init(nx + 1, ny, nw - 2, nh);
                    const vel: f32 = std.math.clamp(@as(f32, @floatFromInt(n.velocity)) / 127.0, 0, 1);
                    const note_col = if (is_sel)
                        cpui.render.mixColor(col, 0xffffff, 0.32)
                    else
                        cpui.render.mixColor(cpui.render.mixColor(0x141b29, col, 0.55), cpui.render.mixColor(col, 0xffffff, 0.35), vel);
                    cnv.fillRoundRect(nr, ctx.s(3), note_col);
                    if (is_sel and nw > 14) cnv.fillRect(cpui.Rect.init(nr.right() - 3, ny + 3, 2, nh - 6), 0xfff4dc);
                    if (nw > 28 * s and nh >= 12 * s) {
                        var lb: [8]u8 = undefined;
                        _ = ctx.fonts.draw(cnv, nr.x + 4, ny + (nh - ctx.s(11)) * 0.5, piano.noteName(&lb, n.pitch), ctx.s(9), 0x0e1422, true);
                    }
                }
            }
        }

        // Box selection marquee
        if (self.drag_mode == .box_select) {
            const bx = @min(self.box_x0, self.box_x1);
            const by = @min(self.box_y0, self.box_y1);
            const bw = @abs(self.box_x1 - self.box_x0);
            const bh = @abs(self.box_y1 - self.box_y0);
            cnv.blendRoundRect(cpui.Rect.init(bx, by, bw, bh), 0, cpui.render.withAlpha(0x38bdf8, 0.16));
        }

        // Playhead
        if (project.loopRegion()) |lr| {
            const lx0 = grid_x + @as(f32, @floatCast((lr.start - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const lx1 = grid_x + @as(f32, @floatCast((lr.end - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const x0 = @max(grid_x, lx0);
            const x1 = @min(grid_x + grid_w, lx1);
            if (x1 > x0) {
                cnv.blendRoundRect(cpui.Rect.init(x0, ruler_h - 4 * s, x1 - x0, 4 * s), 0, cpui.render.withAlpha(0x2dd4bf, 0.9));
            }
            for ([_]f32{ lx0, lx1 }) |bx| {
                if (bx >= grid_x and bx <= grid_x + grid_w) {
                    cnv.fillRect(cpui.Rect.init(bx, r.y, 2 * s, grid_y + grid_h - r.y), 0x2dd4bf);
                }
            }
        }

        // Playhead
        const play_beat = g_playhead_sec.* / g_spb;
        if (play_beat >= self.scroll_beat and play_beat <= end_beat_f) {
            const phx = grid_x + @as(f32, @floatCast((play_beat - self.scroll_beat) * @as(f64, self.px_per_beat)));
            cnv.fillRect(cpui.Rect.init(phx, r.y, 2, grid_y + grid_h - r.y), 0x38bdf8);
            cnv.fillRoundRect(cpui.Rect.init(phx - 4 * s, r.y + 1, ctx.s(9), ctx.s(11)), ctx.s(2), 0x38bdf8);
        }

        // Left piano key strip
        cnv.fillRect(cpui.Rect.init(r.x, grid_y, strip_w, grid_h), 0x141b29);
        for (lo1..hi1 + 1) |pu_us| {
            const pu: u8 = @intCast(pu_us);
            const row_idx = self.top_pitch - @as(i32, pu);
            const y = grid_y + @as(f32, @floatFromInt(row_idx)) * rh;
            const held = self.mouse_keys[pu] or self.kb_keys[pu] or self.g_playing_notes[pu];
            const bg: u32 = if (held) 0x8b5cf6 else if (isBlackKey(pu)) 0x222c42 else 0xdde4f0;
            cnv.fillRect(cpui.Rect.init(r.x + 2, y + 1, strip_w - 5, rh - 2), bg);
            if (pu % 12 == 0) {
                var lb: [16]u8 = undefined;
                _ = ctx.fonts.draw(cnv, r.x + 6, y + (rh - ctx.s(11)) * 0.5, piano.noteName(&lb, pu), ctx.s(10), if (held) 0xffffff else 0x1c2538, true);
            }
        }

        // Scrollbar
        const sb_rect = cpui.Rect.init(grid_x, grid_y + grid_h, grid_w, scroll_h);
        const view_beats = @as(f64, grid_w / self.px_per_beat);
        const content_beats = self.contentBeats(project, grid_w);
        const thumb_w: f32 = @max(32, @min(grid_w - 20, grid_w * @as(f32, @floatCast(view_beats / content_beats))));
        const ratio: f32 = @floatCast(std.math.clamp(self.scroll_beat / @max(1, content_beats - view_beats), 0, 1));
        const tx = grid_x + ((grid_w - thumb_w) * ratio);
        cnv.fillRoundRect(cpui.Rect.init(tx, sb_rect.y + 3 * s, thumb_w, scroll_h - 6 * s), ctx.s(3), if (self.drag_mode == .scroll_hbar) 0x8b5cf6 else 0x3a4762);
    }

    fn drawKeyboard(self: *PianoPanel, cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect) void {
        const old_clip = cnv.pushClip(r);
        defer cnv.setClip(old_clip);
        const kr = kbRect(ctx, r);
        const white_count = countWhiteKeys(KB_MIN, KB_MAX);
        const kw = kr.w / @as(f32, @floatFromInt(white_count));
        const s = ctx.scale;

        var w_idx: usize = 0;
        var p: u8 = KB_MIN;
        while (p <= KB_MAX) : (p += 1) {
            if (isBlackKey(p)) continue;
            const kx = kr.x + @as(f32, @floatFromInt(w_idx)) * kw;
            const held = self.mouse_keys[p] or self.kb_keys[p] or self.g_playing_notes[p];
            cnv.fillRoundRect(cpui.Rect.init(kx + 1, kr.y, kw - 2, kr.h), 3 * s, if (held) 0x9d75ff else 0xe8ecf4);
            if (p % 12 == 0) {
                var lb: [12]u8 = undefined;
                _ = ctx.fonts.draw(cnv, kx + 4 * s, kr.bottom() - ctx.s(14), piano.noteName(&lb, p), ctx.s(9), 0x49536b, true);
            }
            w_idx += 1;
        }

        w_idx = 0;
        p = KB_MIN;
        while (p <= KB_MAX) : (p += 1) {
            if (!isBlackKey(p)) {
                w_idx += 1;
                continue;
            }
            const bx = kr.x + @as(f32, @floatFromInt(w_idx)) * kw - kw * 0.30;
            const bw = kw * 0.60;
            const bh = kr.h * 0.60;
            const held = self.mouse_keys[p] or self.kb_keys[p] or self.g_playing_notes[p];
            cnv.fillRoundRect(cpui.Rect.init(bx, kr.y, bw, bh), 3 * s, if (held) 0x8b5cf6 else 0x161c29);
        }
    }
};

pub var g_ui_project: ?*model.Project = null;
pub var g_playhead_sec: *f64 = &g_dummy_ph;
var g_dummy_ph: f64 = 0;
pub var g_spb: f64 = 0.5;

fn findNoteAt(clip: *const model.Clip, beat_in_clip: f64, pitch: u8) ?usize {
    for (clip.notes.items, 0..) |n, i| {
        if (n.pitch == pitch and beat_in_clip >= n.start - 1e-6 and beat_in_clip < n.start + n.length) return i;
    }
    return null;
}

fn isBlackKey(p: u8) bool {
    return switch (p % 12) {
        1, 3, 6, 8, 10 => true,
        else => false,
    };
}

fn countWhiteKeys(lo: u8, hi: u8) usize {
    var c: usize = 0;
    var p = lo;
    while (p <= hi) : (p += 1) if (!isBlackKey(p)) { c += 1; };
    return c;
}

fn hitKeyboardKey(rect: cpui.Rect, mx: f32, my: f32, kb_min: u8, kb_max: u8, kw: f32) ?u8 {
    _ = my;
    const rel = mx - rect.x;
    if (rel < 0 or rel >= rect.w) return null;
    var w_idx: usize = 0;
    var p: u8 = kb_min;
    while (p <= kb_max) : (p += 1) {
        if (!isBlackKey(p)) {
            w_idx += 1;
            continue;
        }
        const bx = @as(f32, @floatFromInt(w_idx)) * kw - kw * 0.30;
        const bw = kw * 0.60;
        if (rel >= bx and rel <= bx + bw) return p;
    }
    const wi: i32 = @intFromFloat(@floor(rel / kw));
    if (wi < 0) return kb_min;
    var cnt: i32 = 0;
    p = kb_min;
    while (p <= kb_max) : (p += 1) {
        if (!isBlackKey(p)) {
            if (cnt == wi) return p;
            cnt += 1;
        }
    }
    return kb_max;
}

fn findNodeByWidget(ctx: *cpui.Context, id: u64) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id != null and ctx.nodes.items[i].widget_id.? == id) return i;
    }
    return ctx.root_idx;
}
