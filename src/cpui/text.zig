//! Pure Zig text engine: TrueType outlines parsed & rasterized by `ttf.zig`
//! with multi-font fallback (Latin -> CJK). Zero C, zero libc.
const std = @import("std");
const render = @import("render.zig");

const Face = struct {
    font: TrueTypeFont = undefined,
    loaded: bool = false,
    cache: std.AutoHashMapUnmanaged(u64, CachedGlyph) = .empty,

    fn load(alloc: std.mem.Allocator, paths: []const []const u8) Face {
        for (paths) |p| {
            if (TrueTypeFont.load(alloc, p)) |f| {
                return .{ .font = f, .loaded = true };
            } else |_| continue;
        }
        return .{};
    }

    fn deinit(self: *Face, alloc: std.mem.Allocator) void {
        var it = self.cache.valueIterator();
        while (it.next()) |g| {
            if (g.bitmap.len > 0) alloc.free(g.bitmap);
        }
        self.cache.deinit(alloc);
        if (self.loaded) self.font.deinit(alloc);
        self.loaded = false;
    }

    fn hasGlyph(self: *const Face, cp: u21) bool {
        return self.loaded and self.font.hasGlyph(cp);
    }

    fn glyphFor(self: *Face, alloc: std.mem.Allocator, cp: u21, px_tenths: u16) *CachedGlyph {
        const key: u64 = (@as(u64, px_tenths) << 32) | @as(u64, cp);
        const gop = self.cache.getOrPut(alloc, key) catch @panic("OOM");
        if (gop.found_existing) return gop.value_ptr;

        const fpx: f32 = @as(f32, @floatFromInt(px_tenths)) / 10.0;
        const scale = fpx / self.font.units_per_em;
        const gid = self.font.glyphIndex(cp);
        const adv = self.font.advanceUnits(gid) * scale;

        var bmp: []u8 = &.{};
        var bw: i32 = 0;
        var bh: i32 = 0;
        var left: f32 = 0;
        var top: f32 = 0;
        if (gid != 0) {
            if (self.font.rasterize(alloc, gid, fpx)) |r_opt| {
                if (r_opt) |r| {
                    bmp = r.bitmap;
                    bw = r.w;
                    bh = r.h;
                    left = @floatFromInt(r.left);
                    top = @floatFromInt(r.top);
                }
            } else |_| {}
        }
        gop.value_ptr.* = .{
            .advance = adv,
            .left = left,
            .top = top,
            .w = bw,
            .h = bh,
            .bitmap = bmp,
        };
        return gop.value_ptr;
    }
};

const CachedGlyph = struct {
    advance: f32,
    left: f32,
    top: f32,
    w: i32,
    h: i32,
    bitmap: []u8,
};

pub const Text = struct {
    alloc: std.mem.Allocator,
    primary: Face,
    cjk: Face,
    bold: Face,
    mono: Face,

    pub fn init(alloc: std.mem.Allocator) Text {
        return .{
            .alloc = alloc,
            .primary = Face.load(alloc, &.{
                "C:\\Windows\\Fonts\\segoeui.ttf",
                "C:\\Windows\\Fonts\\arial.ttf",
            }),
            .cjk = Face.load(alloc, &.{
                "C:\\Windows\\Fonts\\msyh.ttc",
                "C:\\Windows\\Fonts\\msyh.ttf",
            }),
            .bold = Face.load(alloc, &.{
                "C:\\Windows\\Fonts\\segoeuib.ttf",
                "C:\\Windows\\Fonts\\msyhbd.ttc",
            }),
            .mono = Face.load(alloc, &.{
                "C:\\Windows\\Fonts\\consola.ttf",
                "C:\\Windows\\Fonts\\lucon.ttf",
            }),
        };
    }

    pub fn deinit(self: *Text) void {
        self.primary.deinit(self.alloc);
        self.cjk.deinit(self.alloc);
        self.bold.deinit(self.alloc);
        self.mono.deinit(self.alloc);
    }

    fn faceFor(self: *Text, cp: u21, bold: bool) *Face {
        if (bold and self.bold.loaded and self.bold.hasGlyph(cp)) return &self.bold;
        if (self.primary.loaded and self.primary.hasGlyph(cp)) return &self.primary;
        if (self.cjk.loaded and self.cjk.hasGlyph(cp)) return &self.cjk;
        if (self.primary.loaded) return &self.primary;
        return &self.cjk;
    }

    pub fn measure(self: *Text, s: []const u8, size: f32, bold: bool) f32 {
        const px: u16 = @intCast(@max(10, @as(i32, @intFromFloat(@round(size * 10)))));
        var w: f32 = 0;
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            const face = self.faceFor(cp, bold);
            if (face.loaded) w += face.glyphFor(self.alloc, cp, px).advance else w += size * 0.5;
        }
        return w;
    }

    pub fn lineHeight(self: *Text, size: f32, bold: bool) f32 {
        const face = if (bold and self.bold.loaded) &self.bold else if (self.primary.loaded) &self.primary else &self.cjk;
        if (!face.loaded) return size * 1.3;
        return (face.font.ascent - face.font.descent + face.font.line_gap) * (size / face.font.units_per_em);
    }

    pub fn ascent(self: *Text, size: f32, bold: bool) f32 {
        const face = if (bold and self.bold.loaded) &self.bold else if (self.primary.loaded) &self.primary else &self.cjk;
        if (!face.loaded) return size;
        return face.font.ascent * (size / face.font.units_per_em);
    }

    pub fn draw(self: *Text, cnv: *render.Canvas, x: f32, y: f32, s: []const u8, size: f32, col: render.Color, bold: bool) f32 {
        const px: u16 = @intCast(@max(10, @as(i32, @intFromFloat(@round(size * 10)))));
        const pen_y = y + self.ascent(size, bold);
        var pen_x = x;
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            const face = self.faceFor(cp, bold);
            if (!face.loaded) {
                pen_x += size * 0.5;
                continue;
            }
            const g = face.glyphFor(self.alloc, cp, px);
            if (g.bitmap.len > 0 and g.w > 0 and g.h > 0) {
                const gx: i32 = @intFromFloat(@round(pen_x + g.left));
                const gy: i32 = @intFromFloat(@round(pen_y + g.top));
                cnv.blendAlphaBitmap(gx, gy, g.w, g.h, g.bitmap, col);
            }
            pen_x += g.advance;
        }
        return pen_x - x;
    }

    fn drawWithFace(self: *Text, face: *Face, cnv: *render.Canvas, x: f32, y: f32, s: []const u8, size: f32, col: render.Color) f32 {
        if (!face.loaded) return self.draw(cnv, x, y, s, size, col, false);
        const px: u16 = @intCast(@max(10, @as(i32, @intFromFloat(@round(size * 10)))));
        const pen_y = y + face.font.ascent * (size / face.font.units_per_em);
        var pen_x = x;
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            const g = face.glyphFor(self.alloc, cp, px);
            if (g.bitmap.len > 0 and g.w > 0 and g.h > 0) {
                const gx: i32 = @intFromFloat(@round(pen_x + g.left));
                const gy: i32 = @intFromFloat(@round(pen_y + g.top));
                cnv.blendAlphaBitmap(gx, gy, g.w, g.h, g.bitmap, col);
            }
            pen_x += g.advance;
        }
        return pen_x - x;
    }

    pub fn drawMono(self: *Text, cnv: *render.Canvas, x: f32, y: f32, s: []const u8, size: f32, col: render.Color) f32 {
        return self.drawWithFace(&self.mono, cnv, x, y, s, size, col);
    }

    pub fn measureMono(self: *Text, s: []const u8, size: f32) f32 {
        if (!self.mono.loaded) return self.measure(s, size, false);
        const scale = size / self.mono.font.units_per_em;
        var w: f32 = 0;
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            w += self.mono.font.advanceUnits(self.mono.font.glyphIndex(cp)) * scale;
        }
        return w;
    }

    pub fn drawCentered(self: *Text, cnv: *render.Canvas, r: render.Rect, s: []const u8, size: f32, col: render.Color, bold: bool) f32 {
        const w = self.measure(s, size, bold);
        const asc = self.ascent(size, bold);
        // Use visual glyph box (ascent only, cap-height centered) so CJK line_gap never pushes text up
        const lh = asc * 1.28;
        const tx = r.x + (r.w - w) * 0.5;
        const ty = r.y + (r.h - lh) * 0.5 + (lh - asc) * 0.15;
        return self.draw(cnv, tx, ty, s, size, col, bold);
    }
};

// ==================== TrueType parser & rasterizer (pure Zig) ====================


pub const Vec2 = struct { x: f32, y: f32 };

pub const Edge = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const Raster = struct {
    bitmap: []u8, // alpha coverage 0..255, w*h bytes
    w: i32,
    h: i32,
    left: i32, // offset from pen origin
    top: i32,  // offset from baseline (negative = above baseline)
};

pub const TrueTypeFont = struct {
    data: []u8, // owned file bytes
    base: usize, // offset of sfnt directory inside data (0 for ttf, offset for ttc)
    units_per_em: f32,
    ascent: f32, // in font units
    descent: f32, // negative, in font units
    line_gap: f32,
    index_to_loc_format: u16,
    num_glyphs: u16,
    num_hmetrics: u16,
    loca_off: usize,
    glyf_off: usize,
    hmtx_off: usize,
    cmap_subtable_off: usize, // format 4 or 12 subtable absolute offset
    cmap_format: u16,

    pub fn load(alloc: std.mem.Allocator, path: []const u8) !TrueTypeFont {
        const data = try readFilePureZig(alloc, path);
        errdefer alloc.free(data);
        return parse(alloc, data);
    }

    pub fn deinit(self: *TrueTypeFont, alloc: std.mem.Allocator) void {
        alloc.free(self.data);
        self.* = undefined;
    }

    pub fn parse(_: std.mem.Allocator, data: []u8) !TrueTypeFont {
        if (data.len < 12) return error.BadFont;
        var base: usize = 0;
        const tag0 = readU32(data, 0);
        if (tag0 == tag("ttcf")) {
            if (data.len < 16) return error.BadFont;
            base = @intCast(readU32(data, 12));
        }
        if (base + 12 > data.len) return error.BadFont;
        const num_tables = readU16(data, base + 4);
        var off_head: ?usize = null;
        var off_maxp: ?usize = null;
        var off_hhea: ?usize = null;
        var off_hmtx: ?usize = null;
        var off_cmap: ?usize = null;
        var off_loca: ?usize = null;
        var off_glyf: ?usize = null;

        var i: usize = 0;
        while (i < num_tables) : (i += 1) {
            const rec = base + 12 + i * 16;
            if (rec + 16 > data.len) break;
            const tg = readU32(data, rec);
            const toff: usize = @intCast(readU32(data, rec + 8));
            if (tg == tag("head")) off_head = toff;
            if (tg == tag("maxp")) off_maxp = toff;
            if (tg == tag("hhea")) off_hhea = toff;
            if (tg == tag("hmtx")) off_hmtx = toff;
            if (tg == tag("cmap")) off_cmap = toff;
            if (tg == tag("loca")) off_loca = toff;
            if (tg == tag("glyf")) off_glyf = toff;
        }
        const head = off_head orelse return error.MissingTable;
        const maxp = off_maxp orelse return error.MissingTable;
        const hhea = off_hhea orelse return error.MissingTable;
        const hmtx = off_hmtx orelse return error.MissingTable;
        const cmap = off_cmap orelse return error.MissingTable;
        const loca = off_loca orelse return error.MissingTable;
        const glyf = off_glyf orelse return error.MissingTable;

        if (head + 54 > data.len or maxp + 6 > data.len or hhea + 36 > data.len or cmap + 4 > data.len) return error.BadFont;

        // choose Unicode cmap subtable (format 12 preferred, else format 4 Windows Unicode BMP)
        const num_cmap = readU16(data, cmap + 2);
        var best4: ?usize = null;
        var best12: ?usize = null;
        for (0..num_cmap) |ci| {
            const rec = cmap + 4 + ci * 8;
            if (rec + 8 > data.len) break;
            const pid = readU16(data, rec);
            const eid = readU16(data, rec + 2);
            const sub = cmap + @as(usize, @intCast(readU32(data, rec + 4)));
            if (sub + 4 > data.len) continue;
            const fmt = readU16(data, sub);
            if (fmt == 12 and (pid == 3 or pid == 0)) best12 = sub;
            if (fmt == 4 and ((pid == 3 and eid == 1) or (pid == 3 and eid == 10) or (pid == 0))) {
                if (best4 == null) best4 = sub;
            }
        }
        var cmap_sub: usize = undefined;
        var cmap_fmt: u16 = 0;
        if (best12) |b| {
            cmap_sub = b;
            cmap_fmt = 12;
        } else if (best4) |b| {
            cmap_sub = b;
            cmap_fmt = 4;
        } else return error.NoUnicodeCmap;

        return .{
            .data = data,
            .base = base,
            .units_per_em = @floatFromInt(readU16(data, head + 18)),
            .ascent = @floatFromInt(readI16(data, hhea + 4)),
            .descent = @floatFromInt(readI16(data, hhea + 6)),
            .line_gap = @floatFromInt(readI16(data, hhea + 8)),
            .index_to_loc_format = readU16(data, head + 50),
            .num_glyphs = readU16(data, maxp + 4),
            .num_hmetrics = readU16(data, hhea + 34),
            .loca_off = loca,
            .glyf_off = glyf,
            .hmtx_off = hmtx,
            .cmap_subtable_off = cmap_sub,
            .cmap_format = cmap_fmt,
        };
    }

    pub fn hasGlyph(self: *const TrueTypeFont, cp: u21) bool {
        return self.glyphIndex(cp) != 0;
    }

    pub fn glyphIndex(self: *const TrueTypeFont, cp: u21) u16 {
        const sub = self.cmap_subtable_off;
        const d = self.data;
        if (self.cmap_format == 12) {
            if (sub + 16 > d.len) return 0;
            const n_groups = readU32(d, sub + 12);
            var lo: u32 = 0;
            var hi: u32 = n_groups;
            const code: u32 = cp;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = sub + 16 + @as(usize, mid) * 12;
                if (g + 12 > d.len) return 0;
                const start = readU32(d, g);
                const end = readU32(d, g + 4);
                if (code < start) hi = mid else if (code > end) lo = mid + 1 else {
                    const start_gid = readU32(d, g + 8);
                    return @intCast((start_gid + (code - start)) & 0xffff);
                }
            }
            return 0;
        } else if (self.cmap_format == 4) {
            if (cp > 0xffff) return 0;
            const code: u16 = @intCast(cp);
            const seg_x2 = readU16(d, sub + 6);
            const seg_count: usize = seg_x2 / 2;
            const end_codes = sub + 14;
            const start_codes = end_codes + seg_x2 + 2;
            const id_deltas = start_codes + seg_x2;
            const id_range_offsets = id_deltas + seg_x2;
            for (0..seg_count) |s| {
                const end_off = end_codes + s * 2;
                if (end_off + 2 > d.len) break;
                const end_code = readU16(d, end_off);
                if (code <= end_code) {
                    const start_code = readU16(d, start_codes + s * 2);
                    if (code < start_code) return 0;
                    const delta = readI16(d, id_deltas + s * 2);
                    const ro = readU16(d, id_range_offsets + s * 2);
                    if (ro == 0) {
                        return @intCast(@as(i32, code) + delta);
                    }
                    const addr = @as(i32, @intCast(id_range_offsets + s * 2)) + @as(i32, ro) + @as(i32, (code - start_code) * 2);
                    if (addr < 0 or @as(usize, @intCast(addr)) + 2 > d.len) return 0;
                    const g = readU16(d, @intCast(addr));
                    if (g == 0) return 0;
                    return @intCast((@as(i32, g) + delta) & 0xffff);
                }
            }
        }
        return 0;
    }

    pub fn advanceUnits(self: *const TrueTypeFont, gid: u16) f32 {
        const n = self.num_hmetrics;
        if (n == 0) return self.units_per_em * 0.5;
        const idx: usize = if (gid < n) gid else n - 1;
        const off = self.hmtx_off + idx * 4;
        if (off + 2 > self.data.len) return 0;
        return @floatFromInt(readU16(self.data, off));
    }

    fn glyphSlice(self: *const TrueTypeFont, gid: u16) ?[]const u8 {
        if (gid >= self.num_glyphs) return null;
        const loca = self.loca_off;
        var start: u32 = 0;
        var end: u32 = 0;
        if (self.index_to_loc_format == 0) {
            const o0 = loca + @as(usize, gid) * 2;
            const o1 = o0 + 2;
            if (o1 + 2 > self.data.len) return null;
            start = @as(u32, readU16(self.data, o0)) * 2;
            end = @as(u32, readU16(self.data, o1)) * 2;
        } else {
            const o0 = loca + @as(usize, gid) * 4;
            const o1 = o0 + 4;
            if (o1 + 4 > self.data.len) return null;
            start = readU32(self.data, o0);
            end = readU32(self.data, o1);
        }
        if (end <= start) return null; // empty glyph (space)
        const a = self.glyf_off + start;
        const b = self.glyf_off + end;
        if (b > self.data.len) return null;
        return self.data[a..b];
    }

    /// Collect flattened polygon edges in font units (y up) into `edges` list.
    pub fn collectEdges(self: *const TrueTypeFont, alloc: std.mem.Allocator, gid: u16, edges: *std.ArrayListUnmanaged(Edge)) !void {
        var pts = std.ArrayListUnmanaged(Point).empty;
        defer pts.deinit(alloc);
        var contours = std.ArrayListUnmanaged(usize).empty;
        defer contours.deinit(alloc);
        try self.extractPoints(alloc, gid, 0, 0, 1, 1, 1, &pts, &contours, 0);
        try buildEdgesFromContours(alloc, pts.items, contours.items, edges);
    }

    fn extractPoints(
        self: *const TrueTypeFont,
        alloc: std.mem.Allocator,
        gid: u16,
        dx: f32,
        dy: f32,
        sx: f32,
        sy: f32,
        depth: u32,
        pts: *std.ArrayListUnmanaged(Point),
        contours: *std.ArrayListUnmanaged(usize),
        contour_base: usize,
    ) !void {
        _ = contour_base;
        if (depth > 6) return;
        const g = self.glyphSlice(gid) orelse return;
        if (g.len < 10) return;
        const n_cont: i16 = readI16(g, 0);
        if (n_cont >= 0) {
            const nc: usize = @intCast(n_cont);
            if (g.len < 10 + nc * 2 + 2) return;
            var end_pts = try alloc.alloc(usize, nc);
            defer alloc.free(end_pts);
            for (0..nc) |ci| end_pts[ci] = readU16(g, 10 + ci * 2);
            const instruction_len = readU16(g, 10 + nc * 2);
            var p: usize = 10 + nc * 2 + 2 + instruction_len;
            const total_pts: usize = if (nc == 0) 0 else end_pts[nc - 1] + 1;
            if (p + total_pts > g.len) return;

            // flags
            var flags = try alloc.alloc(u8, total_pts);
            defer alloc.free(flags);
            var fi: usize = 0;
            while (fi < total_pts) {
                if (p >= g.len) return;
                const f = g[p];
                p += 1;
                flags[fi] = f;
                fi += 1;
                if ((f & 0x08) != 0) { // REPEAT
                    if (p >= g.len) return;
                    const rep = g[p];
                    p += 1;
                    var r: u32 = 0;
                    while (r < rep and fi < total_pts) : (r += 1) {
                        flags[fi] = f;
                        fi += 1;
                    }
                }
            }

            var xs = try alloc.alloc(i32, total_pts);
            defer alloc.free(xs);
            var i: usize = 0;
            var x: i32 = 0;
            while (i < total_pts) : (i += 1) {
                const f = flags[i];
                if ((f & 0x02) != 0) { // X_SHORT
                    if (p >= g.len) return;
                    const v: i32 = g[p];
                    p += 1;
                    x += if ((f & 0x10) != 0) v else -v;
                } else if ((f & 0x10) == 0) { // SAME_X or positive 16bit
                    if (p + 2 > g.len) return;
                    x += readI16(g, p);
                    p += 2;
                }
                xs[i] = x;
            }

            var ys = try alloc.alloc(i32, total_pts);
            defer alloc.free(ys);
            i = 0;
            var y: i32 = 0;
            while (i < total_pts) : (i += 1) {
                const f = flags[i];
                if ((f & 0x04) != 0) { // Y_SHORT
                    if (p >= g.len) return;
                    const v: i32 = g[p];
                    p += 1;
                    y += if ((f & 0x20) != 0) v else -v;
                } else if ((f & 0x20) == 0) {
                    if (p + 2 > g.len) return;
                    y += readI16(g, p);
                    p += 2;
                }
                ys[i] = y;
            }

            const base_count = pts.items.len;
            for (0..total_pts) |k| {
                pts.append(alloc, .{
                    .x = @as(f32, @floatFromInt(xs[k])) * sx + dx,
                    .y = @as(f32, @floatFromInt(ys[k])) * sy + dy,
                    .on_curve = (flags[k] & 0x01) != 0,
                }) catch return;
            }
            for (0..nc) |ci| {
                const end_idx: usize = end_pts[ci];
                if (end_idx < total_pts) {
                    contours.append(alloc, base_count + end_idx) catch return;
                }
            }
        } else {
            // composite glyph
            var p: usize = 10;
            while (true) {
                if (p + 4 > g.len) break;
                const flags = readU16(g, p);
                const comp_gid = readU16(g, p + 2);
                p += 4;
                var arg1: i32 = 0;
                var arg2: i32 = 0;
                if ((flags & 0x0001) != 0) { // words
                    if (p + 4 > g.len) break;
                    arg1 = readI16(g, p);
                    arg2 = readI16(g, p + 2);
                    p += 4;
                } else {
                    if (p + 2 > g.len) break;
                    arg1 = @as(i8, @bitCast(g[p]));
                    arg2 = @as(i8, @bitCast(g[p + 1]));
                    p += 2;
                }
                var csx: f32 = 1;
                var csy: f32 = 1;
                if ((flags & 0x0008) != 0) { // WE_HAVE_A_SCALE
                    if (p + 2 > g.len) break;
                    csx = f2dot14(readI16(g, p));
                    csy = csx;
                    p += 2;
                } else if ((flags & 0x0040) != 0) { // X_AND_Y_SCALE
                    if (p + 4 > g.len) break;
                    csx = f2dot14(readI16(g, p));
                    csy = f2dot14(readI16(g, p + 2));
                    p += 4;
                } else if ((flags & 0x0080) != 0) { // 2X2
                    if (p + 8 > g.len) break;
                    csx = f2dot14(readI16(g, p));
                    csy = f2dot14(readI16(g, p + 6));
                    p += 8;
                }
                // Only point-matching positioning unhandled (rare in modern CJK fonts); offsets work well
                try self.extractPoints(alloc, comp_gid, dx + @as(f32, @floatFromInt(arg1)) * sx, dy + @as(f32, @floatFromInt(arg2)) * sy, sx * csx, sy * csy, depth + 1, pts, contours, 0);
                if ((flags & 0x0020) == 0) break; // MORE_COMPONENTS
            }
        }
    }

    /// Rasterize glyph to alpha coverage at pixel size `em_px`.
    /// Returns bitmap in screen coords (y down), top offset relative to baseline (negative above).
    pub fn rasterize(self: *const TrueTypeFont, alloc: std.mem.Allocator, gid: u16, em_px: f32) !?Raster {
        const scale = em_px / self.units_per_em;
        var edges_u = std.ArrayListUnmanaged(Edge).empty;
        defer edges_u.deinit(alloc);
        try self.collectEdges(alloc, gid, &edges_u);
        if (edges_u.items.len == 0) return null;

        // convert to screen space: y_screen = -y_font * scale
        var min_x: f32 = 1e9;
        var max_x: f32 = -1e9;
        var min_y: f32 = 1e9;
        var max_y: f32 = -1e9;
        var screen_edges = try alloc.alloc(Edge, edges_u.items.len);
        defer alloc.free(screen_edges);
        for (edges_u.items, 0..) |e, i| {
            const sx0 = e.x0 * scale;
            const sy0 = -e.y0 * scale;
            const sx1 = e.x1 * scale;
            const sy1 = -e.y1 * scale;
            screen_edges[i] = .{ .x0 = sx0, .y0 = sy0, .x1 = sx1, .y1 = sy1 };
            min_x = @min(min_x, @min(sx0, sx1));
            max_x = @max(max_x, @max(sx0, sx1));
            min_y = @min(min_y, @min(sy0, sy1));
            max_y = @max(max_y, @max(sy0, sy1));
        }

        const left: i32 = @as(i32, @intFromFloat(@floor(min_x))) - 1;
        const right: i32 = @as(i32, @intFromFloat(@ceil(max_x))) + 1;
        const top: i32 = @as(i32, @intFromFloat(@floor(min_y))) - 1;
        const bottom: i32 = @as(i32, @intFromFloat(@ceil(max_y))) + 1;
        const w: i32 = right - left;
        const h: i32 = bottom - top;
        if (w <= 0 or h <= 0 or w > 4096 or h > 4096) return null;

        // Shift edges into local coordinates
        for (screen_edges) |*e| {
            e.x0 -= @floatFromInt(left);
            e.x1 -= @floatFromInt(left);
            e.y0 -= @floatFromInt(top);
            e.y1 -= @floatFromInt(top);
        }

        // 4x vertical supersampling coverage accumulation (fast, zero deps, smooth)
        const SS: usize = 4;
        const sub_h: i32 = h * @as(i32, SS);
        const coverage = try alloc.alloc(f32, @intCast(w * h));
        defer alloc.free(coverage);
        @memset(coverage, 0);

        const sub = try alloc.alloc(f32, @intCast(w));
        defer alloc.free(sub);
        const wu: usize = @intCast(w);
        const hu: usize = @intCast(h);
        const inv_ss = 1.0 / @as(f32, SS);

        var sy_i: i32 = 0;
        while (sy_i < sub_h) : (sy_i += 1) {
            @memset(sub, 0);
            const scan_y = (@as(f32, @floatFromInt(sy_i)) + 0.5) * inv_ss;
            // active intersections with x and winding
            var xs: [512]f32 = undefined;
            var dirs: [512]i32 = undefined;
            var n: usize = 0;
            for (screen_edges) |e| {
                const y0 = e.y0;
                const y1 = e.y1;
                if ((y0 <= scan_y and y1 > scan_y) or (y1 <= scan_y and y0 > scan_y)) {
                    if (n < 512) {
                        const t = (scan_y - y0) / (y1 - y0);
                        xs[n] = e.x0 + t * (e.x1 - e.x0);
                        dirs[n] = if (y1 > y0) 1 else -1;
                        n += 1;
                    }
                }
            }
            // insertion sort intersections by x
            var a: usize = 1;
            while (a < n) : (a += 1) {
                const vx = xs[a];
                const vd = dirs[a];
                var b = a;
                while (b > 0 and xs[b - 1] > vx) : (b -= 1) {
                    xs[b] = xs[b - 1];
                    dirs[b] = dirs[b - 1];
                }
                xs[b] = vx;
                dirs[b] = vd;
            }

            // non-zero winding rule span fill
            var winding: i32 = 0;
            var prev_x: f32 = 0;
            winding = 0;
            for (0..n) |j| {
                const xj = xs[j];
                if (winding != 0) {
                    // accumulate [prev_x, min(xj, w)]
                    fillSpan(sub, prev_x, xj, 1.0);
                }
                winding += dirs[j];
                prev_x = xj;
            }

            const row = @as(usize, @intCast(@divTrunc(sy_i, @as(i32, SS))));
            for (0..wu) |x| {
                coverage[row * wu + x] += sub[x] * (inv_ss / 1.0);
            }
        }

        const bitmap = try alloc.alloc(u8, wu * hu);
        for (coverage, 0..) |cv, i| {
            bitmap[i] = @intFromFloat(std.math.clamp(cv, 0, 1) * 255.0);
        }
        return .{ .bitmap = bitmap, .w = w, .h = h, .left = left, .top = top };
    }
};

fn fillSpan(row: []f32, x_start: f32, x_end: f32, weight: f32) void {
    if (x_end <= x_start) return;
    const w: f32 = @floatFromInt(row.len);
    const a = std.math.clamp(x_start, 0, w);
    const b = std.math.clamp(x_end, 0, w);
    if (b <= a) return;
    const ia: usize = @intFromFloat(@floor(a));
    const ib: usize = @intFromFloat(@floor(b));
    if (ia == ib) {
        row[ia] += (b - a) * weight;
        return;
    }
    if (ia < row.len) row[ia] += (1.0 - (a - @as(f32, @floatFromInt(ia)))) * weight;
    var x: usize = ia + 1;
    while (x < ib and x < row.len) : (x += 1) row[x] += weight;
    if (ib < row.len) row[ib] += (b - @as(f32, @floatFromInt(ib))) * weight;
}

const Point = struct { x: f32, y: f32, on_curve: bool };

fn buildEdgesFromContours(alloc: std.mem.Allocator, pts: []const Point, contours: []const usize, edges: *std.ArrayListUnmanaged(Edge)) !void {
    var start: usize = 0;
    for (contours) |last| {
        if (last >= pts.len or last < start) continue;
        const slice = pts[start .. last + 1];
        start = last + 1;
        if (slice.len == 0) continue;

        // TrueType contour convention: consecutive off-curve points imply a virtual midpoint on-curve
        // Build expanded point list with virtual on-curve midpoints, starting at an on-curve point
        var expanded = std.ArrayListUnmanaged(Point).empty;
        defer expanded.deinit(alloc);

        // find an on-curve point to start
        var start_idx: usize = 0;
        var found_on = false;
        for (slice, 0..) |p, i| {
            if (p.on_curve) {
                start_idx = i;
                found_on = true;
                break;
            }
        }
        if (!found_on) {
            // all off-curve: virtual start midpoint of first two
            const m = Point{
                .x = (slice[0].x + slice[slice.len - 1].x) * 0.5,
                .y = (slice[0].y + slice[slice.len - 1].y) * 0.5,
                .on_curve = true,
            };
            try expanded.append(alloc, m);
        }

        const n = slice.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const idx = (start_idx + i) % n;
            const p = slice[idx];
            const next_p = slice[(idx + 1) % n];
            if (p.on_curve) {
                try expanded.append(alloc, p);
            } else {
                if (next_p.on_curve) {
                    try expanded.append(alloc, p);
                } else {
                    const mid = Point{ .x = (p.x + next_p.x) * 0.5, .y = (p.y + next_p.y) * 0.5, .on_curve = true };
                    try expanded.append(alloc, p);
                    try expanded.append(alloc, mid);
                }
            }
        }
        // append the starting on-curve point at end so quadratic loop closes cleanly
        const first_pt = expanded.items[0];
        try expanded.append(alloc, first_pt);

        var k: usize = 0;
        var cur = expanded.items[0];
        while (k + 1 < expanded.items.len) {
            const next = expanded.items[k + 1];
            if (next.on_curve) {
                try addLine(alloc, edges, cur, next);
                cur = next;
                k += 1;
            } else if (k + 2 < expanded.items.len) {
                const ctrl = next;
                const endp = expanded.items[k + 2];
                try flattenQuad(alloc, edges, cur, ctrl, endp);
                cur = endp;
                k += 2;
            } else break;
        }
    }
}

fn addLine(alloc: std.mem.Allocator, edges: *std.ArrayListUnmanaged(Edge), a: Point, b: Point) !void {
    if (@abs(a.x - b.x) < 1e-4 and @abs(a.y - b.y) < 1e-4) return;
    try edges.append(alloc, .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y });
}

fn flattenQuad(alloc: std.mem.Allocator, edges: *std.ArrayListUnmanaged(Edge), p0: Point, p1: Point, p2: Point) !void {
    var prev = p0;
    const steps: usize = 8;
    for (1..steps + 1) |s| {
        const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
        const u = 1.0 - t;
        const p = Point{
            .x = u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
            .y = u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y,
            .on_curve = true,
        };
        try addLine(alloc, edges, prev, p);
        prev = p;
    }
}

fn f2dot14(v: i16) f32 {
    return @as(f32, @floatFromInt(v)) / 16384.0;
}

fn tag(comptime s: []const u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}

fn readU16(d: []const u8, off: usize) u16 {
    if (off + 2 > d.len) return 0;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn readI16(d: []const u8, off: usize) i16 {
    return @bitCast(readU16(d, off));
}

fn readU32(d: []const u8, off: usize) u32 {
    if (off + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

/// Pure Zig Win32 file reader (no libc fopen): supports Unicode paths.
pub fn readFilePureZig(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wp);
    const h = CreateFileW(wp.ptr, 0x80000000, 7, null, 3, 0x80, null); // GENERIC_READ, OPEN_EXISTING
    if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.FileNotFound;
    defer _ = CloseHandle(h);
    var size: u32 = 0;
    if (GetFileSize(h, null) != 0) size = GetFileSize(h, null) else size = 0;
    // handle files > 4GB not needed for fonts; handle 0 size
    if (size == 0) {
        // query via GetFileSizeEx
        var big: i64 = 0;
        if (GetFileSizeEx(h, &big) == 0 or big <= 0) return error.EmptyFile;
        size = @intCast(@min(big, 64 * 1024 * 1024));
    }
    const buf = try alloc.alloc(u8, size);
    errdefer alloc.free(buf);
    var read_bytes: u32 = 0;
    var offset: u32 = 0;
    while (offset < size) {
        const want = @min(size - offset, 1024 * 1024);
        if (ReadFile(h, buf[offset..].ptr, want, &read_bytes, null) == 0 or read_bytes == 0) break;
        offset += read_bytes;
    }
    if (offset != size) return error.ReadFailed;
    return buf;
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn GetFileSize(h: ?*anyopaque, high: ?*u32) u32;
extern "kernel32" fn GetFileSizeEx(h: ?*anyopaque, size: *i64) i32;
extern "kernel32" fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, read: *u32, ov: ?*anyopaque) i32;

