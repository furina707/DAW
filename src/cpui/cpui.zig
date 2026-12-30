//! CPUI — pure Zig CPU-rendered UI library.
//! No C code, no libc, no GPU required.
pub const render = @import("render.zig");
pub const text = @import("text.zig");
pub const theme = @import("theme.zig");
pub const context = @import("context.zig");
pub const widgets = @import("widgets.zig");
pub const win32 = @import("win32.zig");

pub const Context = context.Context;
pub const Theme = context.Theme;
pub const Canvas = context.Canvas;
pub const Color = context.Color;
pub const Rect = context.Rect;
pub const Event = context.Event;
pub const EventKind = context.EventKind;
pub const Key = context.Key;
pub const BoxStyle = context.BoxStyle;
pub const Dim = context.Dim;
pub const Padding = context.Padding;
pub const TextBuffer = context.TextBuffer;
pub const ButtonStyle = context.ButtonStyleKind;
pub const IconKind = context.IconKind;
pub const iconButton = widgets.iconButton;
pub const Direction = context.Direction;
pub const Align = context.Align;

pub const label = widgets.label;
pub const monoLabel = widgets.monoLabel;
pub const button = widgets.button;
pub const buttonOpts = widgets.buttonOpts;
pub const toggle = widgets.toggle;
pub const checkbox = widgets.checkbox;
pub const slider = widgets.slider;
pub const sliderEx = widgets.sliderEx;
pub const progressBar = widgets.progressBar;
pub const textField = widgets.textField;
pub const separator = widgets.separator;

pub const hashId = context.hashId;
