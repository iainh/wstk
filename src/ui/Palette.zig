//! The colours the controls are drawn in. `default` is Haiku's light
//! neutral panel gray with a blue accent; `withAccent` gives the same
//! panel with another accent, as macOS's accent colours do.

const Rgb = @import("../render/Color.zig");

const Palette = @This();

white: Rgb,
black: Rgb,
/// The panel background.
gray: Rgb,
/// The outer edge of reliefs, and lines and fills as dark.
dark_gray: Rgb,
/// Text that matters less than the rest, such as notes and
/// placeholders: dark enough to read on the panel, a menu, white and
/// the selection.
secondary: Rgb,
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
/// A control's face (buttons, scroller knobs, slider thumbs): the top
/// and bottom of its gradient and its outline, in each state.
face: Face,
face_pushed: Face,
face_disabled: Face,
/// The box of a check box or radio button: the top and bottom of its
/// gradient, and while it is pressed.
box: Gradient,
box_pushed: Gradient,
/// The inner shadow along a well's top and left.
well_shadow: Rgb,
/// A scroller's trough, across it.
trough: Gradient,
/// A slider's track after its thumb, top to bottom.
track: Gradient,

pub const Gradient = struct { top: Rgb, bottom: Rgb };
pub const Face = struct { top: Rgb, bottom: Rgb, edge: Rgb };

pub const default: Palette = .{
    .white = .gray(0xff),
    .black = .gray(0),
    .gray = .gray(0xd8),
    .dark_gray = .gray(0x80),
    .secondary = .gray(0x58),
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
    .face = .{ .top = .gray(0xfa), .bottom = .gray(0xdc), .edge = .gray(0x8c) },
    .face_pushed = .{ .top = .gray(0xc2), .bottom = .gray(0xd4), .edge = .gray(0x70) },
    .face_disabled = .{ .top = .gray(0xec), .bottom = .gray(0xe0), .edge = .gray(0xb8) },
    .box = .{ .top = .gray(0xff), .bottom = .gray(0xec) },
    .box_pushed = .{ .top = .gray(0xd4), .bottom = .gray(0xc4) },
    .well_shadow = .gray(0xe4),
    .trough = .{ .top = .gray(0xbc), .bottom = .gray(0xc8) },
    .track = .{ .top = .gray(0xf4), .bottom = .gray(0xff) },
};

/// The accent colours a user can choose, as macOS offers them: what
/// selections, focus rings, slider tracks and chosen radio buttons are
/// drawn in.
pub const Accent = enum {
    blue,
    purple,
    pink,
    red,
    orange,
    yellow,
    green,
    graphite,

    /// The Global domain's key, with the accent's name as its value.
    pub const key = "AccentColor";

    pub const names = [_][]const u8{ "Blue", "Purple", "Pink", "Red", "Orange", "Yellow", "Green", "Graphite" };

    pub fn name(a: Accent) []const u8 {
        return names[@intFromEnum(a)];
    }

    /// The accent named `s` in any case; blue for any other.
    pub fn parse(s: []const u8) Accent {
        for (names, 0..) |n, i| if (@import("std").ascii.eqlIgnoreCase(n, s)) return @enumFromInt(i);
        return .blue;
    }

    /// The accent itself, and the deeper shade focus rings take.
    fn colors(a: Accent) [2]Rgb {
        return switch (a) {
            .blue => .{ default.accent_bottom, default.focus },
            .purple => .{ .hex(0x9a5cc6), .hex(0x7a2fb5) },
            .pink => .{ .hex(0xe0609a), .hex(0xc72a74) },
            .red => .{ .hex(0xe0524a), .hex(0xc4261e) },
            .orange => .{ .hex(0xf08a30), .hex(0xd0650a) },
            .yellow => .{ .hex(0xe8c030), .hex(0xb08c00) },
            .green => .{ .hex(0x5ab048), .hex(0x2f8a1e) },
            .graphite => .{ .hex(0x8c8c8c), .hex(0x5a5a5a) },
        };
    }
};

/// The default palette with `a` in place of its blue: the slider fill
/// and radio dot, the focus ring, and the selection and its edge, each
/// mixed from the accent as the blue ones are. Blue keeps the default's
/// hand-picked colours.
pub fn withAccent(a: Accent) Palette {
    if (a == .blue) return default;
    const c = a.colors();
    var p = default;
    p.accent_bottom = c[0];
    p.accent_top = Rgb.mix(c[0], p.white, 42, 100);
    p.selection = Rgb.mix(c[0], p.white, 68, 100);
    p.selection_edge = Rgb.mix(c[0], p.gray, 45, 100);
    p.focus = c[1];
    return p;
}

test "an accent replaces the blue colours and nothing else" {
    const std = @import("std");
    try std.testing.expectEqual(default, withAccent(.blue));
    const g = withAccent(.green);
    try std.testing.expectEqual(Rgb.hex(0x5ab048), g.accent_bottom);
    // The selection is light, as the blue one is, and greener than it is red or blue.
    try std.testing.expect(g.selection.g > 0xd0 and g.selection.g > g.selection.r and g.selection.g > g.selection.b);
    try std.testing.expect(!std.meta.eql(g.focus, default.focus));
    try std.testing.expectEqual(default.face, g.face);
    try std.testing.expectEqual(default.gray, g.gray);
    try std.testing.expectEqual(Accent.orange, Accent.parse("ORANGE"));
    try std.testing.expectEqual(Accent.blue, Accent.parse("Chartreuse"));
}
