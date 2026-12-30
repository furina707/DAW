//! Custom-drawn track headers (Track Header / TCP), pixel-aligned 1:1 with TimelinePanel lanes.
const std = @import("std");
const cpui = @import("cpui/cpui.zig");
const model = @import("model.zig");
const timeline_ui = @import("timeline_ui.zig");

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;

const TH_ID = cpui.hashId(0x71A2, "track_headers_area");

pub const TrackHeadersPanel = struct {
    last_rect: cpui.Rect = .init(0, 0, 0, 0),
    vol_drag_track: ?usize = null,
    vol_drag_offset: f32 = 0,
    last_vol_click_ms: u64 = 0,
    last_vol_click_track: ?usize = null,

    // Outgoing requests consumed by App.buildUi
    want_open_track: ?usize = null,
    want_delete_track: ?usize = null,

    pub fn build(self: *TrackHeadersPanel, ctx: *cpui.Context, project: *model.Project, tl: *timeline_ui.TimelinePanel) void {
        g_th_project = project;
        g_th_tl = tl;
        _ = ctx.customArea(TH_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
        const idx = findNodeByWidget(ctx, TH_ID);
        ctx.attachCustomDraw(idx, drawCb, self);
        self.handleInput(ctx, project, tl);
    }

    fn laneRect(self: *TrackHeadersPanel, ctx: *cpui.Context, r: cpui.Rect, vi: usize) cpui.Rect {
        const s = ctx.scale;
        _ = self;
        const y = r.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * s + @as(f32, @floatFromInt(vi)) * (timeline_ui.TimelinePanel.LANE_H_LOGICAL * s);
        return cpui.Rect.init(r.x, y, r.w, timeline_ui.TimelinePanel.LANE_H_LOGICAL * s);
    }

    fn btnRects(ctx: *cpui.Context, lr: cpui.Rect) struct { mute: cpui.Rect, solo: cpui.Rect, vol: cpui.Rect, name: cpui.Rect, del: cpui.Rect } {
        const s = ctx.scale;
        const pad = 12 * s;
        const gap = 6 * s;
        const total_w = lr.w - pad * 2;
        const del_w = 18 * s;
        const name_w = total_w - del_w - gap;
        const bh = 19 * s;
        const by = lr.y + lr.h - 24 * s;
        const bx = lr.x + pad;
        return .{
            .name = cpui.Rect.init(bx, lr.y + 5 * s, name_w, 20 * s),
            .del = cpui.Rect.init(bx + name_w + gap, lr.y + 5 * s, del_w, 18 * s),
            .vol = cpui.Rect.init(bx, lr.y + 30 * s, total_w, 8 * s),
            .mute = cpui.Rect.init(bx, by, (total_w - gap) * 0.5, bh),
            .solo = cpui.Rect.init(bx + (total_w - gap) * 0.5 + gap, by, (total_w - gap) * 0.5, bh),
        };
    }

    fn volHit(br: anytype, mx: f32, my: f32) bool {
        const pad = br.vol.h * 1.125;
        return mx >= br.vol.x - 2 and mx <= br.vol.right() + 2 and my >= br.vol.y - pad and my <= br.vol.bottom() + pad;
    }

    fn handleInput(self: *TrackHeadersPanel, ctx: *cpui.Context, project: *model.Project, tl: *timeline_ui.TimelinePanel) void {
        const r = self.last_rect;
        if (r.w < 20 or r.h < 20) return;
        const s = ctx.scale;
        const lanes_y = r.y + timeline_ui.TimelinePanel.RULER_H_LOGICAL * s;
        const lanes_h = @max(0, r.h - timeline_ui.TimelinePanel.RULER_H_LOGICAL * s - timeline_ui.TimelinePanel.SB_H_LOGICAL * s);
        const lane_h = timeline_ui.TimelinePanel.LANE_H_LOGICAL * s;
        const mx = ctx.mouse_x;
        const my = ctx.mouse_y;
        const st = ctx.stateOf(TH_ID);
        const max_st = if (project.tracks.items.len > 0) project.tracks.items.len - 1 else 0;
        const scroll_track = @min(tl.scroll_track, max_st);
        const fine = (@as(u16, @bitCast(GetKeyState(0x10))) & 0x8000) != 0;

        // Ongoing volume fader drag (with grab offset and Shift fine control)
        if (self.vol_drag_track) |vti| {
            if (!ctx.mouse_down) {
                self.vol_drag_track = null;
            } else if (vti < project.tracks.items.len) {
                const lr = self.laneRect(ctx, r, vti -| scroll_track);
                const vr = btnRects(ctx, lr).vol;
                const raw = (mx - vr.x) / @max(1, vr.w) - self.vol_drag_offset;
                if (fine) {
                    const cur = project.tracks.items[vti].volume / 1.5;
                    project.tracks.items[vti].volume = std.math.clamp(cur + (raw - cur) * 0.25, 0, 1) * 1.5;
                } else {
                    project.tracks.items[vti].volume = std.math.clamp(raw, 0, 1) * 1.5;
                }
            }
            return;
        }

        // Wheel over a volume fader adjusts its volume; elsewhere scrolls track list
        if (r.contains(mx, my)) {
            for (ctx.key_events.items) |ev| {
                if (ev.kind != .wheel or ev.ctrl or ev.shift) continue;
                var handled = false;
                if (my >= lanes_y and my < lanes_y + lanes_h) {
                    const vi: usize = @intFromFloat(@floor((my - lanes_y) / lane_h));
                    if (vi + scroll_track < project.tracks.items.len) {
                        const br = btnRects(ctx, self.laneRect(ctx, r, vi));
                        if (volHit(br, mx, my)) {
                            const step: f32 = if ((@as(u16, @bitCast(GetKeyState(0x10))) & 0x8000) != 0) 0.01 else 0.05;
                            const tr = project.tracks.items[scroll_track + vi];
                            tr.volume = std.math.clamp(tr.volume + (if (ev.wheel < 0) step else -step), 0, 1.5);
                            handled = true;
                        }
                    }
                }
                if (!handled) {
                    const delta: i32 = if (ev.wheel < 0) 1 else -1;
                    tl.scroll_track = @intCast(std.math.clamp(@as(i32, @intCast(scroll_track)) + delta, 0, @as(i32, @intCast(max_st))));
                }
            }
        }

        if (!st.just_pressed or ctx.middle_down) return;
        if (my < lanes_y or my >= lanes_y + lanes_h or mx < r.x or mx > r.right()) return;
        const local_i: i32 = @intFromFloat(@floor((my - lanes_y) / lane_h));
        const ti_i = @as(i32, @intCast(scroll_track)) + local_i;
        if (ti_i < 0 or ti_i >= project.tracks.items.len) return;
        const ti: usize = @intCast(ti_i);
        const tr = project.tracks.items[ti];
        const lr = self.laneRect(ctx, r, ti - scroll_track);
        const br = btnRects(ctx, lr);

        tl.selected_track_idx = ti;

        if (br.del.contains(mx, my)) {
            self.want_delete_track = ti;
            self.vol_drag_track = null;
        } else if (br.mute.contains(mx, my)) {
            tr.muted = !tr.muted;
        } else if (br.solo.contains(mx, my)) {
            tr.solo = !tr.solo;
        } else if (volHit(br, mx, my)) {
            const now = GetTickCount64();
            const is_double = self.last_vol_click_track == ti and now -% self.last_vol_click_ms < 350;
            self.last_vol_click_ms = now;
            self.last_vol_click_track = ti;
            if (is_double) {
                tr.volume = 0.85; // double-click resets to default
                self.last_vol_click_track = null;
                return;
            }
            const vr = br.vol;
            const ratio = std.math.clamp((mx - vr.x) / @max(1, vr.w), 0, 1);
            const cur_ratio = tr.volume / 1.5;
            // Grab the knob without jumping if clicked near it; otherwise jump to click.
            self.vol_drag_offset = if (@abs(ratio - cur_ratio) < 0.06) ratio - cur_ratio else 0;
            self.vol_drag_track = ti;
            tr.volume = std.math.clamp(ratio - self.vol_drag_offset, 0, 1) * 1.5;
        } else if (tr.kind == .piano) {
            self.want_open_track = ti;
            tr.muted = false;
        }
    }

    fn drawCb(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, user: ?*anyopaque) void {
        const self: *TrackHeadersPanel = @ptrCast(@alignCast(user.?));
        self.last_rect = r;
        if (g_th_project) |proj| {
            if (g_th_tl) |tl| self.draw(cnv, ctx, r, proj, tl);
        }
    }

    fn draw(self: *TrackHeadersPanel, cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, project: *model.Project, tl: *timeline_ui.TimelinePanel) void {
        const old_clip = cnv.pushClip(r);
        defer cnv.setClip(old_clip);
        const s = ctx.scale;

        const hdr_h = timeline_ui.TimelinePanel.RULER_H_LOGICAL * s;
        const lanes_h = @max(0, r.h - hdr_h - timeline_ui.TimelinePanel.SB_H_LOGICAL * s);
        const lane_h = timeline_ui.TimelinePanel.LANE_H_LOGICAL * s;
        const max_st = if (project.tracks.items.len > 0) project.tracks.items.len - 1 else 0;
        const scroll_track = @min(tl.scroll_track, max_st);
        const vis_count: usize = @min(project.tracks.items.len -| scroll_track, @as(usize, @intFromFloat(@floor(lanes_h / lane_h))));

        for (0..vis_count) |vi| {
            const ti = scroll_track + vi;
            const tr = project.tracks.items[ti];
            const lr = self.laneRect(ctx, r, vi);
            const col = model.parseHexColor(tr.color);
            const is_sel = tl.selected_track_idx == ti;

            if (is_sel) cnv.fillRoundRect(cpui.Rect.init(lr.x + 4 * s, lr.y + 3 * s, lr.w - 8 * s, lr.h - 6 * s), ctx.s(8), 0x161d2d);

            const br = btnRects(ctx, lr);
            _ = ctx.fonts.draw(cnv, br.name.x, br.name.y + 1 * s, tr.name, ctx.s(12), if (tr.muted) 0x7d88a0 else 0xf0f4ff, true);

            // Delete track (×) button
            const hov_del = br.del.contains(ctx.mouse_x, ctx.mouse_y);
            cnv.fillRoundRect(br.del, ctx.s(5), if (hov_del) 0xd94362 else 0x1e2638);
            _ = ctx.fonts.drawCentered(cnv, br.del, "×", ctx.s(12), if (hov_del) 0xffffff else 0x8c9ab8, true);

            // Volume fader with draggable knob
            const hov_vol = volHit(br, ctx.mouse_x, ctx.mouse_y) or self.vol_drag_track == ti;
            cnv.fillRoundRect(br.vol, br.vol.h * 0.5, 0x1c2436);
            const vratio = std.math.clamp(tr.volume / 1.5, 0, 1);
            const fill_w = br.vol.w * vratio;
            if (fill_w > 1) cnv.fillRoundRect(cpui.Rect.init(br.vol.x, br.vol.y, fill_w, br.vol.h), br.vol.h * 0.5, if (tr.muted) 0x5b6478 else col);
            const knob_w = 7 * s;
            const knob_h = 14 * s;
            const knob_x = std.math.clamp(br.vol.x + fill_w - knob_w * 0.5, br.vol.x, br.vol.right() - knob_w);
            const knob_y = br.vol.y + (br.vol.h - knob_h) * 0.5;
            cnv.fillRoundRect(cpui.Rect.init(knob_x, knob_y, knob_w, knob_h), 3 * s, if (hov_vol) 0xffffff else 0xd6dff0);
            if (hov_vol) {
                var vb: [16]u8 = undefined;
                const vtxt = std.fmt.bufPrint(&vb, "{d:.0}%", .{tr.volume * 100.0}) catch "";
                _ = ctx.fonts.draw(cnv, br.del.x - 42 * s, br.name.y + 2 * s, vtxt, ctx.s(9), 0x9d75ff, true);
            }

            const hov_m = br.mute.contains(ctx.mouse_x, ctx.mouse_y);
            const hov_s = br.solo.contains(ctx.mouse_x, ctx.mouse_y);
            drawSmallBtn(cnv, ctx, br.mute, "M",
                if (tr.muted) 0xd94362 else if (hov_m) 0x2e3b56 else 0x1f283a,
                if (tr.muted or hov_m) 0xffffff else 0x8c9ab8);
            drawSmallBtn(cnv, ctx, br.solo, "S",
                if (tr.solo) 0xd99a26 else if (hov_s) 0x2e3b56 else 0x1f283a,
                if (tr.solo or hov_s) 0xffffff else 0x8c9ab8);
        }
    }

    fn drawSmallBtn(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, txt: []const u8, bg: ?u32, fg: u32) void {
        if (bg) |c| cnv.fillRoundRect(r, ctx.s(6), c);
        _ = ctx.fonts.drawCentered(cnv, r, txt, ctx.s(10), fg, false);
    }
};

var g_th_project: ?*model.Project = null;
var g_th_tl: ?*timeline_ui.TimelinePanel = null;

fn findNodeByWidget(ctx: *cpui.Context, id: u64) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id != null and ctx.nodes.items[i].widget_id.? == id) return i;
    }
    return ctx.root_idx;
}