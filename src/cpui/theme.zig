//! Theme tokens: all colors, radii, spacing and typography come from here so
//! switching Dark / Light updates every widget at once.
const render = @import("render.zig");
const Color = render.Color;
const rgb = render.rgb;

pub const Theme = struct {
    name: []const u8 = "Dark",

    // surfaces
    bg: Color,
    panel: Color,
    elevated: Color,
    field: Color,

    // borders & text
    border: Color,
    border_strong: Color,
    text: Color,
    text_secondary: Color,
    text_muted: Color,

    // semantic colors
    accent: Color,
    accent_hover: Color,
    accent_pressed: Color,
    success: Color,
    danger: Color,
    warning: Color,

    // geometry (logical px before UI scale)
    radius_sm: f32 = 6,
    radius_md: f32 = 8,
    radius_lg: f32 = 12,

    // typography
    font_sm: f32 = 12,
    font_md: f32 = 13,
    font_lg: f32 = 15,
    font_xl: f32 = 20,

    // control metrics
    control_h: f32 = 30,
    button_h: f32 = 30,

    pub fn dark() Theme {
        return .{
            .name = "Dark",
            .bg = rgb(0x0e, 0x11, 0x1a),
            .panel = rgb(0x15, 0x1a, 0x27),
            .elevated = rgb(0x20, 0x28, 0x3b),
            .field = rgb(0x0b, 0x0e, 0x16),
            .border = rgb(0x29, 0x35, 0x4a),
            .border_strong = rgb(0x3d, 0x4c, 0x68),
            .text = rgb(0xec, 0xf0, 0xfa),
            .text_secondary = rgb(0xa7, 0xb2, 0xc9),
            .text_muted = rgb(0x72, 0x80, 0x9b),
            .accent = rgb(0x8b, 0x5c, 0xf6),
            .accent_hover = rgb(0x9d, 0x75, 0xff),
            .accent_pressed = rgb(0x73, 0x44, 0xdc),
            .success = rgb(0x35, 0xd6, 0xbb),
            .danger = rgb(0xfa, 0x63, 0x7b),
            .warning = rgb(0xf5, 0xad, 0x55),
        };
    }

    pub fn light() Theme {
        return .{
            .name = "Light",
            .bg = rgb(0xec, 0xef, 0xf5),
            .panel = rgb(0xf8, 0xf9, 0xfc),
            .elevated = rgb(0xff, 0xff, 0xff),
            .field = rgb(0xff, 0xff, 0xff),
            .border = rgb(0xd6, 0xdc, 0xe8),
            .border_strong = rgb(0xb8, 0xc2, 0xd6),
            .text = rgb(0x18, 0x20, 0x33),
            .text_secondary = rgb(0x45, 0x52, 0x6c),
            .text_muted = rgb(0x7b, 0x86, 0x9c),
            .accent = rgb(0x7c, 0x3a, 0xed),
            .accent_hover = rgb(0x6d, 0x28, 0xd9),
            .accent_pressed = rgb(0x5b, 0x21, 0xb6),
            .success = rgb(0x0d, 0xa5, 0x8f),
            .danger = rgb(0xe1, 0x1d, 0x48),
            .warning = rgb(0xd9, 0x77, 0x06),
            .radius_sm = 6,
            .radius_md = 8,
            .radius_lg = 12,
        };
    }
};
