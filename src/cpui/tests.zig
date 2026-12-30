const std = @import("std");
const cpui = @import("cpui.zig");
const text_mod = @import("text.zig");
const png_writer = @import("render.zig");
const testing = std.testing;

fn runFrame(ctx: *cpui.Context, cnv: *cpui.Canvas, comptime buildFn: fn (*cpui.Context) void) void {
    ctx.beginFrame(@floatFromInt(cnv.width), @floatFromInt(cnv.height));
    buildFn(ctx);
    ctx.endFrame(cnv);
}

const Pair = struct { ctx: cpui.Context, cnv: cpui.Canvas };

fn setupCtx() !Pair {
    const alloc = testing.allocator;
    const ctx = cpui.Context.init(alloc);
    const cnv = try cpui.Canvas.init(alloc, 400, 300);
    return .{ .ctx = ctx, .cnv = cnv };
}

fn cleanup(pair: *Pair) void {
    pair.ctx.deinit();
    testing.allocator.free(pair.cnv.px);
}

// ----- 1. Layout tests -----

test "Flex row: fixed + grow distributes remaining width" {
    var pair = try setupCtx();
    defer cleanup(&pair);

    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .row, .w = .px(300), .h = .px(50), .gap = 10 });
            _ = ctx.beginBox(.{ .w = .px(60), .h = .px(20) });
            ctx.closeBox();
            _ = ctx.beginBox(.{ .w = .grow(), .h = .px(20) });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);

    const root_child = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[root_child].first_child.?;
    const c2 = pair.ctx.nodes.items[c1].next_sibling.?;
    try testing.expectApproxEqAbs(60, pair.ctx.nodes.items[c1].rect.w, 0.01);
    // 300 - 60 - 10 gap = 230
    try testing.expectApproxEqAbs(230, pair.ctx.nodes.items[c2].rect.w, 0.01);
}

test "Flex column: padding + gap + grow fills container" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .column, .w = .px(200), .h = .px(200), .pad = cpui.Padding.all(10), .gap = 8 });
            _ = ctx.beginBox(.{ .w = .grow(), .h = .px(30) });
            ctx.closeBox();
            _ = ctx.beginBox(.{ .w = .grow(), .h = .grow() });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);

    const outer = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[outer].first_child.?;
    const c2 = pair.ctx.nodes.items[c1].next_sibling.?;
    // inner width = 200 - 20 = 180; inner height = 180; c2 = 180 - 30 - 8 = 142
    try testing.expectApproxEqAbs(180, pair.ctx.nodes.items[c1].rect.w, 0.01);
    try testing.expectApproxEqAbs(142, pair.ctx.nodes.items[c2].rect.h, 0.01);
    // x starts after left padding (root pad = 0, outer pad = 10)
    try testing.expectApproxEqAbs(10, pair.ctx.nodes.items[c1].rect.x, 0.01);
    try testing.expectApproxEqAbs(48, pair.ctx.nodes.items[c2].rect.y, 0.01);
}

test "Flex align_items center positions cross-axis correctly" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .row, .w = .px(200), .h = .px(100), .align_items = .center });
            _ = ctx.beginBox(.{ .w = .px(50), .h = .px(20) });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);
    const outer = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[outer].first_child.?;
    try testing.expectApproxEqAbs(40, pair.ctx.nodes.items[c1].rect.y, 0.01);
}

// ----- 2. Rendering tests -----

test "Rounded rect leaves corner pixel untouched, fills center" {
    var cnv = try cpui.Canvas.init(testing.allocator, 100, 100);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x000000);
    cnv.fillRoundRect(cpui.Rect.init(10, 10, 60, 60), 18, 0xffffff);
    // corner pixel (10, 10) must stay black
    try testing.expectEqual(@as(u32, 0xff000000), cnv.px[10 * 100 + 10]);
    // center (40, 40) must be white
    try testing.expectEqual(@as(u32, 0xffffffff), cnv.px[40 * 100 + 40]);
    // on straight edge (12, 40) must be white
    try testing.expectEqual(@as(u32, 0xffffffff), cnv.px[40 * 100 + 12]);
}

test "Clip stack prevents drawing outside bounds" {
    var cnv = try cpui.Canvas.init(testing.allocator, 100, 100);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x000000);
    const old = cnv.pushClip(cpui.Rect.init(20, 20, 30, 30));
    cnv.fillRect(cpui.Rect.init(0, 0, 100, 100), 0xff0000);
    cnv.setClip(old);
    try testing.expectEqual(@as(u32, 0xff000000), cnv.px[10 * 100 + 10]);
    try testing.expectEqual(@as(u32, 0xffff0000), cnv.px[25 * 100 + 25]);
}

test "Drop shadow and gradient write within memory bounds" {
    var cnv = try cpui.Canvas.init(testing.allocator, 120, 120);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x101010);
    cnv.dropShadow(cpui.Rect.init(10, 10, 40, 40), 8, 12, 4, cpui.render.withAlpha(0x000000, 0.6));
    cnv.fillLinearGradient(cpui.Rect.init(10, 10, 40, 40), 8, 0xff0000, 0x0000ff);
    // outer background untouched
    try testing.expectEqual(@as(u32, 0xff101010), cnv.px[2 * 120 + 2]);
}

// ----- 3. Widget interaction tests -----

test "Button click fires only when pressed and released inside" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var clicks: i32 = 0;
        fn build(ctx: *cpui.Context) void {
            const r = cpui.buttonOpts(ctx, 101, "Click me", .normal, true);
            if (r.clicked) clicks += 1;
        }
    };
    Ctx.clicks = 0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);

    // find button center
    var bx: f32 = 0;
    var by: f32 = 0;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 101) {
            bx = n.rect.centerX();
            by = n.rect.centerY();
        }
    }
    // press inside
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 0), Ctx.clicks);
    // release inside -> 1 click
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 1), Ctx.clicks);

    // press inside, drag out, release outside -> no click
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx + 300, .y = by + 200 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 1), Ctx.clicks);
}

test "Disabled button never fires" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var clicks: i32 = 0;
        fn build(ctx: *cpui.Context) void {
            if (cpui.buttonOpts(ctx, 102, "Disabled", .normal, false).clicked) clicks += 1;
        }
    };
    Ctx.clicks = 0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var bx: f32 = 20;
    var by: f32 = 15;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 102) {
            bx = n.rect.centerX();
            by = n.rect.centerY();
        }
    }
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 0), Ctx.clicks);
}

test "Slider pointer capture: drag outside bounds still tracks" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var val: f32 = 0.0;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.slider(ctx, 201, "Vol", &val, 0, 1, 0.01);
        }
    };
    Ctx.val = 0.0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);

    var sr: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 201) sr = n.rect;
    }
    // press on the slider's left-ish area
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = sr.x + sr.w * 0.5, .y = sr.bottom() - 6 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    const mid_val = Ctx.val;
    try testing.expect(mid_val > 0.2);

    // move far to the right beyond slider width: should clamp to max (1.0) due to pointer capture
    pair.ctx.pushEvent(.{ .kind = .mouse_move, .x = sr.right() + 200, .y = sr.y });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectApproxEqAbs(1.0, Ctx.val, 0.001);

    // release outside -> slider not clicked state, value stays 1.0
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = sr.right() + 200, .y = sr.y });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectApproxEqAbs(1.0, Ctx.val, 0.001);
}

test "TextField: focus, typing, UTF-8, selection, clipboard & filter" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    var name_buf = cpui.TextBuffer.init(testing.allocator, "");
    defer name_buf.deinit();
    var num_buf = cpui.TextBuffer.init(testing.allocator, "");
    defer num_buf.deinit();
    const F = struct {
        fn numFilter(cp: u21) bool {
            return cp >= '0' and cp <= '9';
        }
    };
    num_buf.filter = F.numFilter;

    const Ctx = struct {
        var name_ptr: *cpui.TextBuffer = undefined;
        var num_ptr: *cpui.TextBuffer = undefined;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.textField(ctx, 301, name_ptr, "name", 200);
            _ = cpui.textField(ctx, 302, num_ptr, "num", 200);
        }
    };
    Ctx.name_ptr = &name_buf;
    Ctx.num_ptr = &num_buf;

    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var r1: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 301) r1 = n.rect;
    }
    // click field 1
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = r1.centerX(), .y = r1.centerY() });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = r1.centerX(), .y = r1.centerY() });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 301), pair.ctx.focus_id);

    // type ASCII and Chinese
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'H' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'i' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '乐' });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("Hi乐", name_buf.text());

    // Ctrl+A then Ctrl+C
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .a, .ctrl = true });
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .c, .ctrl = true });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("Hi乐", pair.ctx.internal_clip.items);

    // Tab moves focus to field 2
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .tab });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 302), pair.ctx.focus_id);

    // numeric filter rejects letters, accepts digits
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'a' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '4' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'x' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '2' });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("42", num_buf.text());

    // Ctrl+V pastes filtered content from clipboard? Clipboard is "Hi乐" (all filtered out)
    pair.ctx.setClipboardText("987");
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .v, .ctrl = true });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("42987", num_buf.text());

    // Backspace removes last char
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .backspace });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("4298", num_buf.text());

    // Clicking outside unfocuses
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = 390, .y = 290 });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = 390, .y = 290 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 0), pair.ctx.focus_id);
}

test "Toggle and checkbox update bound booleans" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    var flag = false;
    const Ctx = struct {
        var p: *bool = undefined;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.toggle(ctx, 401, "Enable", p);
        }
    };
    Ctx.p = &flag;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var r: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 401) r = n.rect;
    }
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = r.centerX(), .y = r.centerY() });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = r.centerX(), .y = r.centerY() });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expect(flag);
}

test "Theme switch changes rendered background pixels" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    runFrame(&pair.ctx, &pair.cnv, struct {
        fn build(_: *cpui.Context) void {}
    }.build);
    const dark_bg = pair.cnv.px[0];
    pair.ctx.setTheme(cpui.Theme.light());
    runFrame(&pair.ctx, &pair.cnv, struct {
        fn build(_: *cpui.Context) void {}
    }.build);
    const light_bg = pair.cnv.px[0];
    try testing.expect(dark_bg != light_bg);
}

test "Pure-Zig TrueType parser rasterizes Latin and CJK glyphs" {
    const alloc = testing.allocator;
    var font = try text_mod.TrueTypeFont.load(alloc, "C:\\Windows\\Fonts\\segoeui.ttf");
    defer font.deinit(alloc);
    const gA = font.glyphIndex('A');
    try testing.expect(gA != 0);
    try testing.expect(font.advanceUnits(gA) > 100);
    const r = (try font.rasterize(alloc, gA, 32)).?;
    defer alloc.free(r.bitmap);
    try testing.expect(r.w > 5 and r.h > 10);
    // non-zero pixels inside glyph bitmap
    var non_zero: usize = 0;
    for (r.bitmap) |b| {
        if (b > 64) non_zero += 1;
    }
    try testing.expect(non_zero > 20);

    var cjk = try text_mod.TrueTypeFont.load(alloc, "C:\\Windows\\Fonts\\msyh.ttc");
    defer cjk.deinit(alloc);
    const gZhong = cjk.glyphIndex('中');
    try testing.expect(gZhong != 0);
    const rc = (try cjk.rasterize(alloc, gZhong, 32)).?;
    defer alloc.free(rc.bitmap);
    try testing.expect(rc.w >= 20);
}

test "Pure-Zig PNG writer produces valid PNG signature and chunks" {
    const path = "cpui_test_png_test.png";
    var rgba: [16 * 16 * 4]u8 = @splat(0);
    for (0..256) |i| rgba[i * 4] = @truncate(i);
    try png_writer.writePng(testing.allocator, path, &rgba, 16, 16);
    const bytes = try text_mod.readFilePureZig(testing.allocator, path);
    defer testing.allocator.free(bytes);
    // delete test file via Win32
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, path);
    defer testing.allocator.free(wp);
    _ = DeleteFileW(wp.ptr);

    try testing.expect(bytes.len > 100);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", bytes[0..8]);
    try testing.expectEqualStrings("IHDR", bytes[12..16]);
    // uncompressed zlib stream => fairly large file
    try testing.expect(bytes.len > 16 * 16 * 4);
}

extern "kernel32" fn DeleteFileW(path: [*:0]const u16) i32;

