//! The colours the controls are drawn in. `default` is Haiku's light
//! neutral panel gray with a blue accent.

const Rgb = @import("../render/Color.zig");

const Palette = @This();

white: Rgb,
black: Rgb,
/// The panel background.
gray: Rgb,
/// Dimmed text and the outer edge of reliefs.
dark_gray: Rgb,
/// The inner shade of reliefs and the etched lines of group frames.
shade: Rgb,
/// The one-pixel outline of controls (buttons, fields, check boxes).
outline: Rgb,
/// The text of disabled controls.
disabled: Rgb,
/// The marks in controls: check marks, arrows, grips.
mark: Rgb,
/// Keyboard focus and the default button's ring.
focus: Rgb,
/// The background of selected rows, cells and items.
selection: Rgb,
/// The edge of a selected item drawn as a highlight box.
selection_edge: Rgb,
/// The fill of a slider's track and a chosen radio button's dot: the
/// top and bottom of its gradient.
accent_top: Rgb,
accent_bottom: Rgb,
/// A menu's background and the band behind the item under the pointer.
menu: Rgb,
menu_highlight: Rgb,

pub const default: Palette = .{
    .white = .gray(0xff),
    .black = .gray(0),
    .gray = .gray(0xd8),
    .dark_gray = .gray(0x80),
    .shade = .gray(0xb0),
    .outline = .gray(0x8c),
    .disabled = .gray(0x9c),
    .mark = .gray(0x30),
    .focus = .hex(0x224cd6),
    .selection = .hex(0xc4d6ef),
    .selection_edge = .hex(0x8aa6d0),
    .accent_top = .hex(0x92b8ec),
    .accent_bottom = .hex(0x4680d4),
    .menu = .gray(0xec),
    .menu_highlight = .gray(0xbc),
};
