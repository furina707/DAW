//! DAW-style icon transport console for ToneStudio.
//! Renders a rounded console bar with play/pause, stop, rewind, monospace
//! cyan-green playhead time + "播放位置", playing progress bar, paused badge,
//! and an editable numeric BPM card. Drawing and hit-testing share one geometry.
const std = @import("std");
const cpui = @import("cpui/cpui.zig");

pub const TransportState = enum(u8) { stopped, playing, paused };
pub const Hit = enum(u8) { none, play, rewind, loop, bpm };

pub const Rects = struct {
    play: cpui.Rect,
    stop: cpui.Rect,
    rewind: cpui.Rect,
    loop: cpui.Rect,
    bpm: cpui.Rect,
    bar: cpui.Rect,
};

/// Compute all interactive and decorative rects in physical pixels.
pub fn rects(ctx: *cpui.Context, r: cpui.Rect) Rects {
    const s = ctx.scale;
    const sz = 44 * s;
    const gap = 5 * s; // tight, unified button group
    // Title (smaller 14px + note icon) ~96 logical px, then natural spacing (no hard divider)
    const play_x = r.x + 126 * s;
    const rew_x = play_x + sz + gap;
    const loop_x = rew_x + sz + gap;
    const bpm_w = 80 * s;
    const bpm_h = 46 * s;
    // Leave room at top-right for the borderless window's close (×) button
    const bpm_x = r.right() - 58 * s - bpm_w;
    return .{
        .play = .init(play_x, r.y + (r.h - sz) * 0.5, sz, sz),
        .stop = .init(0, 0, 0, 0), // merged into play/pause
        .rewind = .init(rew_x, r.y + (r.h - sz) * 0.5, sz, sz),
        .loop = .init(loop_x, r.y + (r.h - sz) * 0.5, sz, sz),
        .bpm = .init(bpm_x, r.y + (r.h - bpm_h) * 0.5, bpm_w, bpm_h),
        .bar = r,
    };
}

pub fn drawIcon(cnv: *cpui.Canvas, icon: cpui.IconKind, rect: cpui.Rect, fg: u32, s: f32) void {
    const cx = rect.centerX();
    const cy = rect.centerY();
    switch (icon) {
        .play => cnv.fillTriangle(
            .{ .x = cx - 6 * s, .y = cy - 9 * s },
            .{ .x = cx - 6 * s, .y = cy + 9 * s },
            .{ .x = cx + 9 * s, .y = cy },
            fg,
        ),
        .pause => {
            cnv.fillRect(cpui.Rect.init(cx - 7 * s, cy - 9 * s, 5 * s, 18 * s), fg);
            cnv.fillRect(cpui.Rect.init(cx + 2 * s, cy - 9 * s, 5 * s, 18 * s), fg);
        },
        .stop => cnv.fillRoundRect(cpui.Rect.init(cx - 8 * s, cy - 8 * s, 16 * s, 16 * s), 2 * s, fg),
        .rewind => {
            cnv.fillRect(cpui.Rect.init(cx - 10 * s, cy - 9 * s, 3 * s, 18 * s), fg);
            cnv.fillTriangle(
                .{ .x = cx + 8 * s, .y = cy - 9 * s },
                .{ .x = cx + 8 * s, .y = cy + 9 * s },
                .{ .x = cx - 6 * s, .y = cy },
                fg,
            );
        },
        .loop => {
            cnv.strokeRoundRect(cpui.Rect.init(cx - 10 * s, cy - 7 * s, 20 * s, 14 * s), 6 * s, 2.0 * s, cpui.render.withAlpha(fg, 1.0));
            cnv.fillTriangle(
                .{ .x = cx + 6 * s, .y = cy - 11 * s },
                .{ .x = cx + 12 * s, .y = cy - 7 * s },
                .{ .x = cx + 5 * s, .y = cy - 3 * s },
                fg,
            );
        },
    }
}

pub fn drawButton(cnv: *cpui.Canvas, rect: cpui.Rect, icon: cpui.IconKind, accent: bool, hovered: bool, pressed: bool, s: f32) void {
    const bg: u32 = if (accent)
        (if (pressed) 0x7344dc else if (hovered) 0x9d75ff else 0x8b5cf6)
    else
        (if (pressed) 0x2f3c58 else if (hovered) 0x2b3750 else 0x222c40);
    const fg: u32 = if (accent) 0xffffff else 0xe4ebf8;
    cnv.fillRoundRect(rect, 11 * s, bg);
    drawIcon(cnv, icon, rect, fg, s);
}

pub fn draw(
    cnv: *cpui.Canvas,
    ctx: *cpui.Context,
    r: cpui.Rect,
    state: TransportState,
    playhead_sec: f64,
    project_len_sec: f64,
    time_txt: []const u8,
    bpm_txt: []const u8,
    bpm_focused: bool,
    loop_active: bool,
    hover: Hit,
    pressed: Hit,
) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    const R = rects(ctx, r);

    // Console shell (rounded, subtle border)
    cnv.fillRoundRect(r, 12 * s, 0x141b2a);
    cnv.strokeRoundRect(r, 12 * s, 1.0 * s, cpui.render.withAlpha(0x283347, 1));
    // Left purple accent bar when paused
    if (state == .paused) {
        cnv.fillRoundRect(cpui.Rect.init(r.x + 1 * s, r.y + 8 * s, 3 * s, r.h - 16 * s), 2 * s, 0x8b5cf6);
    }

    // Compact title with vector musical note (14px)
    const note_x = r.x + 20 * s;
    const note_y = r.y + r.h * 0.5 + 2 * s;
    cnv.fillCircle(note_x, note_y, 3.5 * s, cpui.render.withAlpha(0x9d75ff, 1));
    cnv.fillRect(cpui.Rect.init(note_x + 2.6 * s, note_y - 12 * s, 1.8 * s, 12 * s), 0x9d75ff);
    cnv.fillTriangle(
        .{ .x = note_x + 4.2 * s, .y = note_y - 12 * s },
        .{ .x = note_x + 4.2 * s, .y = note_y - 6 * s },
        .{ .x = note_x + 10 * s, .y = note_y - 9 * s },
        0x9d75ff,
    );
    _ = ctx.fonts.draw(cnv, r.x + 35 * s, r.y + (r.h - 16 * s) * 0.5 - 2 * s, "音序工坊", 14 * s, 0x9d75ff, true);

    // One soft divider separating the tight transport group from the time readout
    const sep_y = r.y + 18 * s;
    const sep_h = r.h - 36 * s;
    const sep2 = R.loop.right() + 20 * s;
    const sep3 = R.bpm.x - 24 * s;
    cnv.fillRect(cpui.Rect.init(sep2, sep_y, 1.0 * s, sep_h), 0x263147);

    // Transport buttons (tight 5px group, no hard divider from title)
    const main_icon: cpui.IconKind = if (state == .playing) .pause else .play;
    drawButton(cnv, R.play, main_icon, true, hover == .play, pressed == .play, s);
    drawButton(cnv, R.rewind, .rewind, false, hover == .rewind, pressed == .rewind, s);
    drawButton(cnv, R.loop, .loop, loop_active, hover == .loop, pressed == .loop, s);

    // Centered monospace playhead time (compact 22px, less empty space)
    const time_size = 22 * s;
    const time_h = ctx.fonts.lineHeight(time_size, false);
    const time_w = ctx.fonts.measureMono(time_txt, time_size);
    const center_x = (sep2 + sep3) * 0.5;
    const time_x = center_x - time_w * 0.5;
    const time_y = r.y + (r.h - time_h - 13 * s) * 0.5 - 1 * s;
    _ = ctx.fonts.drawMono(cnv, time_x, time_y, time_txt, time_size, 0x35d6bb);
    const cap = "播放位置";
    const cap_w = ctx.fonts.measure(cap, 10 * s, false);
    _ = ctx.fonts.draw(cnv, center_x - cap_w * 0.5, time_y + time_h + 1 * s, cap, 10 * s, 0x8c9ab8, false);

    // Unified numeric BPM input card (same radius/gray family as other controls)
    cnv.fillRoundRect(R.bpm, 9 * s, 0x222c40);
    cnv.strokeRoundRect(R.bpm, 9 * s, 1.0 * s, cpui.render.withAlpha(if (bpm_focused) 0x8b5cf6 else 0x2e3a52, 1));
    const bpm_size = 18 * s;
    const bpm_w = ctx.fonts.measureMono(bpm_txt, bpm_size);
    _ = ctx.fonts.drawMono(cnv, R.bpm.centerX() - bpm_w * 0.5, R.bpm.y + 6 * s, bpm_txt, bpm_size, 0xffffff);
    const bpm_cap = "BPM";
    const bpm_cap_w = ctx.fonts.measure(bpm_cap, 10 * s, false);
    _ = ctx.fonts.draw(cnv, R.bpm.centerX() - bpm_cap_w * 0.5, R.bpm.y + 30 * s, bpm_cap, 10 * s, 0x8c9ab8, false);

    // Playing progress bar along the bottom edge
    if (state == .playing or state == .paused) {
        const ratio = if (project_len_sec > 0.01) std.math.clamp(playhead_sec / project_len_sec, 0, 1) else 0;
        const line_y = r.bottom() - 3 * s;
        const line_x = r.x + 14 * s;
        const line_w = r.w - 28 * s;
        cnv.fillRoundRect(cpui.Rect.init(line_x, line_y, line_w, 2.5 * s), 1.2 * s, 0x2a3450);
        const fill_w: f32 = line_w * @as(f32, @floatCast(ratio));
        if (fill_w > 2) cnv.fillRoundRect(cpui.Rect.init(line_x, line_y, fill_w, 2.5 * s), 1.2 * s, 0x8b5cf6);
        cnv.fillCircle(line_x + fill_w, line_y + 1.25 * s, 4 * s, cpui.render.withAlpha(0x9d75ff, 1));
    }

    // Paused badge at bottom-left (vector pause bars + text; ⏸ glyph absent from bundled faces)
    if (state == .paused) {
        const badge = cpui.Rect.init(r.x + 28 * s, r.bottom() - 22 * s, 66 * s, 18 * s);
        cnv.fillRoundRect(badge, 6 * s, 0x2b2148);
        const px = badge.x + 10 * s;
        const py = badge.centerY();
        cnv.fillRect(cpui.Rect.init(px, py - 4.5 * s, 2.5 * s, 9 * s), 0xb99bff);
        cnv.fillRect(cpui.Rect.init(px + 4 * s, py - 4.5 * s, 2.5 * s, 9 * s), 0xb99bff);
        _ = ctx.fonts.draw(cnv, px + 11 * s, badge.y + 3 * s, "已暂停", 10 * s, 0xb99bff, false);
    }
}
