//! Pure CPU rasterizer: anti-aliased rounded rectangles (SDF), borders, soft
//! shadows, linear gradients, alpha blending and a nested clip stack.
//! Pixel buffer is stored as `0xAARRGGBB` (u32: low byte = R, next = G, high byte B).
//! PNG export unpacks R/G/B channels directly; Win32 GDI presentation swaps R<->B
//! into native BGRA format.
const std = @import("std");


pub const Color = u32;
pub const Vec2 = struct { x: f32, y: f32 };

pub const Rgba = packed struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,
};

pub inline fn rgb(r: u8, g: u8, b: u8) Color {
    return (@as(u32, r) << 16) | (@as(u32, g) << 8) | b;
}

pub inline fn withAlpha(col: Color, a: f32) Rgba {
    return .{
        .r = @truncate(col >> 16),
        .g = @truncate(col >> 8),
        .b = @truncate(col),
        .a = @intFromFloat(@round(std.math.clamp(a, 0, 1) * 255.0)),
    };
}

pub inline fn rgba(r: u8, g: u8, b: u8, a: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

pub fn mixColor(a: Color, b: Color, t: f32) Color {
    const f = std.math.clamp(t, 0, 1);
    const inv = 1.0 - f;
    const ar: f32 = @floatFromInt((a >> 16) & 0xff);
    const ag: f32 = @floatFromInt((a >> 8) & 0xff);
    const ab: f32 = @floatFromInt(a & 0xff);
    const br: f32 = @floatFromInt((b >> 16) & 0xff);
    const bg: f32 = @floatFromInt((b >> 8) & 0xff);
    const bb: f32 = @floatFromInt(b & 0xff);
    const r: u8 = @intFromFloat(ar * inv + br * f);
    const g: u8 = @intFromFloat(ag * inv + bg * f);
    const bl: u8 = @intFromFloat(ab * inv + bb * f);
    return rgb(r, g, bl);
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = @max(0, w), .h = @max(0, h) };
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.right() and py >= self.y and py < self.bottom();
    }

    pub fn intersect(self: Rect, o: Rect) Rect {
        const x0 = @max(self.x, o.x);
        const y0 = @max(self.y, o.y);
        const x1 = @min(self.right(), o.right());
        const y1 = @min(self.bottom(), o.bottom());
        return Rect.init(x0, y0, @max(0, x1 - x0), @max(0, y1 - y0));
    }

    pub fn inset(self: Rect, dx: f32, dy: f32) Rect {
        return Rect.init(self.x + dx, self.y + dy, @max(0, self.w - 2 * dx), @max(0, self.h - 2 * dy));
    }

    pub fn centerX(self: Rect) f32 {
        return self.x + self.w * 0.5;
    }
    pub fn centerY(self: Rect) f32 {
        return self.y + self.h * 0.5;
    }
};

pub const Canvas = struct {
    /// premultiplied-free straight BGRA pixel buffer (u32 little-endian: 0xFFBBGGRR)
    px: []u32,
    width: i32,
    height: i32,
    clip: Rect,

    pub fn init(alloc: std.mem.Allocator, width: i32, height: i32) !Canvas {
        const px = try alloc.alloc(u32, @intCast(width * height));
        @memset(px, 0xff000000);
        return .{
            .px = px,
            .width = width,
            .height = height,
            .clip = Rect.init(0, 0, @floatFromInt(width), @floatFromInt(height)),
        };
    }

    pub fn fromBuffer(px: []u32, width: i32, height: i32) Canvas {
        return .{
            .px = px,
            .width = width,
            .height = height,
            .clip = Rect.init(0, 0, @floatFromInt(width), @floatFromInt(height)),
        };
    }

    /// `col` is 0xRRGGBB
    pub fn clear(self: *Canvas, col: Color) void {
        @memset(self.px, 0xff000000 | col);
    }

    pub fn pushClip(self: *Canvas, r: Rect) Rect {
        const old = self.clip;
        self.clip = self.clip.intersect(r);
        return old;
    }

    pub fn setClip(self: *Canvas, r: Rect) void {
        self.clip = r;
    }

    /// Write an sRGB color over pixel (x, y) with straight alpha [0,255].
    inline fn writeBlend(self: *Canvas, x: i32, y: i32, c: Rgba, extra_alpha: f32) void {
        const alpha_f: f32 = (@as(f32, @floatFromInt(c.a)) / 255.0) * extra_alpha;
        if (alpha_f <= 0.0005) return;
        if (alpha_f >= 0.9995) {
            const idx: usize = @intCast(y * self.width + x);
            self.px[idx] = 0xff000000 | (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
            return;
        }
        const idx: usize = @intCast(y * self.width + x);
        const dst = self.px[idx];
        const db: f32 = @floatFromInt(dst & 0xff);
        const dg: f32 = @floatFromInt(dst >> 8 & 0xff);
        const dr: f32 = @floatFromInt(dst >> 16 & 0xff);
        const inv = 1.0 - alpha_f;
        const ob: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(c.b)) * alpha_f + db * inv));
        const og: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(c.g)) * alpha_f + dg * inv));
        const orr: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(c.r)) * alpha_f + dr * inv));
        self.px[idx] = 0xff000000 | (@as(u32, orr) << 16) | (@as(u32, og) << 8) | ob;
    }

    pub fn blendPixel(self: *Canvas, x: i32, y: i32, c: Rgba) void {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        if (!self.clip.contains(fx + 0.5, fy + 0.5)) return;
        self.writeBlend(x, y, c, 1.0);
    }

    /// Coverage of a rounded box at sample point (px, py) for a rectangle with
    /// half-extents (hw, hh) and corner radius r centered at (cx, cy).
    inline fn roundBoxCoverage(cx: f32, cy: f32, hw: f32, hh: f32, r: f32, px: f32, py: f32) f32 {
        const rad = std.math.clamp(r, 0, @min(hw, hh));
        const qx = @abs(px - cx) - (hw - rad);
        const qy = @abs(py - cy) - (hh - rad);
        const mx = @max(qx, 0);
        const my = @max(qy, 0);
        const outside = @sqrt(mx * mx + my * my);
        const inside = @min(@max(qx, qy), 0);
        const dist = outside + inside - rad; // signed distance (negative inside)
        return std.math.clamp(0.5 - dist, 0, 1);
    }

    pub fn fillRect(self: *Canvas, r: Rect, col: Color) void {
        // Fast opaque path: no SDF/sqrt per pixel (hot path for grid lines, notes, waveforms).
        if (r.w <= 0 or r.h <= 0) return;
        const bb = r.intersect(self.clip).intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@round(bb.x));
        const y0: i32 = @intFromFloat(@round(bb.y));
        const x1: i32 = @intFromFloat(@round(bb.right()));
        const y1: i32 = @intFromFloat(@round(bb.bottom()));
        if (x0 < 0 or y0 < 0 or x1 > self.width or y1 > self.height) return;
        if (x1 <= x0 or y1 <= y0) return;
        const pixel: u32 = 0xff000000 | col;
        const row_stride: usize = @intCast(self.width);
        const sx0: usize = @intCast(x0);
        const sx1: usize = @intCast(x1);
        var y: usize = @intCast(y0);
        const ey: usize = @intCast(y1);
        while (y < ey) : (y += 1) {
            const base = y * row_stride;
            @memset(self.px[base + sx0 .. base + sx1], pixel);
        }
    }

    pub fn fillRoundRect(self: *Canvas, r: Rect, radius: f32, col: Color) void {
        self.blendRoundRect(r, radius, withAlpha(col, 1.0));
    }

    pub fn blendRoundRect(self: *Canvas, r: Rect, radius: f32, col: Rgba) void {
        if (r.w <= 0 or r.h <= 0 or col.a == 0) return;
        const bb = Rect.init(r.x - 1, r.y - 1, r.w + 2, r.h + 2).intersect(self.clip)
            .intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const is_opaque = col.a == 255;
        const solid_pixel: u32 = 0xff000000 | (@as(u32, col.r) << 16) | (@as(u32, col.g) << 8) | col.b;
        const stride: usize = @intCast(self.width);
        var y: i32 = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            // Fast opaque span where coverage is exactly 1.0; SDF only on edges/corners.
            var fast_lo: i32 = x1;
            var fast_hi: i32 = x0;
            if (rad <= 0) {
                if (py >= r.y and py <= r.bottom()) {
                    fast_lo = @intFromFloat(@ceil(r.x));
                    fast_hi = @intFromFloat(@floor(r.right()));
                }
            } else if (py >= r.y + 1 and py <= r.bottom() - 1) {
                if (py >= r.y + rad and py <= r.bottom() - rad) {
                    fast_lo = @intFromFloat(@ceil(r.x + 1));
                    fast_hi = @intFromFloat(@floor(r.right() - 1));
                } else {
                    fast_lo = @intFromFloat(@ceil(r.x + rad));
                    fast_hi = @intFromFloat(@floor(r.right() - rad));
                }
            }
            fast_lo = @max(x0, @min(x1, fast_lo));
            fast_hi = @max(fast_lo, @min(x1, fast_hi));
            if (fast_hi > fast_lo) {
                if (is_opaque) {
                    const base = @as(usize, @intCast(y)) * stride;
                    @memset(self.px[base + @as(usize, @intCast(fast_lo)) .. base + @as(usize, @intCast(fast_hi))], solid_pixel);
                } else {
                    var fx = fast_lo;
                    while (fx < fast_hi) : (fx += 1) self.writeBlend(fx, y, col, 1.0);
                }
            }
            var x: i32 = x0;
            while (x < x1) : (x += 1) {
                if (x >= fast_lo and x < fast_hi) continue;
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Anti-aliased filled triangle via 4x sub-sampling of barycentric coordinates.
    pub fn fillTriangle(self: *Canvas, p0: Vec2, p1: Vec2, p2: Vec2, col: Color) void {
        const c = withAlpha(col, 1.0);
        const min_x = @min(p0.x, @min(p1.x, p2.x));
        const max_x = @max(p0.x, @max(p1.x, p2.x));
        const min_y = @min(p0.y, @min(p1.y, p2.y));
        const max_y = @max(p0.y, @max(p1.y, p2.y));
        const bb = Rect.init(min_x - 1, min_y - 1, max_x - min_x + 2, max_y - min_y + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const area = (p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y);
        if (@abs(area) < 1e-6) return;
        const inv_area = 1.0 / area;
        const offsets = [_]f32{ 0.25, 0.75 };
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                var hits: f32 = 0;
                for (offsets) |ox| {
                    for (offsets) |oy| {
                        const px = @as(f32, @floatFromInt(x)) + ox;
                        const py = @as(f32, @floatFromInt(y)) + oy;
                        const w1 = ((px - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (py - p0.y)) * inv_area;
                        const w2 = ((p1.x - p0.x) * (py - p0.y) - (px - p0.x) * (p1.y - p0.y)) * inv_area;
                        if (w1 >= 0 and w2 >= 0 and w1 + w2 <= 1) hits += 1;
                    }
                }
                if (hits > 0) self.writeBlend(x, y, c, hits * 0.25);
            }
        }
    }

    pub fn strokeRoundRect(self: *Canvas, r: Rect, radius: f32, width: f32, col: Rgba) void {
        if (r.w <= 0 or r.h <= 0 or col.a == 0 or width <= 0) return;
        const pad = width + 1;
        const bb = Rect.init(r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const half_w = width * 0.5;
        const inner_l = r.x + rad;
        const inner_r = r.right() - rad;
        const inner_t = r.y + rad;
        const inner_b = r.bottom() - rad;
        // Ring occupies distance [-half_w, +half_w] around the box edge.
        // Only pixels near the four edges/corners can have nonzero coverage; skip the hollow interior.
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const corner_rows = py < inner_t or py > inner_b;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                if (px >= inner_l and px <= inner_r and !corner_rows) continue;
                const qx = @abs(px - cx) - (hw - rad);
                const qy = @abs(py - cy) - (hh - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                // signed distance from center of stroke band
                const cov = std.math.clamp(half_w + 0.5 - @abs(dist), 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Vertical linear gradient inside a rounded rect.
    pub fn fillLinearGradient(self: *Canvas, r: Rect, radius: f32, top_col: Color, bottom_col: Color) void {
        if (r.w <= 0 or r.h <= 0) return;
        const bb = Rect.init(r.x - 1, r.y - 1, r.w + 2, r.h + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        if (rad <= 0) {
            const row_stride: usize = @intCast(self.width);
            const sx0: usize = @intCast(@max(0, x0));
            const sx1: usize = @intCast(@min(self.width, x1));
            var y: i32 = @max(0, y0);
            const ey: i32 = @min(self.height, y1);
            while (y < ey) : (y += 1) {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const t = std.math.clamp((py - r.y) / r.h, 0, 1);
                const c = mixColor(top_col, bottom_col, t);
                const base: usize = @as(usize, @intCast(y)) * row_stride;
                if (sx1 > sx0) @memset(self.px[base + sx0 .. base + sx1], 0xff000000 | c);
            }
            return;
        }
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const t = std.math.clamp((py - r.y) / r.h, 0, 1);
            const c = withAlpha(mixColor(top_col, bottom_col, t), 1.0);
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov > 0) self.writeBlend(x, y, c, cov);
            }
        }
    }

    /// Soft drop shadow: Gaussian-like falloff via a 3-pass box approximation
    /// approximated directly from distance to the rounded silhouette.
    pub fn dropShadow(self: *Canvas, r: Rect, radius: f32, blur: f32, offset_y: f32, col: Rgba) void {
        if (col.a == 0) return;
        const sr = Rect.init(r.x, r.y + offset_y, r.w, r.h);
        const b: f32 = @max(1, blur);
        const bb = Rect.init(sr.x - b * 2, sr.y - b * 2, sr.w + b * 4, sr.h + b * 4).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        const cx = sr.centerX();
        const cy = sr.centerY();
        const hw = sr.w * 0.5;
        const hh = sr.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const qx = @abs(px - cx) - (hw - rad);
                const qy = @abs(py - cy) - (hh - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                // smoothstep falloff from inside (-b*0.25) to outside (+b)
                const t = std.math.clamp(1.0 - (dist + b * 0.35) / (b * 1.35), 0, 1);
                const smooth = t * t * (3.0 - 2.0 * t);
                if (smooth > 0.002) self.writeBlend(x, y, col, smooth);
            }
        }
    }

    pub fn fillCircle(self: *Canvas, cx: f32, cy: f32, r: f32, col: Rgba) void {
        if (r <= 0 or col.a == 0) return;
        const bb = Rect.init(cx - r - 1, cy - r - 1, r * 2 + 2, r * 2 + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const d = @sqrt(px * px + py * py) - r;
                const cov = std.math.clamp(0.5 - d, 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Anti-aliased line segment with round caps.
    pub fn strokeLine(self: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: Rgba) void {
        const hw = @max(0.5, width * 0.5);
        const bb = Rect.init(@min(x0, x1) - hw - 2, @min(y0, y1) - hw - 2, @abs(x1 - x0) + hw * 2 + 4, @abs(y1 - y0) + hw * 2 + 4).intersect(self.clip);
        const bx0: i32 = @intFromFloat(@floor(bb.x));
        const by0: i32 = @intFromFloat(@floor(bb.y));
        const bx1: i32 = @intFromFloat(@ceil(bb.right()));
        const by1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len2 = dx * dx + dy * dy;
        var y = by0;
        while (y < by1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x = bx0;
            while (x < bx1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const t = if (len2 < 1e-6) 0 else std.math.clamp(((px - x0) * dx + (py - y0) * dy) / len2, 0, 1);
                const cxp = x0 + t * dx;
                const cyp = y0 + t * dy;
                const ddx = px - cxp;
                const ddy = py - cyp;
                const dist = @sqrt(ddx * ddx + ddy * ddy) - hw;
                const cov = std.math.clamp(0.5 - dist, 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Blend an 8-bit alpha coverage bitmap with a color.
    pub fn blendAlphaBitmap(self: *Canvas, x: i32, y: i32, w: i32, h: i32, bitmap: []const u8, col: Color) void {
        if (bitmap.len < @as(usize, @intCast(@max(0, w * h)))) return;
        const rgba_col = withAlpha(col, 1.0);
        var by: i32 = 0;
        while (by < h) : (by += 1) {
            const dy = y + by;
            if (dy < 0 or dy >= self.height) continue;
            const fy: f32 = @floatFromInt(dy);
            if (fy < self.clip.y or fy >= self.clip.bottom()) continue;
            var bx: i32 = 0;
            while (bx < w) : (bx += 1) {
                const dx = x + bx;
                if (dx < 0 or dx >= self.width) continue;
                const fx: f32 = @floatFromInt(dx);
                if (fx < self.clip.x or fx >= self.clip.right()) continue;
                const a = bitmap[@intCast(by * w + bx)];
                if (a == 0) continue;
                const c = rgba_col;
                self.writeBlend(dx, dy, .{ .r = c.r, .g = c.g, .b = c.b, .a = a }, 1.0);
            }
        }
    }

    /// Save PNG (writes RGBA8). `alloc` is used for temporary conversion.
    /// Save PNG via pure Zig zlib/deflate writer (supports Chinese paths).
    pub fn savePng(self: *const Canvas, alloc: std.mem.Allocator, path: []const u8) !void {
        const rgba_buf = try alloc.alloc(u8, self.px.len * 4);
        defer alloc.free(rgba_buf);
        for (self.px, 0..) |p, i| {
            rgba_buf[i * 4 + 0] = @truncate(p >> 16);
            rgba_buf[i * 4 + 1] = @truncate(p >> 8);
            rgba_buf[i * 4 + 2] = @truncate(p);
            rgba_buf[i * 4 + 3] = 255;
        }
        try writePng(alloc, path, rgba_buf, self.width, self.height);
    }
};

// ==================== PNG writer (pure Zig) ====================


pub fn writePng(alloc: std.mem.Allocator, path: []const u8, pixels: []const u8, width: i32, height: i32) !void {
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    if (w * h * 4 != pixels.len) return error.InvalidBufferSize;

    // build raw scanlines (filter byte 0 + RGBA row)
    const stride = w * 4;
    const raw = try alloc.alloc(u8, (stride + 1) * h);
    defer alloc.free(raw);
    for (0..h) |y| {
        raw[y * (stride + 1)] = 0;
        @memcpy(raw[y * (stride + 1) + 1 .. (y + 1) * (stride + 1)], pixels[y * stride .. (y + 1) * stride]);
    }

    // zlib stream: header 0x78 0x01, deflate stored blocks (<=65535 bytes each), Adler32
    var zlib = std.ArrayListUnmanaged(u8).empty;
    defer zlib.deinit(alloc);
    try zlib.appendSlice(alloc, &.{ 0x78, 0x01 });

    const chunk_max: usize = 65535;
    var pos: usize = 0;
    while (pos < raw.len) {
        const len = @min(chunk_max, raw.len - pos);
        const is_last: u8 = if (pos + len == raw.len) 1 else 0;
        try zlib.append(alloc, is_last); // BFINAL, BTYPE=00
        const l16: u16 = @intCast(len);
        const nl16: u16 = ~l16;
        try appendU16Le(&zlib, alloc, l16);
        try appendU16Le(&zlib, alloc, nl16);
        try zlib.appendSlice(alloc, raw[pos .. pos + len]);
        pos += len;
    }
    var adler: u32 = adler32(raw);
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler, .big);
    try zlib.appendSlice(alloc, &adler_be);
    adler = 0;

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");

    // IHDR chunk
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendChunk(alloc, &out, "IHDR", &ihdr);
    try appendChunk(alloc, &out, "IDAT", zlib.items);
    try appendChunk(alloc, &out, "IEND", &.{});

    try writeFilePureZig(path, out.items);
}

fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), name: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_be);
    try out.appendSlice(alloc, name);
    try out.appendSlice(alloc, data);
    var crc: u32 = 0xffffffff;
    for (name) |b| crc = crcByte(crc, b);
    for (data) |b| crc = crcByte(crc, b);
    crc = ~crc;
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc, .big);
    try out.appendSlice(alloc, &crc_be);
}

fn appendU16Le(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
    try list.append(alloc, @truncate(v));
    try list.append(alloc, @truncate(v >> 8));
}

fn crcByte(crc: u32, byte: u8) u32 {
    var c = crc ^ byte;
    for (0..8) |_| {
        c = if ((c & 1) != 0) (c >> 1) ^ 0xedb88320 else c >> 1;
    }
    return c;
}

fn adler32(data: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (data) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

fn writeFilePureZig(path: []const u8, bytes: []const u8) !void {
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(wp);
    const h = CreateFileW(wp.ptr, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE, CREATE_ALWAYS
    if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.CreateFileFailed;
    defer _ = CloseHandle(h);
    var written: u32 = 0;
    if (WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) {
        return error.WriteFailed;
    }
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;
