//! High-level widget functions built on Context.
//! Call inside `ctx.beginFrame` / `ctx.endFrame`.
const std = @import("std");
const ctx_mod = @import("context.zig");
const render = @import("render.zig");

pub const Context = ctx_mod.Context;
pub const BoxStyle = ctx_mod.BoxStyle;
pub const WidgetResult = struct {
    clicked: bool = false,
    changed: bool = false,
    focused: bool = false,
    hovered: bool = false,
    id: ctx_mod.Id = 0,
};

fn idOrAuto(ctx: *Context, explicit: ?ctx_mod.Id, key: []const u8) ctx_mod.Id {
    if (explicit) |id| return id;
    _ = key;
    return ctx.autoId();
}

fn widgetNode(ctx: *Context, id: ctx_mod.Id, style: BoxStyle) usize {
    const idx = ctx.beginBox(style);
    ctx.closeBox();
    // keep parent as active container after leaf creation: beginBox pushed & closeBox popped
    _ = id;
    return idx;
}

pub fn label(ctx: *Context, text: []const u8, size: f32, col: ?render.Color, bold: bool) void {
    const t = ctx.theme;
    const sz = if (size > 0) size else t.font_md;
    const lh = ctx.fonts.lineHeight(ctx.s(sz), bold);
    const node = widgetNode(ctx, 0, .{
        .dir = .row,
        .w = .fit(),
        .h = .px(lh / ctx.scale),
        .align_items = .center,
    });
    ctx.attachVisual(node, null, .{ .label = .{
        .text = ctx.fa().dupe(u8, text) catch text,
        .size = sz,
        .col = col,
        .bold = bold,
    } });
}

/// Label rendered with the monospace font (for timecode / numeric readouts).
pub fn monoLabel(ctx: *Context, text: []const u8, size: f32, col: render.Color) void {
    const node = widgetNode(ctx, 0, .{
        .dir = .row,
        .w = .fit(),
        .h = .px(ctx.fonts.lineHeight(ctx.s(size), false) / ctx.scale),
        .align_items = .center,
    });
    ctx.attachVisual(node, null, .{ .mono_label = .{
        .text = ctx.fa().dupe(u8, text) catch text,
        .size = size,
        .col = col,
    } });
}

pub fn button(ctx: *Context, txt: []const u8, kind: ctx_mod.ButtonStyleKind) WidgetResult {
    return buttonOpts(ctx, null, txt, kind, true);
}

/// Fixed-size square icon button (transport controls).
pub fn iconButton(ctx: *Context, explicit_id: ?ctx_mod.Id, icon: ctx_mod.IconKind, kind: ctx_mod.ButtonStyleKind, size: f32) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, @tagName(icon));
    ctx.registerWidget(id, .button, true, true, .none, 0);
    const wd = ctx.stateOf(id);
    const node = widgetNode(ctx, id, .{
        .w = .px(size),
        .h = .px(size),
    });
    ctx.attachVisual(node, id, .{ .icon_button = .{
        .icon = icon,
        .kind = kind,
        .enabled = true,
        .wd = wd,
    } });
    return .{ .clicked = wd.clicked, .changed = wd.clicked, .focused = wd.focused, .hovered = wd.hovered, .id = id };
}

pub fn buttonOpts(ctx: *Context, explicit_id: ?ctx_mod.Id, txt: []const u8, kind: ctx_mod.ButtonStyleKind, enabled: bool) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, txt);
    ctx.registerWidget(id, .button, enabled, true, .none, 0);
    const wd = ctx.stateOf(id);
    const node = widgetNode(ctx, id, .{
        .w = .fit(),
        .h = .px(ctx.theme.button_h),
        .pad = .{}, // visualIntrinsic already includes horizontal padding
        .align_items = .center,
    });
    ctx.attachVisual(node, id, .{ .button = .{
        .label = ctx.fa().dupe(u8, txt) catch txt,
        .kind = kind,
        .enabled = enabled,
        .wd = wd,
    } });
    return .{
        .clicked = wd.clicked,
        .changed = wd.clicked,
        .focused = wd.focused,
        .hovered = wd.hovered,
        .id = id,
    };
}

pub fn toggle(ctx: *Context, explicit_id: ?ctx_mod.Id, txt: []const u8, value: *bool) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, txt);
    ctx.registerWidget(id, .toggle, true, true, .{ .toggle = value }, 0);
    const wd = ctx.stateOf(id);
    const node = widgetNode(ctx, id, .{
        .w = .fit(),
        .h = .px(ctx.s(22)),
        .align_items = .center,
    });
    ctx.attachVisual(node, id, .{ .toggle = .{
        .label = ctx.fa().dupe(u8, txt) catch txt,
        .value = value.*,
        .wd = wd,
    } });
    return .{ .clicked = wd.clicked, .changed = wd.changed, .focused = wd.focused, .hovered = wd.hovered, .id = id };
}

pub fn checkbox(ctx: *Context, explicit_id: ?ctx_mod.Id, txt: []const u8, value: *bool) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, txt);
    ctx.registerWidget(id, .checkbox, true, true, .{ .toggle = value }, 0);
    const wd = ctx.stateOf(id);
    const node = widgetNode(ctx, id, .{
        .w = .fit(),
        .h = .px(ctx.s(22)),
        .align_items = .center,
    });
    ctx.attachVisual(node, id, .{ .checkbox = .{
        .label = ctx.fa().dupe(u8, txt) catch txt,
        .value = value.*,
        .wd = wd,
    } });
    return .{ .clicked = wd.clicked, .changed = wd.changed, .focused = wd.focused, .hovered = wd.hovered, .id = id };
}

pub fn slider(ctx: *Context, explicit_id: ?ctx_mod.Id, txt: []const u8, value: *f32, min_v: f32, max_v: f32, step: f32) WidgetResult {
    return sliderEx(ctx, explicit_id, txt, value, min_v, max_v, step, 150, true);
}

/// Slider with explicit logical width and optional numeric value display.
pub fn sliderEx(ctx: *Context, explicit_id: ?ctx_mod.Id, txt: []const u8, value: *f32, min_v: f32, max_v: f32, step: f32, width: f32, show_value: bool) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, txt);
    ctx.registerWidget(id, .slider, true, true, .{ .slider = .{
        .value = value,
        .min = min_v,
        .max = max_v,
        .step = step,
    } }, 0);
    const wd = ctx.stateOf(id);
    const h: f32 = if (txt.len > 0) 34 else 18;
    const node = widgetNode(ctx, id, .{
        .w = .px(width),
        .h = .px(h),
    });
    ctx.attachVisual(node, id, .{ .slider = .{
        .label = ctx.fa().dupe(u8, txt) catch txt,
        .value = value.*,
        .min = min_v,
        .max = max_v,
        .step = step,
        .show_value = show_value,
        .wd = wd,
    } });
    return .{ .changed = wd.changed or wd.pressed, .focused = wd.focused, .hovered = wd.hovered, .id = id };
}

pub fn progressBar(ctx: *Context, value: f32, max_v: f32, width: f32) usize {
    const node = widgetNode(ctx, 0, .{
        .w = .px(width),
        .h = .px(10),
    });
    ctx.attachVisual(node, null, .{ .progress = .{ .value = value, .max = max_v } });
    return node;
}

pub fn textField(ctx: *Context, explicit_id: ?ctx_mod.Id, buf: *ctx_mod.TextBuffer, placeholder: []const u8, width: f32) WidgetResult {
    const id = idOrAuto(ctx, explicit_id, placeholder);
    ctx.registerWidget(id, .text_field, true, true, .{ .text = buf }, buf.buf.items.len);
    const wd = ctx.stateOf(id);
    const node = widgetNode(ctx, id, .{
        .w = .px(width),
        .h = .px(30),
        .align_items = .center,
    });
    ctx.attachVisual(node, id, .{ .text_field = .{
        .placeholder = ctx.fa().dupe(u8, placeholder) catch placeholder,
        .buffer = buf,
        .cursor = wd.cursor,
        .anchor = wd.anchor,
        .wd = wd,
    } });
    return .{ .changed = wd.changed, .focused = wd.focused, .hovered = wd.hovered, .id = id };
}

pub fn separator(ctx: *Context, vertical: bool) void {
    const node = widgetNode(ctx, 0, if (vertical) .{
        .w = .px(1),
        .h = .px(22),
    } else .{
        .w = .grow(),
        .h = .px(1),
    });
    ctx.attachVisual(node, null, .{ .separator = .{ .vertical = vertical } });
}
