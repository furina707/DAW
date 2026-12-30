//! Interactive arrangement timeline panel for DAW (CPUI customArea).
//! Ergonomics:
//! - Left track header gutter aligned 1:1 with lanes (always shows every track name + M/S state)
//! - Bar + second ruler labels
//! - Click ruler while paused: move playhead only; while playing: jump & keep playing
//! - Click clip: select it; piano clip opens in roll below; click clip while paused does NOT start playback
//! - Drag clip body to move; drag right edge to resize; right-click clip to delete (undoable)
//! - Wheel: horizontal scroll (or Shift+wheel); Ctrl+Wheel: zoom around cursor
//! - Muted tracks are drawn dimmed so you can SEE what is being heard
const std = @import("std");
const cpui = @import("cpui/cpui.zig");
const model = @import("model.zig");

extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;

const TL_ID = cpui.hashId(0x71A1, "arrangement_timeline");

pub const TimelinePanel = struct {
    alloc: std.mem.Allocator,
    px_per_beat: f32 = 34.0,
    scroll_beat: f64 = 0,
    follow_playhead: bool = false,

    selected_track_idx: usize = 0,
    selected_clip_id: []u8 = &.{},

    last_rect: cpui.Rect = .init(0, 0, 0, 0),
    scroll_track: usize = 0,

    drag_kind: enum(u8) { none, move_clip, resize_clip, scroll_hbar } = .none,
    drag_track_idx: usize = 0,
    drag_clip_id: []u8 = &.{},
    drag_start_mouse_x: f32 = 0,
    drag_orig_beat: f64 = 0,
    drag_orig_len: f64 = 0,
    moved_distance: f32 = 0,
    drag_undo_pushed: bool = false,
    loop_drag_mode: enum(u8) { none, start, end, move, create } = .none,
    loop_drag_anchor: f64 = 0,
    loop_drag_orig_start: f64 = 0,
    loop_drag_orig_end: f64 = 0,
    last_auto_scroll_ms: u64 = 0,

    // Requests out to App (processed in App.buildUi)
    want_seek_sec: ?f64 = null, // move playhead (and if was playing, continue playing)
    want_open_clip: ?struct { track_idx: usize, clip_id: []u8 } = null,
    want_undo: bool = false,
    want_clear_selection: bool = false,
    on_edit_start: ?*const fn () void = null,
    dirty_length: bool = false,

    pub fn init(alloc: std.mem.Allocator) TimelinePanel {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *TimelinePanel) void {
        if (self.selected_clip_id.len > 0) self.alloc.free(self.selected_clip_id);
        if (self.drag_clip_id.len > 0) self.alloc.free(self.drag_clip_id);
        if (self.want_open_clip) |oc| self.alloc.free(oc.clip_id);
    }

    fn setStr(dst: *[]u8, alloc: std.mem.Allocator, s: []const u8) void {
        const copy = alloc.dupe(u8, s) catch return;
        if (dst.len > 0) alloc.free(dst.*);
        dst.* = copy;
    }

    pub fn selectClip(self: *TimelinePanel, track_idx: usize, clip: *model.Clip) void {
        self.selected_track_idx = track_idx;
        setStr(&self.selected_clip_id, self.alloc, clip.id);
    }

    pub fn zoomFit(self: *TimelinePanel, project: *model.Project, view_w_logical: f32) void {
        const total_b = @max(16, project.lengthBeats() * 1.05 + 4);
        self.px_per_beat = std.math.clamp(view_w_logical / @as(f32, @floatCast(total_b)), 4, 120);
        self.scroll_beat = 0;
    }

    pub const LANE_H_LOGICAL: f32 = 66;
    pub const RULER_H_LOGICAL: f32 = 28;
    pub const SB_H_LOGICAL: f32 = 12;

    const Layout = struct {
        ruler_h: f32,
        sb_h: f32,
        grid_x: f32,
        grid_w: f32,
        grid_y: f32,
        lanes_h: f32,
        lane_h: f32,
        scroll_track: usize,
    };

    fn getLayout(self: *TimelinePanel, ctx: *cpui.Context, r: cpui.Rect, track_count: usize) Layout {
        const s = ctx.scale;
        const ruler_h = RULER_H_LOGICAL * s;
        const sb_h = SB_H_LOGICAL * s;
        const grid_x = r.x + 1 * s;
        const grid_w = @max(20, r.w - 2 * s);
        const grid_y = r.y + ruler_h;
        const lanes_h = @max(20, r.h - ruler_h - sb_h);
        const lane_h = LANE_H_LOGICAL * s;
        const max_st = if (track_count > 0) (track_count - 1) else 0;
        const st_idx = @min(self.scroll_track, max_st);
        return .{ .ruler_h = ruler_h, .sb_h = sb_h, .grid_x = grid_x, .grid_w = grid_w, .grid_y = grid_y, .lanes_h = lanes_h, .lane_h = lane_h, .scroll_track = st_idx };
    }

    /// Auto-scroll horizontally while dragging near the timeline edges.
    fn autoScroll(self: *TimelinePanel, ctx: *cpui.Context, r: cpui.Rect, L: Layout, mx: f32) void {
        const dt = std.math.clamp(@as(f64, @floatFromInt(ctx.time_ms -% self.last_auto_scroll_ms)) / 1000.0, 0, 0.032);
        self.last_auto_scroll_ms = ctx.time_ms;
        const edge = 40 * ctx.scale;
        var dir: f64 = 0;
        if (mx >= L.grid_x + L.grid_w - edge and mx <= r.right() + 20 * ctx.scale) {
            dir = @as(f64, (mx - (L.grid_x + L.grid_w - edge)) / edge);
        } else if (mx <= L.grid_x + edge and mx >= r.x - 20 * ctx.scale) {
            dir = -@as(f64, (L.grid_x + edge - mx) / edge);
        }
        if (dir != 0) {
            const view_beats = L.grid_w / self.px_per_beat;
            self.scroll_beat = @max(0, self.scroll_beat + dir * view_beats * 1.2 * dt);
            self.follow_playhead = false;
        }
    }

    pub fn build(self: *TimelinePanel, ctx: *cpui.Context, project: *model.Project, playhead_sec: *f64, is_playing: bool) void {
        _ = ctx.customArea(TL_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
        const idx = findNodeByWidget(ctx, TL_ID);
        ctx.attachCustomDraw(idx, drawCallback, self);
        g_tl_project = project;
        playhead_sec_global = playhead_sec;
        self.handleInput(ctx, project, playhead_sec, is_playing);
    }

    fn contentBeats(self: *TimelinePanel, project: *model.Project, grid_w: f32) f64 {
        const view = @as(f64, grid_w / self.px_per_beat);
        const loop_end = if (project.loopRegion()) |lr| lr.end else 0;
        return @max(@as(f64, 32), @max(@max(project.lengthBeats(), loop_end) + 8, view));
    }

    fn clampScroll(self: *TimelinePanel, project: *model.Project, grid_w: f32) void {
        const view = @as(f64, grid_w / self.px_per_beat);
        const max_off = @max(0, self.contentBeats(project, grid_w) - view);
        self.scroll_beat = std.math.clamp(self.scroll_beat, 0, max_off);
    }

    fn handleInput(self: *TimelinePanel, ctx: *cpui.Context, project: *model.Project, playhead_sec: *f64, is_playing: bool) void {
        const r = self.last_rect;
        if (r.w < 20 or r.h < 20) return;
        const L = self.getLayout(ctx, r, project.tracks.items.len);
        self.clampScroll(project, L.grid_w);
        const mx = ctx.mouse_x;
        const my = ctx.mouse_y;
        const hovered = r.contains(mx, my);

        // Ongoing loop region drag (handles / move / Shift+create on ruler)
        if (self.loop_drag_mode != .none) {
            if (!ctx.mouse_down) {
                self.loop_drag_mode = .none;
            } else if (mx >= L.grid_x) {
                self.autoScroll(ctx, r, L, mx);
                self.clampScroll(project, L.grid_w);
                const raw_beat = @max(0, self.scroll_beat + @as(f64, mx - L.grid_x) / self.px_per_beat);
                const beat = @round(raw_beat * 4) / 4;
                switch (self.loop_drag_mode) {
                    .start => {
                        project.loop_start = std.math.clamp(beat, 0, @max(0, project.loop_end - 0.25));
                        project.loop_end = @max(project.loop_end, project.loop_start + 0.25);
                    },
                    .end => {
                        project.loop_end = @max(project.loop_start + 0.25, beat);
                    },
                    .move => {
                        const delta = beat - self.loop_drag_anchor;
                        const len = self.loop_drag_orig_end - self.loop_drag_orig_start;
                        project.loop_start = @max(0, self.loop_drag_orig_start + delta);
                        project.loop_end = project.loop_start + len;
                    },
                    .create => {
                        const a = @round(self.loop_drag_anchor * 4) / 4;
                        project.loop_start = @min(a, beat);
                        project.loop_end = @max(project.loop_start + 0.25, @max(a, beat));
                    },
                    .none => {},
                }
                project.loop_enabled = true;
            }
            return;
        }

        if (hovered) {
            for (ctx.key_events.items) |ev| {
                if (ev.kind != .wheel and ev.kind != .hwheel) continue;
                if (ev.kind == .hwheel or ev.shift) {
                    self.scroll_beat = @max(0, self.scroll_beat - ev.wheel * 4.0);
                    self.follow_playhead = false;
                } else if (ev.ctrl) {
                    const beat_before = self.scroll_beat + @as(f64, mx - L.grid_x) / self.px_per_beat;
                    self.px_per_beat = std.math.clamp(self.px_per_beat * (if (ev.wheel > 0) @as(f32, 1.15) else @as(f32, 0.87)), 3, 180);
                    self.scroll_beat = @max(0, beat_before - @as(f64, mx - L.grid_x) / self.px_per_beat);
                    self.follow_playhead = false;
                } else {
                    // Vertical wheel over timeline scrolls track list vertically (matches left track headers)
                    const max_st = if (project.tracks.items.len > 0) project.tracks.items.len - 1 else 0;
                    const delta: i32 = if (ev.wheel < 0) 1 else -1;
                    const cur: i32 = @intCast(self.scroll_track);
                    self.scroll_track = @intCast(std.math.clamp(cur + delta, 0, @as(i32, @intCast(max_st))));
                }
            }
        }

        // Delete selected clip with Delete key
        for (ctx.key_events.items) |ev| {
            if (ev.kind == .key_down and !ev.consumed and ev.key == .delete and hovered and self.selected_clip_id.len > 0 and !isTyping(ctx)) {
                if (self.projectFindClip(project)) |cl| {
                    if (self.on_edit_start) |cb| cb() else self.want_undo = true;
                    _ = project.removeClip(cl);
                    self.want_clear_selection = true;
                    if (self.selected_clip_id.len > 0) {
                        self.alloc.free(self.selected_clip_id);
                        self.selected_clip_id = &.{};
                    }
                }
            }
        }

        const spb = project.secondsPerBeat();

        // Ongoing scrollbar drag
        if (self.drag_kind == .scroll_hbar) {
            if (!ctx.mouse_down or !hovered) {
                self.drag_kind = .none;
            } else {
                const content_beats = self.contentBeats(project, L.grid_w);
                const view_beats = @as(f64, L.grid_w / self.px_per_beat);
                const thumb_w: f32 = @max(24, @min(L.grid_w - 16, L.grid_w * @as(f32, @floatCast(view_beats / content_beats))));
                const max_off = @max(0, content_beats - view_beats);
                const ratio = std.math.clamp((mx - L.grid_x - thumb_w * 0.5) / @max(1, L.grid_w - thumb_w), 0, 1);
                self.scroll_beat = ratio * max_off;
                self.follow_playhead = false;
            }
            return;
        }

        // Ongoing clip drag
        if ((self.drag_kind == .move_clip or self.drag_kind == .resize_clip) and self.drag_track_idx < project.tracks.items.len) {
            if (!ctx.mouse_down) {
                self.drag_kind = .none;
            } else {
                self.autoScroll(ctx, r, L, mx);
                self.clampScroll(project, L.grid_w);
                self.moved_distance = @abs(mx - self.drag_start_mouse_x);
                if (self.moved_distance > 3.0 * ctx.scale) {
                    if (!self.drag_undo_pushed) {
                        if (self.on_edit_start) |cb| cb() else self.want_undo = true;
                        self.drag_undo_pushed = true;
                    }
                    const tr = project.tracks.items[self.drag_track_idx];
                    for (tr.clips.items) |cl| {
                        if (!std.mem.eql(u8, cl.id, self.drag_clip_id)) continue;
                        const delta_b = @as(f64, mx - self.drag_start_mouse_x) / self.px_per_beat;
                        if (self.drag_kind == .move_clip) {
                            const raw_start = self.drag_orig_beat + delta_b;
                            cl.start = @max(0, @round(raw_start * 2.0) / 2.0);
                        } else {
                            const raw_len = self.drag_orig_len + delta_b;
                            cl.length = @max(0.5, @round(raw_len * 4.0) / 4.0);
                        }
                        self.dirty_length = true;
                        break;
                    }
                }
                return;
            }
        }

        // Follow playhead smoothly if enabled
        if (self.follow_playhead and is_playing) {
            const ph_b = playhead_sec.* / spb;
            const view_b = @as(f64, L.grid_w / self.px_per_beat);
            if (ph_b < self.scroll_beat or ph_b > self.scroll_beat + view_b * 0.85) {
                self.scroll_beat = @max(0, ph_b - view_b * 0.1);
            }
        }

        const st = ctx.stateOf(TL_ID);
        if (!st.just_pressed and !st.right_clicked) return;

        // Middle click: fit all clips
        if (ctx.middle_down) {
            self.zoomFit(project, L.grid_w / ctx.scale);
            return;
        }

        // Ruler click -> seek (only auto-play if already playing)
        if (my >= L.grid_y - L.ruler_h and my < L.grid_y and mx >= L.grid_x) {
            const b = self.scroll_beat + @as(f64, mx - L.grid_x) / self.px_per_beat;
            const shift_down = ctx.mouse_shift or (@as(u16, @bitCast(GetKeyState(0x10))) & 0x8000) != 0;
            if (my <= L.grid_y - L.ruler_h + 16 * ctx.scale) {
                if (project.loopRegion()) |lr| {
                const lx0 = L.grid_x + @as(f32, @floatCast((lr.start - self.scroll_beat) * @as(f64, self.px_per_beat)));
                const lx1 = L.grid_x + @as(f32, @floatCast((lr.end - self.scroll_beat) * @as(f64, self.px_per_beat)));
                const grab = 9 * ctx.scale;
                if (@abs(mx - lx0) <= grab) {
                    self.loop_drag_mode = .start;
                    self.last_auto_scroll_ms = ctx.time_ms;
                    project.loop_start = lr.start;
                    project.loop_end = lr.end;
                    return;
                } else if (@abs(mx - lx1) <= grab) {
                    self.loop_drag_mode = .end;
                    self.last_auto_scroll_ms = ctx.time_ms;
                    project.loop_start = lr.start;
                    project.loop_end = lr.end;
                    return;
                } else if (mx > lx0 and mx < lx1 and !shift_down) {
                    self.loop_drag_mode = .move;
                    self.last_auto_scroll_ms = ctx.time_ms;
                    self.loop_drag_anchor = @max(0, b);
                    self.loop_drag_orig_start = lr.start;
                    self.loop_drag_orig_end = lr.end;
                    return;
                }
                }
            }
            if (shift_down) {
                self.loop_drag_mode = .create;
                self.last_auto_scroll_ms = ctx.time_ms;
                self.loop_drag_anchor = @max(0, b);
                project.loop_start = self.loop_drag_anchor;
                project.loop_end = self.loop_drag_anchor + 0.25;
                project.loop_enabled = true;
                return;
            }
            self.want_seek_sec = @max(0, b * spb);
            return;
        }

        // Bottom horizontal scrollbar
        if (my >= L.grid_y + L.lanes_h and mx >= L.grid_x) {
            const content_beats = self.contentBeats(project, L.grid_w);
            const view_beats = @as(f64, L.grid_w / self.px_per_beat);
            const thumb_w: f32 = @max(24, @min(L.grid_w - 16, L.grid_w * @as(f32, @floatCast(view_beats / content_beats))));
            const max_off = @max(0, content_beats - view_beats);
            const ratio = std.math.clamp((mx - L.grid_x - thumb_w * 0.5) / @max(1, L.grid_w - thumb_w), 0, 1);
            self.scroll_beat = ratio * max_off;
            self.follow_playhead = false;
                self.drag_kind = .scroll_hbar;
                self.last_auto_scroll_ms = ctx.time_ms;
                return;
        }

        // Lane click: clip select / drag or empty lane seek-position
        if (my >= L.grid_y and my < L.grid_y + L.lanes_h and mx >= L.grid_x) {
            const local_i = @as(i32, @intFromFloat(@floor((my - L.grid_y) / L.lane_h)));
            if (local_i < 0) return;
            const ti_i = @as(i32, @intCast(L.scroll_track)) + local_i;
            if (ti_i < 0 or ti_i >= project.tracks.items.len) return;
            const ti: usize = @intCast(ti_i);
            self.selected_track_idx = ti;
            const tr = project.tracks.items[ti];
            const click_beat = self.scroll_beat + @as(f64, mx - L.grid_x) / self.px_per_beat;

            var hit: ?*model.Clip = null;
            var k = tr.clips.items.len;
            while (k > 0) {
                k -= 1;
                const cl = tr.clips.items[k];
                if (click_beat >= cl.start and click_beat <= cl.end()) {
                    hit = cl;
                    break;
                }
            }

            if (hit) |cl| {
                self.selectClip(ti, cl);
                const cl_right_x = L.grid_x + @as(f32, @floatCast((cl.end() - self.scroll_beat) * @as(f64, self.px_per_beat)));
                const edge_grab = mx >= cl_right_x - 8 * ctx.scale and cl_right_x <= L.grid_x + L.grid_w + 4;

                if (st.right_clicked) {
                    if (self.on_edit_start) |cb| cb() else self.want_undo = true;
                    _ = project.removeClip(cl);
                    self.want_clear_selection = true;
                    if (self.selected_clip_id.len > 0) self.alloc.free(self.selected_clip_id);
                    self.selected_clip_id = &.{};
                    self.drag_kind = .none;
                    return;
                }

                if (tr.kind == .piano) {
                    if (self.want_open_clip) |oc| self.alloc.free(oc.clip_id);
                    self.want_open_clip = .{ .track_idx = ti, .clip_id = self.alloc.dupe(u8, cl.id) catch &.{} };
                }

                self.drag_kind = if (edge_grab) .resize_clip else .move_clip;
                self.last_auto_scroll_ms = ctx.time_ms;
                self.drag_track_idx = ti;
                setStr(&self.drag_clip_id, self.alloc, cl.id);
                self.drag_start_mouse_x = mx;
                self.drag_orig_beat = cl.start;
                self.drag_orig_len = cl.length;
                self.moved_distance = 0;
                self.drag_undo_pushed = false;
            } else {
                // Click empty timeline area -> move playhead (only play if already playing)
                self.want_seek_sec = @max(0, click_beat * spb);
            }
        }
    }

    fn projectFindClip(self: *TimelinePanel, project: *model.Project) ?*model.Clip {
        return project.findClip(self.selected_clip_id);
    }

    fn isTyping(ctx: *cpui.Context) bool {
        if (ctx.text_input_active) return true;
        if (ctx.focus_id == 0) return false;
        for (ctx.nodes.items) |n| {
            if (n.widget_id != null and n.widget_id.? == ctx.focus_id) {
                if (n.visual) |v| if (v == .text_field) return true;
            }
        }
        return false;
    }

    fn drawCallback(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, user: ?*anyopaque) void {
        const self: *TimelinePanel = @ptrCast(@alignCast(user.?));
        self.last_rect = r;
        if (g_tl_project) |proj| self.draw(cnv, ctx, r, proj);
    }

    fn draw(self: *TimelinePanel, cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, project: *model.Project) void {
        const old_clip = cnv.pushClip(r);
        defer cnv.setClip(old_clip);
        const s = ctx.scale;
        const L = self.getLayout(ctx, r, project.tracks.items.len);
        const spb = project.secondsPerBeat();

        cnv.fillRect(r, 0x0e111a);
        // Compute total visible lanes
        const vis_lanes: usize = @min(project.tracks.items.len -| L.scroll_track, @as(usize, @intFromFloat(@floor(L.lanes_h / L.lane_h))));

        const view_beats = @as(f64, L.grid_w / self.px_per_beat);
        const end_beat = self.scroll_beat + view_beats;
        const bpb: f64 = @floatFromInt(@max(1, project.beats_per_bar));

        // Grid lines
        var b = @floor(self.scroll_beat);
        while (b <= end_beat) : (b += 1) {
            const x = L.grid_x + @as(f32, @floatCast((b - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const is_bar = @abs(@mod(b, bpb)) < 1e-6;
            cnv.fillRect(cpui.Rect.init(x, L.grid_y, if (is_bar) 1.5 else 1, L.lanes_h), if (is_bar) 0x364363 else 0x1e273a);
            // Adaptive label density so labels never overlap
            const bar_px = self.px_per_beat * bpb;
            const step_bars: i64 = if (bar_px >= 70) 1 else if (bar_px >= 35) 2 else if (bar_px >= 18) 4 else 8;
            const bar_num_i = @as(i64, @intFromFloat(b / bpb));
            if (is_bar and @mod(bar_num_i, step_bars) == 0) {
                var nb: [24]u8 = undefined;
                const lbl = std.fmt.bufPrint(&nb, "{d}", .{bar_num_i + 1}) catch "";
                _ = ctx.fonts.draw(cnv, x + 5 * s, r.y + 6 * s, lbl, ctx.s(11), 0xd5def0, true);
                // Show seconds below/right only if plenty of room between labels
                if (bar_px * @as(f32, @floatFromInt(step_bars)) >= 95) {
                    const sec_f: i32 = @intFromFloat(@round(b * spb));
                    var sb_buf: [16]u8 = undefined;
                    const slbl = std.fmt.bufPrint(&sb_buf, "({d}s)", .{sec_f}) catch "";
                    _ = ctx.fonts.draw(cnv, x + 5 * s + ctx.fonts.measure(lbl, ctx.s(11), true) + 6 * s, r.y + 7 * s, slbl, ctx.s(9.5), 0x7d8ba6, false);
                }
            }
        }

        // Track lanes & clips (only visible scroll_track..scroll_track+vis_lanes)
        for (0..vis_lanes) |vi| {
            const ti = L.scroll_track + vi;
            const tr = project.tracks.items[ti];
            const ty = L.grid_y + @as(f32, @floatFromInt(vi)) * L.lane_h;
            const col = model.parseHexColor(tr.color);

            for (tr.clips.items) |cl| {
                const cx = L.grid_x + @as(f32, @floatCast((cl.start - self.scroll_beat) * @as(f64, self.px_per_beat)));
                const cw = @max(4, @as(f32, @floatCast(cl.length * self.px_per_beat)));
                if (cx > L.grid_x + L.grid_w or cx + cw < L.grid_x) continue;
                const x0 = @max(L.grid_x + 1, cx + 1);
                const x1 = @min(L.grid_x + L.grid_w - 1, cx + cw - 1);
                if (x1 <= x0 + 2) continue;

                const is_sel = std.mem.eql(u8, cl.id, self.selected_clip_id);
                const cr = cpui.Rect.init(x0, ty + 4 * s, x1 - x0, @max(8, L.lane_h - 9 * s));

                const base_fill = if (is_sel) col else cpui.render.mixColor(0x1b253a, col, 0.62);
                cnv.fillRoundRect(cr, ctx.s(5), if (tr.muted) cpui.render.mixColor(0x1a2030, col, 0.2) else if (is_sel) cpui.render.mixColor(col, 0xffffff, 0.16) else base_fill);

                // No repeated clip titles: only mini notes / waveform inside the clip
                const body_y = cr.y + 3 * s;
                const body_h = @max(ctx.s(6), cr.bottom() - 3 * s - body_y);
                if (body_h < 4) continue;

                if (tr.kind == .piano and cl.notes.items.len > 0) {
                    var lo: f32 = 127;
                    var hi: f32 = 0;
                    for (cl.notes.items) |n| {
                        lo = @min(lo, @as(f32, @floatFromInt(n.pitch)));
                        hi = @max(hi, @as(f32, @floatFromInt(n.pitch)));
                    }
                    const span = @max(12, hi - lo + 4);
                    const unit_h = @max(1.2, body_h / span * 0.85);
                    for (cl.notes.items) |n| {
                        const nx = cr.x + 2 + @as(f32, @floatCast(n.start / cl.length)) * @max(1, cr.w - 4);
                        const nw = @max(1.5, @as(f32, @floatCast(n.length / cl.length)) * @max(1, cr.w - 4));
                        if (nx > cr.right()) continue;
                        const ny = body_y + (hi + 1 - @as(f32, @floatFromInt(n.pitch))) / span * (body_h - ctx.s(2));
                        // Mini note dots encode velocity via brightness and height
                        const vel: f32 = std.math.clamp(@as(f32, @floatFromInt(n.velocity)) / 127.0, 0, 1);
                        const dot_col: u32 = if (tr.muted) 0x556078 else cpui.render.mixColor(0x6b7b9e, 0xffffff, vel);
                        const dh = @max(1.2, unit_h * (0.45 + 0.55 * vel));
                        cnv.fillRect(cpui.Rect.init(nx, ny + (unit_h - dh) * 0.5, @min(nw, cr.right() - nx), dh), dot_col);
                    }
                } else if (tr.kind != .piano) {
                    if (g_tl_cache) |cache| {
                        if (cache.getPeaks(cl.asset_id)) |peaks| {
                            if (peaks.len > 0) {
                                const asset = project.assets.get(cl.asset_id) orelse continue;
                                const mid = body_y + body_h * 0.5;
                                const hh = body_h * 0.46;
                                var px_i: i32 = @intFromFloat(cr.x + 2);
                                const end_px: i32 = @intFromFloat(cr.right() - 2);
                                const wcol: u32 = if (tr.muted) 0x556078 else 0xd8e2f8;
                                while (px_i < end_px) : (px_i += 2) {
                                    const frac = std.math.clamp((@as(f64, @floatFromInt(px_i)) - @as(f64, cx)) / @max(1, @as(f64, cw)), 0, 1);
                                    const src_sec = cl.offset + frac * @as(f64, cl.length * spb);
                                    const ratio = std.math.clamp(src_sec / @max(0.1, asset.duration), 0, 1);
                                    const bi = @min(peaks.len - 1, @as(usize, @intFromFloat(ratio * @as(f64, @floatFromInt(peaks.len - 1)))));
                                    const pkv = @max(1.0, peaks[bi] * hh);
                                    cnv.fillRect(cpui.Rect.init(@floatFromInt(px_i), mid - pkv, 1.4, pkv * 2), wcol);
                                }
                            }
                        }
                    }
                }
            }
        }

        // Playhead
        if (project.loopRegion()) |lr| {
            const lx0 = L.grid_x + @as(f32, @floatCast((lr.start - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const lx1 = L.grid_x + @as(f32, @floatCast((lr.end - self.scroll_beat) * @as(f64, self.px_per_beat)));
            const x0 = @max(L.grid_x, lx0);
            const x1 = @min(L.grid_x + L.grid_w, lx1);
            if (x1 > x0) {
                cnv.blendRoundRect(cpui.Rect.init(x0, L.grid_y, x1 - x0, L.lanes_h), 0, cpui.render.withAlpha(0x2dd4bf, 0.09));
                cnv.fillRect(cpui.Rect.init(x0, r.y + 1, x1 - x0, 4 * s), 0x2dd4bf);
                if (x1 - x0 > 90 * s) {
                    var lb: [32]u8 = undefined;
                    const txt = std.fmt.bufPrint(&lb, "循环 {d:.0}–{d:.0}", .{ lr.start, lr.end }) catch "";
                    _ = ctx.fonts.draw(cnv, x0 + 6 * s, r.y + 7 * s, txt, ctx.s(9), 0x7ef0da, true);
                }
            }
            for ([_]f32{ lx0, lx1 }, 0..) |bx, hi| {
                if (bx >= L.grid_x and bx <= L.grid_x + L.grid_w) {
                    const active = (hi == 0 and self.loop_drag_mode == .start) or (hi == 1 and self.loop_drag_mode == .end);
                    cnv.fillRect(cpui.Rect.init(bx, r.y, 2 * s, L.ruler_h + L.lanes_h), if (active) 0xffffff else 0x2dd4bf);
                    const grip = cpui.Rect.init(bx - 4 * s, r.y + 1 * s, 9 * s, 14 * s);
                    cnv.fillRoundRect(grip, 3 * s, if (active) 0xffffff else 0x2dd4bf);
                    cnv.fillRect(cpui.Rect.init(bx - 1 * s, r.y + 4 * s, 1.5 * s, 8 * s), 0x0e111a);
                }
            }
        }

        // Playhead
        const ph_b = playhead_sec_global.* / spb;
        const phx = L.grid_x + @as(f32, @floatCast((ph_b - self.scroll_beat) * @as(f64, self.px_per_beat)));
        if (phx >= L.grid_x and phx <= L.grid_x + L.grid_w) {
            cnv.fillRect(cpui.Rect.init(phx, r.y, 2, r.h - L.sb_h - r.y), 0x38bdf8);
            cnv.fillRoundRect(cpui.Rect.init(phx - 5 * s, r.y + 1, ctx.s(11), ctx.s(12)), ctx.s(3), 0x38bdf8);
        }

        // Bottom lane filler if tracks fewer than visible height
        if (vis_lanes * @as(usize, @intFromFloat(L.lane_h)) < @as(usize, @intFromFloat(L.lanes_h))) {
            const fy = L.grid_y + @as(f32, @floatFromInt(vis_lanes)) * L.lane_h;
            cnv.fillRect(cpui.Rect.init(r.x, fy, r.w, L.grid_y + L.lanes_h - fy), 0x101622);
        }

        // Bottom scrollbar
        const content_beats = self.contentBeats(project, L.grid_w);
        const thumb_w: f32 = @max(24, @min(L.grid_w - 16, L.grid_w * @as(f32, @floatCast(view_beats / content_beats))));
        const max_off = @max(0.001, content_beats - view_beats);
        const ratio = std.math.clamp(self.scroll_beat / max_off, 0, 1);
        const tx: f32 = @floatCast(@as(f64, L.grid_x) + (@as(f64, L.grid_w - thumb_w)) * ratio);
        const sby = r.bottom() - L.sb_h + 1 * s;
        cnv.fillRoundRect(cpui.Rect.init(tx, sby + 2 * s, thumb_w, L.sb_h - 5 * s), ctx.s(3), if (self.drag_kind == .scroll_hbar) 0x38bdf8 else 0x3a4762);
    }
};

pub var g_tl_project: ?*model.Project = null;
pub var g_tl_cache: ?*@import("mixer.zig").AssetCache = null;
pub var playhead_sec_global: *f64 = &g_dummy_ph_tl;
var g_dummy_ph_tl: f64 = 0;

fn findNodeByWidget(ctx: *cpui.Context, id: u64) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id != null and ctx.nodes.items[i].widget_id.? == id) return i;
    }
    return ctx.root_idx;
}
