//! The Settings domain (defaults.c): every
//! option with its default, the converters that validate and convert each
//! value (booleans, integers, enumerations, textures, colours, fonts, key
//! bindings, cursors, ...), how the user domain is merged over the global
//! one, and how a changed domain is applied on reload.
//!
//! Converters behave like Window Maker's, quirks included: a value of the
//! wrong type is replaced by the option's default, an unconvertible
//! boolean, integer, colour, texture or cursor falls back to the default,
//! and an invalid enumeration, key binding or modifier keeps the previous
//! value (zero at startup).
//!
//! Window Maker turns property lists case-insensitive the first time it
//! reads its defaults and never turns them back; `Defaults.init` does the
//! same with `proplist.setCaseSensitive(false)`.

const std = @import("std");
const c = @import("c");
const proplist = @import("proplist.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const PropList = proplist.PropList;

pub const window_attributes = @import("defaults/window_attributes.zig");

// Values.

/// An XColor's components as XParseColor returns them.
pub const Color = struct {
    red: u16,
    green: u16,
    blue: u16,

    /// The 8-bit RColor Window Maker derives with `>> 8`.
    pub fn rgb8(col: Color) RColor {
        return .{ .red = @intCast(col.red >> 8), .green = @intCast(col.green >> 8), .blue = @intCast(col.blue >> 8) };
    }
};

pub const RColor = struct { red: u8, green: u8, blue: u8 };

pub const GradientDirection = enum { horizontal, vertical, diagonal };
pub const PixmapStyle = enum { tile, scale, center };

/// A parsed texture specification (parse_texture). Images are named, not
/// loaded; `Options.image_found` decides whether they exist.
pub const Texture = union(enum) {
    solid: Color,
    gradient: struct { direction: GradientDirection, from: RColor, to: RColor },
    igradient: struct { colors1: [2]RColor, thickness1: i32, colors2: [2]RColor, thickness2: i32 },
    mgradient: struct { direction: GradientDirection, colors: []RColor },
    pixmap: struct { style: PixmapStyle, file: []u8, color: Color },
    tgradient: struct { direction: GradientDirection, file: []u8, opacity: i32, from: RColor, to: RColor },

    fn deinit(t: Texture, gpa: Allocator) void {
        switch (t) {
            .mgradient => |m| gpa.free(m.colors),
            .pixmap => |p| gpa.free(p.file),
            .tgradient => |g| gpa.free(g.file),
            else => {},
        }
    }
};

/// A parsed cursor specification (parse_cursor).
pub const Cursor = union(enum) {
    none,
    /// An X cursor font glyph (XC_*).
    builtin: u8,
    bitmap: struct { bitmap: []u8, mask: []u8 },

    fn deinit(cur: Cursor, gpa: Allocator) void {
        switch (cur) {
            .bitmap => |b| {
                gpa.free(b.bitmap);
                gpa.free(b.mask);
            },
            else => {},
        }
    }
};

/// A key binding: X modifier mask and keysym. Keysym 0 is no binding.
pub const Shortcut = struct {
    modifiers: u32 = 0,
    keysym: u32 = 0,
};

pub const Kind = enum {
    boolean,
    int,
    coord,
    path_list,
    enumeration,
    texture,
    ws_back,
    ws_specific_back,
    font,
    color,
    keybind,
    mod_mask,
    proplist,
    cursor,
};

pub const Value = union(Kind) {
    boolean: bool,
    int: i32,
    coord: [2]i32,
    /// The paths joined with ':'.
    path_list: []u8,
    enumeration: u8,
    texture: ?Texture,
    /// The texture array as written, or null for None.
    ws_back: ?*PropList,
    ws_specific_back: ?*PropList,
    /// The font name, as given to WMCreateFont.
    font: []u8,
    color: ?Color,
    keybind: Shortcut,
    mod_mask: u32,
    proplist: ?*PropList,
    cursor: ?Cursor,

    fn zero(kind: Kind) Value {
        return switch (kind) {
            .boolean => .{ .boolean = false },
            .int => .{ .int = 0 },
            .coord => .{ .coord = .{ 0, 0 } },
            .path_list => .{ .path_list = &.{} },
            .enumeration => .{ .enumeration = 0 },
            .texture => .{ .texture = null },
            .ws_back => .{ .ws_back = null },
            .ws_specific_back => .{ .ws_specific_back = null },
            .font => .{ .font = &.{} },
            .color => .{ .color = null },
            .keybind => .{ .keybind = .{} },
            .mod_mask => .{ .mod_mask = 0 },
            .proplist => .{ .proplist = null },
            .cursor => .{ .cursor = null },
        };
    }

    fn deinit(v: Value, gpa: Allocator) void {
        switch (v) {
            .path_list, .font => |s| gpa.free(s),
            .texture => |t| if (t) |tt| tt.deinit(gpa),
            .ws_back, .ws_specific_back, .proplist => |p| if (p) |pp| pp.release(),
            .cursor => |cur| if (cur) |cc| cc.deinit(gpa),
            else => {},
        }
    }
};

/// XParseColor as Xlib and the X server's colour database answer it (see
/// raster.parseColor16).
pub fn parseColor(spec: []const u8) ?Color {
    const col = @import("../render/raster.zig").parseColor16(spec) orelse return null;
    return .{ .red = col.red, .green = col.green, .blue = col.blue };
}

// C number parsing.

/// glibc `sscanf(s, "%i", &int)`: optional space and sign, then hex after
/// "0x", octal after "0", else decimal. The value saturates as a C long
/// and is then truncated to int. Returns null when no digit is read.
pub fn scanInt(s: []const u8) ?i32 {
    var i: usize = 0;
    while (i < s.len and isCSpace(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i < s.len and s[i] == '0') {
        base = 8;
        if (i + 1 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
            if (i + 2 < s.len and std.ascii.isHex(s[i + 2])) {
                base = 16;
                i += 2;
            } else {
                // "0x" without a hex digit reads as 0.
                return 0;
            }
        }
    }
    return digitsToInt(s[i..], base, neg);
}

/// glibc `atoi`: `(int)strtol(s, NULL, 10)`, 0 when there is no number.
pub fn atoi(s: []const u8) i32 {
    var i: usize = 0;
    while (i < s.len and isCSpace(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    return digitsToInt(s[i..], 10, neg) orelse 0;
}

fn digitsToInt(s: []const u8, base: u8, neg: bool) ?i32 {
    var acc: i128 = 0;
    var n: usize = 0;
    for (s) |ch| {
        const d = std.fmt.charToDigit(ch, base) catch break;
        acc = @min(acc * base + d, @as(i128, std.math.maxInt(c_long)) + 1);
        n += 1;
    }
    if (n == 0) return null;
    if (neg) acc = -acc;
    const long: c_long = @intCast(std.math.clamp(acc, std.math.minInt(c_long), std.math.maxInt(c_long)));
    return @truncate(long);
}

fn isCSpace(ch: u8) bool {
    return ch == ' ' or (ch >= '\t' and ch <= '\r');
}

// Modifiers and key bindings.

pub const Mod = struct {
    pub const shift: u32 = 1 << 0;
    pub const lock: u32 = 1 << 1;
    pub const control: u32 = 1 << 2;
    pub const mod1: u32 = 1 << 3;
    pub const mod2: u32 = 1 << 4;
    pub const mod3: u32 = 1 << 5;
    pub const mod4: u32 = 1 << 6;
    pub const mod5: u32 = 1 << 7;
};

/// Which modifier bits carry Alt, Meta, Super and Hyper, as
/// x_reset_modifier_mapping derives them from the X modifier map. Zero
/// means the keymap has no such modifier.
pub const ModifierMap = struct {
    alt: u32,
    meta: u32,
    super: u32,
    hyper: u32,

    /// Xwayland's default keymap (evdev, pc105, us): Alt_L and Alt_R on
    /// Mod1 with no Meta key, so Mod1 becomes Meta and Alt is unset; Super
    /// on Mod4; no Hyper.
    pub const xwayland: ModifierMap = .{ .alt = 0, .meta = Mod.mod1, .super = Mod.mod4, .hyper = 0 };
};

/// wXModifierFromKey: a modifier name (any case), or null when it is not a
/// modifier or the keymap has no such modifier.
pub fn modifierFromName(map: ModifierMap, name: []const u8) ?u32 {
    const table = [_]struct { []const u8, u32 }{
        .{ "SHIFT", Mod.shift }, .{ "CONTROL", Mod.control }, .{ "ALT", map.alt },
        .{ "META", map.meta },   .{ "SUPER", map.super },     .{ "HYPER", map.hyper },
        .{ "MOD1", Mod.mod1 },   .{ "MOD2", Mod.mod2 },       .{ "MOD3", Mod.mod3 },
        .{ "MOD4", Mod.mod4 },   .{ "MOD5", Mod.mod5 },
    };
    for (table) |t| {
        if (std.ascii.eqlIgnoreCase(name, t[0])) return if (t[1] != 0) t[1] else null;
    }
    return null;
}

pub const ShortcutError = error{ InvalidModifier, InvalidKeysym };

/// getKeybind's parsing: "None" (any case) for no binding, else modifiers
/// and a keysym name joined by '+', such as "Mod1+Shift+Tab". Like Window
/// Maker it only reads the first 31 bytes. Whether the keymap can produce
/// the keysym is checked by the caller.
pub fn parseShortcut(map: ModifierMap, spec: []const u8) ShortcutError!Shortcut {
    if (std.ascii.eqlIgnoreCase(spec, "NONE")) return .{};
    var buf: [max_shortcut_length]u8 = undefined;
    const end = std.mem.indexOfScalar(u8, spec, 0) orelse spec.len;
    const text = spec[0..@min(end, max_shortcut_length - 1)];
    var sc: Shortcut = .{};
    var parts = std.mem.splitScalar(u8, text, '+');
    var part = parts.next().?;
    while (parts.next()) |next| : (part = next) {
        sc.modifiers |= modifierFromName(map, part) orelse return error.InvalidModifier;
    }
    @memcpy(buf[0..part.len], part);
    buf[part.len] = 0;
    const sym = c.xkb_keysym_from_name(@ptrCast(&buf), c.XKB_KEYSYM_NO_FLAGS);
    if (sym == 0) return error.InvalidKeysym;
    sc.keysym = sym;
    return sc;
}

const max_shortcut_length = 32;

/// The modifiers in the order shortcuts name them, with their X names
/// and the names on the keys (Alt on Mod1, Super on Mod4, as in
/// Xwayland's keymap).
const shortcut_mods = [_]struct { u32, []const u8, []const u8 }{
    .{ Mod.control, "Control", "Ctrl" }, .{ Mod.shift, "Shift", "Shift" },
    .{ Mod.mod1, "Mod1", "Alt" },        .{ Mod.mod4, "Mod4", "Super" },
    .{ Mod.mod2, "Mod2", "Mod2" },       .{ Mod.mod3, "Mod3", "Mod3" },
    .{ Mod.mod5, "Mod5", "Mod5" },
};

/// The text `parseShortcut` reads back as `sc`: "None", or the modifiers
/// by their X names and the keysym's name, such as "Mod1+Shift+Tab".
/// Null when `buf` is too small.
pub fn shortcutSpec(buf: []u8, sc: Shortcut) ?[]const u8 {
    if (sc.keysym == 0) return "None";
    var w: std.Io.Writer = .fixed(buf);
    for (shortcut_mods) |m| if (sc.modifiers & m[0] != 0) w.print("{s}+", .{m[1]}) catch return null;
    var name: [64]u8 = undefined;
    const n = c.xkb_keysym_get_name(sc.keysym, &name, name.len);
    if (n <= 0 or n >= name.len) return null;
    w.writeAll(name[0..@intCast(n)]) catch return null;
    return w.buffered();
}

/// What `sc` reads as on the keys, such as "Ctrl+Alt+T" or "Super+F3";
/// "" for none. Null when `buf` is too small.
pub fn shortcutLabel(buf: []u8, sc: Shortcut) ?[]const u8 {
    if (sc.keysym == 0) return "";
    var w: std.Io.Writer = .fixed(buf);
    for (shortcut_mods) |m| if (sc.modifiers & m[0] != 0) w.print("{s}+", .{m[2]}) catch return null;
    const names = [_]struct { u32, []const u8 }{
        .{ c.XKB_KEY_XF86LaunchA, "Window Overview" }, .{ c.XKB_KEY_space, "Space" },
        .{ c.XKB_KEY_Prior, "Page Up" },               .{ c.XKB_KEY_Next, "Page Down" },
        .{ c.XKB_KEY_ISO_Left_Tab, "Tab" },            .{ c.XKB_KEY_Print, "Print Screen" },
    };
    for (names) |k| if (k[0] == sc.keysym) {
        w.writeAll(k[1]) catch return null;
        return w.buffered();
    };
    const upper = c.xkb_keysym_to_upper(sc.keysym);
    var name: [64]u8 = undefined;
    const cp = c.xkb_keysym_to_utf32(upper);
    if (cp > 0x20 and cp < 0x7f) {
        w.writeByte(@intCast(cp)) catch return null;
        return w.buffered();
    }
    const n = c.xkb_keysym_get_name(sc.keysym, &name, name.len);
    if (n <= 0 or n >= name.len) return null;
    var text = name[0..@intCast(n)];
    if (std.mem.startsWith(u8, text, "XF86")) text = text[4..];
    w.writeAll(text) catch return null;
    return w.buffered();
}

// The options, in Window Maker's order (staticOptionList and optionList in
// src/defaults.c; KEEP_XKB_LOCK_STATUS is off). Order matters: PixmapPath
// is converted before the textures that search it.

pub const EnumName = struct { name: []const u8, value: u8, alias: bool = false };

pub const Option = struct {
    key: []const u8,
    /// The default as a property list description. PixmapPath and IconPath
    /// contain #pkgdatadir# and #pixmapdir#, replaced from `Options`; the
    /// user's XDG data and cache directories are searched around them
    /// (xdg_paths.searchPath), so they are not listed.
    default: []const u8,
    kind: Kind,
    /// For enumerations: the accepted names, compared without case.
    names: []const EnumName = &.{},
    /// For integers: the lowest and highest value taken; others are
    /// moved to the nearer one, so code using the value cannot overflow.
    limits: ?[2]i32 = null,
};

/// Read once at startup (wReadStaticDefaults).
pub const static_options = [_]Option{
    .{ .key = "ColormapSize", .default = "4", .kind = .int },
    .{ .key = "DisableDithering", .default = "NO", .kind = .boolean },
    .{ .key = "IconSize", .default = "64", .kind = .int, .limits = .{ 16, 1024 } },
    .{ .key = "ModifierKey", .default = "Mod1", .kind = .mod_mask },
    .{ .key = "FocusMode", .default = "manual", .kind = .enumeration, .names = &focus_modes },
    .{ .key = "NewStyle", .default = "new", .kind = .enumeration, .names = &titlebar_modes },
    .{ .key = "DisableDock", .default = "NO", .kind = .boolean },
    .{ .key = "DisableClip", .default = "NO", .kind = .boolean },
    .{ .key = "DisableDrawers", .default = "NO", .kind = .boolean },
    .{ .key = "ClipMergedInDock", .default = "NO", .kind = .boolean },
    .{ .key = "DisableMiniwindows", .default = "NO", .kind = .boolean },
    .{ .key = "EnableWorkspacePager", .default = "NO", .kind = .boolean },
    .{ .key = "SwitchPanelIconSize", .default = "64", .kind = .int },
};
/// Read at startup and on every change of the domain (wReadDefaults).
pub const options = [_]Option{
    .{ .key = "IconPosition", .default = "blh", .kind = .enumeration, .names = &icon_positions },
    .{ .key = "IconificationStyle", .default = "Genie", .kind = .enumeration, .names = &iconification_styles },
    .{ .key = "EnforceIconMargin", .default = "YES", .kind = .boolean },
    .{ .key = "DisableWSMouseActions", .default = "NO", .kind = .boolean },
    .{ .key = "MouseLeftButtonAction", .default = "SelectWindows", .kind = .enumeration, .names = &mouse_button_actions },
    .{ .key = "MouseMiddleButtonAction", .default = "OpenWindowListMenu", .kind = .enumeration, .names = &mouse_button_actions },
    .{ .key = "MouseRightButtonAction", .default = "OpenApplicationsMenu", .kind = .enumeration, .names = &mouse_button_actions },
    .{ .key = "MouseBackwardButtonAction", .default = "None", .kind = .enumeration, .names = &mouse_button_actions },
    .{ .key = "MouseForwardButtonAction", .default = "None", .kind = .enumeration, .names = &mouse_button_actions },
    .{ .key = "MouseWheelAction", .default = "None", .kind = .enumeration, .names = &mouse_wheel_actions },
    .{ .key = "MouseWheelTiltAction", .default = "None", .kind = .enumeration, .names = &mouse_wheel_actions },
    .{ .key = "PixmapPath", .default = "(\"~/pixmaps\",\"#pkgdatadir#/Pixmaps\",\"#pkgdatadir#/Backgrounds\",\"#pixmapdir#\")", .kind = .path_list },
    .{ .key = "IconPath", .default = "(\"~/pixmaps\",\"#pkgdatadir#/Icons\",\"#pkgdatadir#/Pixmaps\",\"#pixmapdir#\")", .kind = .path_list },
    .{ .key = "ColormapMode", .default = "auto", .kind = .enumeration, .names = &colormap_modes },
    .{ .key = "AutoFocus", .default = "YES", .kind = .boolean },
    .{ .key = "RaiseDelay", .default = "0", .kind = .int },
    .{ .key = "CirculateRaise", .default = "NO", .kind = .boolean },
    .{ .key = "Superfluous", .default = "YES", .kind = .boolean },
    .{ .key = "AdvanceToNewWorkspace", .default = "NO", .kind = .boolean },
    .{ .key = "CycleWorkspaces", .default = "NO", .kind = .boolean },
    .{ .key = "WorkspaceNameDisplayPosition", .default = "center", .kind = .enumeration, .names = &display_positions },
    .{ .key = "WorkspaceBorder", .default = "None", .kind = .enumeration, .names = &workspace_border },
    .{ .key = "WorkspaceBorderSize", .default = "0", .kind = .int },
    .{ .key = "StickyIcons", .default = "NO", .kind = .boolean },
    .{ .key = "SaveSessionOnExit", .default = "NO", .kind = .boolean },
    .{ .key = "WrapMenus", .default = "NO", .kind = .boolean },
    .{ .key = "ScrollableMenus", .default = "YES", .kind = .boolean },
    .{ .key = "MenuScrollSpeed", .default = "fast", .kind = .enumeration, .names = &speeds },
    .{ .key = "IconSlideSpeed", .default = "fast", .kind = .enumeration, .names = &speeds },
    .{ .key = "ShadeSpeed", .default = "fast", .kind = .enumeration, .names = &speeds },
    .{ .key = "BounceAppIconsWhenUrgent", .default = "YES", .kind = .boolean },
    .{ .key = "RaiseAppIconsWhenBouncing", .default = "NO", .kind = .boolean },
    .{ .key = "DoNotMakeAppIconsBounce", .default = "NO", .kind = .boolean },
    .{ .key = "DoubleClickTime", .default = "250", .kind = .int },
    .{ .key = "ClipAutoraiseDelay", .default = "600", .kind = .int },
    .{ .key = "ClipAutolowerDelay", .default = "1000", .kind = .int },
    .{ .key = "ClipAutoexpandDelay", .default = "600", .kind = .int },
    .{ .key = "ClipAutocollapseDelay", .default = "1000", .kind = .int },
    .{ .key = "WrapAppiconsInDock", .default = "YES", .kind = .boolean },
    .{ .key = "AlignSubmenus", .default = "NO", .kind = .boolean },
    .{ .key = "ViKeyMenus", .default = "NO", .kind = .boolean },
    .{ .key = "OpenTransientOnOwnerWorkspace", .default = "NO", .kind = .boolean },
    .{ .key = "WindowPlacement", .default = "auto", .kind = .enumeration, .names = &placements },
    .{ .key = "IgnoreFocusClick", .default = "NO", .kind = .boolean },
    .{ .key = "UseSaveUnders", .default = "NO", .kind = .boolean },
    .{ .key = "OpaqueMove", .default = "YES", .kind = .boolean },
    .{ .key = "OpaqueResize", .default = "YES", .kind = .boolean },
    .{ .key = "OpaqueMoveResizeKeyboard", .default = "NO", .kind = .boolean },
    .{ .key = "DisableAnimations", .default = "NO", .kind = .boolean },
    .{ .key = "DontLinkWorkspaces", .default = "YES", .kind = .boolean },
    .{ .key = "WindowSnapping", .default = "YES", .kind = .boolean },
    .{ .key = "SnapEdgeDetect", .default = "1", .kind = .int },
    .{ .key = "SnapCornerDetect", .default = "10", .kind = .int },
    .{ .key = "SnapToTopMaximizesFullscreen", .default = "YES", .kind = .boolean },
    .{ .key = "DragMaximizedWindow", .default = "RestoreGeometry", .kind = .enumeration, .names = &drag_maximized_window },
    .{ .key = "MoveHalfMaximizedWindowsBetweenScreens", .default = "NO", .kind = .boolean },
    .{ .key = "AlternativeHalfMaximized", .default = "NO", .kind = .boolean },
    .{ .key = "PointerWithHalfMaxWindows", .default = "NO", .kind = .boolean },
    .{ .key = "HighlightActiveApp", .default = "YES", .kind = .boolean },
    .{ .key = "AutoArrangeIcons", .default = "NO", .kind = .boolean },
    .{ .key = "NoWindowOverDock", .default = "NO", .kind = .boolean },
    .{ .key = "NoWindowOverIcons", .default = "NO", .kind = .boolean },
    .{ .key = "WindowPlaceOrigin", .default = "(64, 0)", .kind = .coord },
    .{ .key = "ResizeDisplay", .default = "center", .kind = .enumeration, .names = &geom_displays },
    .{ .key = "MoveDisplay", .default = "floating", .kind = .enumeration, .names = &geom_displays },
    .{ .key = "DontConfirmKill", .default = "NO", .kind = .boolean },
    .{ .key = "WindowTitleBalloons", .default = "YES", .kind = .boolean },
    .{ .key = "MiniwindowTitleBalloons", .default = "NO", .kind = .boolean },
    .{ .key = "MiniwindowPreviewBalloons", .default = "NO", .kind = .boolean },
    .{ .key = "AppIconBalloons", .default = "NO", .kind = .boolean },
    .{ .key = "HelpBalloons", .default = "NO", .kind = .boolean },
    .{ .key = "EdgeResistance", .default = "30", .kind = .int, .limits = .{ 0, 1000 } },
    .{ .key = "ResizeIncrement", .default = "0", .kind = .int },
    .{ .key = "ResizeEdgeWidth", .default = "8", .kind = .int, .limits = .{ 0, 64 } },
    .{ .key = "ResizeSnapDistance", .default = "10", .kind = .int, .limits = .{ 0, 100 } },
    .{ .key = "Attraction", .default = "NO", .kind = .boolean },
    .{ .key = "DisableBlinking", .default = "NO", .kind = .boolean },
    .{ .key = "SingleClickLaunch", .default = "NO", .kind = .boolean },
    .{ .key = "StrictWindozeCycle", .default = "YES", .kind = .boolean },
    .{ .key = "SwitchPanelOnlyOpen", .default = "NO", .kind = .boolean },
    .{ .key = "MiniPreviewSize", .default = "128", .kind = .int },
    .{ .key = "IgnoreGtkHints", .default = "NO", .kind = .boolean },
    .{ .key = "KeepDockOnPrimaryHead", .default = "NO", .kind = .boolean },
    .{ .key = "HotCorners", .default = "NO", .kind = .boolean },
    .{ .key = "HotCornerDelay", .default = "250", .kind = .int },
    .{ .key = "HotCornerEdge", .default = "2", .kind = .int, .limits = .{ 0, 1000 } },
    .{ .key = "HotCornerActions", .default = "(\"None\", \"None\", \"None\", \"None\")", .kind = .proplist },
    .{ .key = "MenuStyle", .default = "flat", .kind = .enumeration, .names = &menu_styles },
    .{ .key = "WidgetColor", .default = "(solid, gray)", .kind = .texture },
    .{ .key = "WorkspaceSpecificBack", .default = "()", .kind = .ws_specific_back },
    .{ .key = "WorkspaceBack", .default = "(solid, \"rgb:50/50/75\")", .kind = .ws_back },
    .{ .key = "SmoothWorkspaceBack", .default = "NO", .kind = .boolean },
    .{ .key = "IconBack", .default = "(dgradient, \"rgb:a6/a6/b6\", \"rgb:51/55/61\")", .kind = .texture },
    .{ .key = "TitleJustify", .default = "center", .kind = .enumeration, .names = &justifications },
    .{ .key = "WindowTitleFont", .default = "\"Sans:bold:pixelsize=12\"", .kind = .font },
    .{ .key = "WindowTitleExtendSpace", .default = "0", .kind = .int },
    .{ .key = "WindowTitleMinHeight", .default = "0", .kind = .int },
    .{ .key = "WindowTitleMaxHeight", .default = "2147483647", .kind = .int },
    .{ .key = "MenuTitleExtendSpace", .default = "0", .kind = .int },
    .{ .key = "MenuTitleMinHeight", .default = "0", .kind = .int },
    .{ .key = "MenuTitleMaxHeight", .default = "2147483647", .kind = .int },
    .{ .key = "MenuTextExtendSpace", .default = "0", .kind = .int },
    .{ .key = "MenuTitleFont", .default = "\"Sans:bold:pixelsize=12\"", .kind = .font },
    .{ .key = "MenuTextFont", .default = "\"Sans:pixelsize=12\"", .kind = .font },
    .{ .key = "IconTitleFont", .default = "\"Sans:pixelsize=9\"", .kind = .font },
    .{ .key = "ClipTitleFont", .default = "\"Sans:bold:pixelsize=10\"", .kind = .font },
    .{ .key = "ShowClipTitle", .default = "YES", .kind = .boolean },
    .{ .key = "LargeDisplayFont", .default = "\"Sans:pixelsize=24\"", .kind = .font },
    .{ .key = "HighlightColor", .default = "\"rgb:b4/b4/b4\"", .kind = .color },
    .{ .key = "HighlightTextColor", .default = "black", .kind = .color },
    .{ .key = "ClipTitleColor", .default = "black", .kind = .color },
    .{ .key = "CClipTitleColor", .default = "\"rgb:61/61/61\"", .kind = .color },
    .{ .key = "FTitleColor", .default = "white", .kind = .color },
    .{ .key = "PTitleColor", .default = "white", .kind = .color },
    .{ .key = "UTitleColor", .default = "black", .kind = .color },
    .{ .key = "FTitleBack", .default = "(solid, black)", .kind = .texture },
    .{ .key = "PTitleBack", .default = "(solid, gray40)", .kind = .texture },
    .{ .key = "UTitleBack", .default = "(solid, \"rgb:aa/aa/aa\")", .kind = .texture },
    .{ .key = "ResizebarBack", .default = "(solid, \"rgb:aa/aa/aa\")", .kind = .texture },
    .{ .key = "MenuTitleColor", .default = "white", .kind = .color },
    .{ .key = "MenuTextColor", .default = "black", .kind = .color },
    .{ .key = "MenuDisabledColor", .default = "gray50", .kind = .color },
    .{ .key = "MenuTitleBack", .default = "(solid, black)", .kind = .texture },
    .{ .key = "MenuTextBack", .default = "(vgradient, \"rgb:ee/ee/ee\", \"rgb:dc/dc/dc\")", .kind = .texture },
    .{ .key = "IconTitleColor", .default = "white", .kind = .color },
    .{ .key = "IconTitleBack", .default = "black", .kind = .color },
    .{ .key = "SwitchPanelImages", .default = "(swtile.png, swback.png, 30, 40)", .kind = .proplist },
    .{ .key = "ModifierKeyLabels", .default = "(\"Shift+\", \"Control+\", \"Mod1+\", \"Mod2+\", \"Mod3+\", \"Mod4+\", \"Mod5+\")", .kind = .proplist },
    .{ .key = "FrameBorderWidth", .default = "1", .kind = .int },
    .{ .key = "FrameBorderColor", .default = "black", .kind = .color },
    .{ .key = "FrameFocusedBorderColor", .default = "black", .kind = .color },
    .{ .key = "FrameSelectedBorderColor", .default = "white", .kind = .color },
    .{ .key = "WorkspaceMapBack", .default = "(solid, black)", .kind = .texture },
    .{ .key = "RootMenuKey", .default = "F12", .kind = .keybind },
    .{ .key = "WindowListKey", .default = "F11", .kind = .keybind },
    .{ .key = "WindowMenuKey", .default = "Control+Escape", .kind = .keybind },
    .{ .key = "DockRaiseLowerKey", .default = "None", .kind = .keybind },
    .{ .key = "ClipRaiseLowerKey", .default = "None", .kind = .keybind },
    .{ .key = "MiniaturizeKey", .default = "Mod1+M", .kind = .keybind },
    .{ .key = "MinimizeAllKey", .default = "None", .kind = .keybind },
    .{ .key = "HideKey", .default = "Mod1+H", .kind = .keybind },
    .{ .key = "HideOthersKey", .default = "None", .kind = .keybind },
    .{ .key = "MoveResizeKey", .default = "None", .kind = .keybind },
    .{ .key = "CloseKey", .default = "None", .kind = .keybind },
    .{ .key = "MaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "VMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "HMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "LHMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "RHMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "THMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "BHMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "TLCMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "TRCMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "BLCMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "BRCMaximizeKey", .default = "None", .kind = .keybind },
    .{ .key = "MaximusKey", .default = "None", .kind = .keybind },
    .{ .key = "CenterKey", .default = "None", .kind = .keybind },
    .{ .key = "KeepOnTopKey", .default = "None", .kind = .keybind },
    .{ .key = "KeepAtBottomKey", .default = "None", .kind = .keybind },
    .{ .key = "OmnipresentKey", .default = "None", .kind = .keybind },
    .{ .key = "RaiseKey", .default = "Mod1+Up", .kind = .keybind },
    .{ .key = "LowerKey", .default = "Mod1+Down", .kind = .keybind },
    .{ .key = "RaiseLowerKey", .default = "None", .kind = .keybind },
    .{ .key = "ShadeKey", .default = "None", .kind = .keybind },
    .{ .key = "SelectKey", .default = "None", .kind = .keybind },
    .{ .key = "WorkspaceMapKey", .default = "None", .kind = .keybind },
    .{ .key = "FocusNextKey", .default = "Mod1+Tab", .kind = .keybind },
    .{ .key = "FocusPrevKey", .default = "Mod1+Shift+Tab", .kind = .keybind },
    .{ .key = "GroupNextKey", .default = "None", .kind = .keybind },
    .{ .key = "GroupPrevKey", .default = "None", .kind = .keybind },
    .{ .key = "NextWorkspaceKey", .default = "Mod1+Control+Right", .kind = .keybind },
    .{ .key = "PrevWorkspaceKey", .default = "Mod1+Control+Left", .kind = .keybind },
    .{ .key = "LastWorkspaceKey", .default = "None", .kind = .keybind },
    .{ .key = "NextWorkspaceLayerKey", .default = "None", .kind = .keybind },
    .{ .key = "PrevWorkspaceLayerKey", .default = "None", .kind = .keybind },
    .{ .key = "Workspace1Key", .default = "Mod1+1", .kind = .keybind },
    .{ .key = "Workspace2Key", .default = "Mod1+2", .kind = .keybind },
    .{ .key = "Workspace3Key", .default = "Mod1+3", .kind = .keybind },
    .{ .key = "Workspace4Key", .default = "Mod1+4", .kind = .keybind },
    .{ .key = "Workspace5Key", .default = "Mod1+5", .kind = .keybind },
    .{ .key = "Workspace6Key", .default = "Mod1+6", .kind = .keybind },
    .{ .key = "Workspace7Key", .default = "Mod1+7", .kind = .keybind },
    .{ .key = "Workspace8Key", .default = "Mod1+8", .kind = .keybind },
    .{ .key = "Workspace9Key", .default = "Mod1+9", .kind = .keybind },
    .{ .key = "Workspace10Key", .default = "Mod1+0", .kind = .keybind },
    .{ .key = "MoveToWorkspace1Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace2Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace3Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace4Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace5Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace6Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace7Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace8Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace9Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToWorkspace10Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveToNextWorkspaceKey", .default = "None", .kind = .keybind },
    .{ .key = "MoveToPrevWorkspaceKey", .default = "None", .kind = .keybind },
    .{ .key = "MoveToLastWorkspaceKey", .default = "None", .kind = .keybind },
    .{ .key = "MoveToNextWorkspaceLayerKey", .default = "None", .kind = .keybind },
    .{ .key = "MoveToPrevWorkspaceLayerKey", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut1Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut2Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut3Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut4Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut5Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut6Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut7Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut8Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut9Key", .default = "None", .kind = .keybind },
    .{ .key = "WindowShortcut10Key", .default = "None", .kind = .keybind },
    .{ .key = "MoveTo12to6Head", .default = "None", .kind = .keybind },
    .{ .key = "MoveTo6to12Head", .default = "None", .kind = .keybind },
    .{ .key = "WindowRelaunchKey", .default = "None", .kind = .keybind },
    .{ .key = "ScreenSwitchKey", .default = "None", .kind = .keybind },
    .{ .key = "RunKey", .default = "None", .kind = .keybind },
    .{ .key = "ExitKey", .default = "None", .kind = .keybind },
    .{ .key = "ScreenCaptureKey", .default = "None", .kind = .keybind },
    .{ .key = "WindowCaptureKey", .default = "None", .kind = .keybind },
    .{ .key = "PartialCaptureKey", .default = "None", .kind = .keybind },
    // WayStep's own: the overview of the windows, which Apple's keyboards
    // open with their window overview key (F3, XF86LaunchA), and tiling the
    // windows in a grid.
    .{ .key = "OverviewKey", .default = "XF86LaunchA", .kind = .keybind },
    .{ .key = "TileWindowsKey", .default = "None", .kind = .keybind },
    .{ .key = "NormalCursor", .default = "(builtin, left_ptr)", .kind = .cursor },
    .{ .key = "ArrowCursor", .default = "(builtin, top_left_arrow)", .kind = .cursor },
    .{ .key = "MoveCursor", .default = "(builtin, fleur)", .kind = .cursor },
    .{ .key = "ResizeCursor", .default = "(builtin, sizing)", .kind = .cursor },
    .{ .key = "TopLeftResizeCursor", .default = "(builtin, top_left_corner)", .kind = .cursor },
    .{ .key = "TopRightResizeCursor", .default = "(builtin, top_right_corner)", .kind = .cursor },
    .{ .key = "BottomLeftResizeCursor", .default = "(builtin, bottom_left_corner)", .kind = .cursor },
    .{ .key = "BottomRightResizeCursor", .default = "(builtin, bottom_right_corner)", .kind = .cursor },
    .{ .key = "VerticalResizeCursor", .default = "(builtin, sb_v_double_arrow)", .kind = .cursor },
    .{ .key = "HorizontalResizeCursor", .default = "(builtin, sb_h_double_arrow)", .kind = .cursor },
    .{ .key = "WaitCursor", .default = "(builtin, watch)", .kind = .cursor },
    .{ .key = "QuestionCursor", .default = "(builtin, question_arrow)", .kind = .cursor },
    .{ .key = "TextCursor", .default = "(builtin, xterm)", .kind = .cursor },
    .{ .key = "SelectCursor", .default = "(builtin, cross)", .kind = .cursor },
    .{ .key = "CaptureCursor", .default = "(builtin, crosshair)", .kind = .cursor },
    .{ .key = "DialogHistoryLines", .default = "500", .kind = .int },
    .{ .key = "CycleActiveHeadOnly", .default = "NO", .kind = .boolean },
    .{ .key = "CycleIgnoreMinimized", .default = "NO", .kind = .boolean },
    .{ .key = "DbClickFullScreen", .default = "NO", .kind = .boolean },
    .{ .key = "CloseRootMenuByLeftOrRightMouseClick", .default = "NO", .kind = .boolean },
    // WayStep's own: what the system bell does.
    .{ .key = "BellMode", .default = "Visual", .kind = .enumeration, .names = &bell_modes },
    // WayStep's own: each output's scale by name ("Auto" or a number), and
    // the pointer's xcursor theme and size ("" and 0 leave them to the
    // environment).
    .{ .key = "OutputScales", .default = "{}", .kind = .proplist },
    // WayStep's own: each display's mode, position, scale and whether it
    // is used, by make|model|serial or output name (wm/outputlayout.zig).
    .{ .key = "OutputLayout", .default = "{}", .kind = .proplist },
    .{ .key = "CursorTheme", .default = "\"\"", .kind = .proplist },
    .{ .key = "CursorSize", .default = "0", .kind = .int },
    // WayStep's own: framed windows cast a drop shadow.
    .{ .key = "WindowShadows", .default = "YES", .kind = .boolean },
    // WayStep's own: how round frames' outer corners are, in pixels; 0
    // keeps them square.
    .{ .key = "FrameCornerRadius", .default = "6", .kind = .int },
    // WayStep's own: keyboards, mice and touchpads (input.zig). An empty
    // layout list, model or option list leaves it to XKB_DEFAULT_* and
    // xkbcommon's defaults.
    .{ .key = "KeyboardLayouts", .default = "()", .kind = .proplist },
    .{ .key = "KeyboardModel", .default = "\"\"", .kind = .proplist },
    .{ .key = "KeyboardOptions", .default = "()", .kind = .proplist },
    .{ .key = "KeyRepeat", .default = "YES", .kind = .boolean },
    .{ .key = "KeyRepeatDelay", .default = "600", .kind = .int },
    .{ .key = "KeyRepeatRate", .default = "25", .kind = .int },
    .{ .key = "LeftHanded", .default = "NO", .kind = .boolean },
    .{ .key = "MouseSpeed", .default = "0", .kind = .int },
    .{ .key = "MouseAcceleration", .default = "Adaptive", .kind = .enumeration, .names = &accel_profiles },
    .{ .key = "MouseNaturalScroll", .default = "NO", .kind = .boolean },
    .{ .key = "MouseMiddleEmulation", .default = "NO", .kind = .boolean },
    .{ .key = "Touchpad", .default = "Enabled", .kind = .enumeration, .names = &touchpad_modes },
    .{ .key = "TouchpadSpeed", .default = "0", .kind = .int },
    .{ .key = "TouchpadTapToClick", .default = "YES", .kind = .boolean },
    .{ .key = "TouchpadTapAndDrag", .default = "YES", .kind = .boolean },
    .{ .key = "TouchpadDragLock", .default = "NO", .kind = .boolean },
    .{ .key = "TouchpadNaturalScroll", .default = "YES", .kind = .boolean },
    .{ .key = "TouchpadScrollMethod", .default = "TwoFinger", .kind = .enumeration, .names = &scroll_methods },
    .{ .key = "TouchpadClickMethod", .default = "Default", .kind = .enumeration, .names = &click_methods },
    .{ .key = "TouchpadDisableWhileTyping", .default = "YES", .kind = .boolean },
    .{ .key = "NumLock", .default = "Unchanged", .kind = .enumeration, .names = &num_lock_modes },
    .{ .key = "MouseScrollSpeed", .default = "100", .kind = .int },
    .{ .key = "TouchpadScrollSpeed", .default = "100", .kind = .int },
    .{ .key = "TouchpadAcceleration", .default = "Adaptive", .kind = .enumeration, .names = &accel_profiles },
    .{ .key = "TouchpadMiddleEmulation", .default = "NO", .kind = .boolean },
    .{ .key = "TouchpadTapButtons", .default = "LRM", .kind = .enumeration, .names = &tap_button_maps },
    // WayStep's own: what a four-finger swipe each way does (pointer.zig).
    // Fingers moving left bring the workspace on the right, as macOS's
    // swipes between Spaces do.
    .{ .key = "SwipeUpAction", .default = "Overview", .kind = .enumeration, .names = &swipe_actions },
    .{ .key = "SwipeDownAction", .default = "TileWindows", .kind = .enumeration, .names = &swipe_actions },
    .{ .key = "SwipeLeftAction", .default = "NextWorkspace", .kind = .enumeration, .names = &swipe_actions },
    .{ .key = "SwipeRightAction", .default = "PreviousWorkspace", .kind = .enumeration, .names = &swipe_actions },
    // WayStep's own: the notification server and its popups (notify.zig).
    .{ .key = "Notifications", .default = "YES", .kind = .boolean },
    .{ .key = "NotificationPosition", .default = "TopRight", .kind = .enumeration, .names = &notification_positions },
    .{ .key = "NotificationTimeout", .default = "5", .kind = .int },
    .{ .key = "NotificationDoNotDisturb", .default = "NO", .kind = .boolean },
    // WayStep's own: blanking and locking the screen (idle.zig). Delays
    // are in seconds; a blank delay of 0 never blanks.
    .{ .key = "ScreenBlankDelay", .default = "300", .kind = .int },
    .{ .key = "ScreenDim", .default = "YES", .kind = .boolean },
    .{ .key = "ScreenLock", .default = "YES", .kind = .boolean },
    .{ .key = "ScreenLockDelay", .default = "0", .kind = .int },
    .{ .key = "LockOnSuspend", .default = "YES", .kind = .boolean },
    .{ .key = "LockCommand", .default = "\"waystep-lock -f\"", .kind = .proplist },
    // WayStep's own: suspending after idleness, and the power button and
    // the laptop's lid, which WayStep takes from logind (idle.zig). Delays
    // are in seconds; 0 never suspends.
    .{ .key = "SuspendOnBatteryDelay", .default = "900", .kind = .int },
    .{ .key = "SuspendOnACDelay", .default = "0", .kind = .int },
    .{ .key = "PowerButtonAction", .default = "Suspend", .kind = .enumeration, .names = &power_actions },
    .{ .key = "LidCloseAction", .default = "Suspend", .kind = .enumeration, .names = &power_actions },
    // WayStep's own: warnings as the battery runs down, in percent, the
    // action at the critical level, and Power Saver while it is low
    // (idle.zig).
    .{ .key = "LowBatteryLevel", .default = "10", .kind = .int },
    .{ .key = "CriticalBatteryLevel", .default = "5", .kind = .int },
    .{ .key = "CriticalBatteryAction", .default = "Suspend", .kind = .enumeration, .names = &power_actions },
    .{ .key = "PowerSaverOnLowBattery", .default = "YES", .kind = .boolean },
    // WayStep's own: the keyboard's backlight (kbdlight.zig): its level in
    // percent, whether the light sensor turns it on only in low light,
    // and the seconds without input before it turns off (0 never).
    .{ .key = "KeyboardBacklight", .default = "50", .kind = .int },
    .{ .key = "KeyboardBacklightAuto", .default = "YES", .kind = .boolean },
    .{ .key = "KeyboardBacklightIdleDelay", .default = "30", .kind = .int },
};

// Enumeration names and values (WindowMaker.h). Aliases are accepted but
// left out of warnings.

const focus_modes = [_]EnumName{
    .{ .name = "Manual", .value = 0 },
    .{ .name = "ClickToFocus", .value = 0, .alias = true },
    .{ .name = "Sloppy", .value = 2 },
    .{ .name = "SemiAuto", .value = 2, .alias = true },
    .{ .name = "Auto", .value = 2, .alias = true },
};
const titlebar_modes = [_]EnumName{
    .{ .name = "new", .value = 0 },
    .{ .name = "old", .value = 1 },
    .{ .name = "next", .value = 2 },
};
const colormap_modes = [_]EnumName{
    .{ .name = "Manual", .value = 0 },
    .{ .name = "ClickToFocus", .value = 0, .alias = true },
    .{ .name = "Auto", .value = 1 },
    .{ .name = "FocusFollowMouse", .value = 1, .alias = true },
};
const bell_modes = [_]EnumName{
    .{ .name = "Visual", .value = 0 },
    .{ .name = "Sound", .value = 1 },
    .{ .name = "None", .value = 2 },
};
// input.zig's enumerations.
const accel_profiles = [_]EnumName{
    .{ .name = "Adaptive", .value = 0 },
    .{ .name = "Flat", .value = 1 },
};
const touchpad_modes = [_]EnumName{
    .{ .name = "Enabled", .value = 0 },
    .{ .name = "Disabled", .value = 1 },
    .{ .name = "DisabledWithMouse", .value = 2 },
};
const swipe_actions = [_]EnumName{
    .{ .name = "None", .value = 0 },
    .{ .name = "Overview", .value = 1 },
    .{ .name = "TileWindows", .value = 2 },
    .{ .name = "NextWorkspace", .value = 3 },
    .{ .name = "PreviousWorkspace", .value = 4 },
};
const scroll_methods = [_]EnumName{
    .{ .name = "TwoFinger", .value = 0 },
    .{ .name = "Edge", .value = 1 },
    .{ .name = "None", .value = 2 },
};
// idle.zig's power button and lid actions.
const power_actions = [_]EnumName{
    .{ .name = "Suspend", .value = 0 },
    .{ .name = "Hibernate", .value = 1 },
    .{ .name = "PowerOff", .value = 2 },
    .{ .name = "Lock", .value = 3 },
    .{ .name = "Nothing", .value = 4 },
};
const notification_positions = [_]EnumName{
    .{ .name = "TopRight", .value = 0 },
    .{ .name = "TopLeft", .value = 1 },
    .{ .name = "BottomRight", .value = 2 },
    .{ .name = "BottomLeft", .value = 3 },
    .{ .name = "Top", .value = 4 },
};
const num_lock_modes = [_]EnumName{
    .{ .name = "Unchanged", .value = 0 },
    .{ .name = "On", .value = 1 },
    .{ .name = "Off", .value = 2 },
};
// One, two and three finger taps: left, right, middle or left, middle,
// right.
const tap_button_maps = [_]EnumName{
    .{ .name = "LRM", .value = 0 },
    .{ .name = "LMR", .value = 1 },
};
const click_methods = [_]EnumName{
    .{ .name = "Default", .value = 0 },
    .{ .name = "Fingers", .value = 1 },
    .{ .name = "Areas", .value = 2 },
};
const placements = [_]EnumName{
    .{ .name = "Auto", .value = 4 },
    .{ .name = "Smart", .value = 2 },
    .{ .name = "Cascade", .value = 1 },
    .{ .name = "Random", .value = 3 },
    .{ .name = "Manual", .value = 0 },
    .{ .name = "Center", .value = 5 },
};
const geom_displays = [_]EnumName{
    .{ .name = "None", .value = 4 },
    .{ .name = "Center", .value = 1 },
    .{ .name = "Corner", .value = 2 },
    .{ .name = "Floating", .value = 3 },
    .{ .name = "Line", .value = 0 },
};
const speeds = [_]EnumName{
    .{ .name = "UltraFast", .value = 0 },
    .{ .name = "Fast", .value = 1 },
    .{ .name = "Medium", .value = 2 },
    .{ .name = "Slow", .value = 3 },
    .{ .name = "UltraSlow", .value = 4 },
};
const mouse_button_actions = [_]EnumName{
    .{ .name = "None", .value = 0 },
    .{ .name = "SelectWindows", .value = 1 },
    .{ .name = "OpenApplicationsMenu", .value = 2 },
    .{ .name = "OpenWindowListMenu", .value = 3 },
    .{ .name = "MoveToPrevWorkspace", .value = 5 },
    .{ .name = "MoveToNextWorkspace", .value = 6 },
    .{ .name = "MoveToPrevWindow", .value = 8 },
    .{ .name = "MoveToNextWindow", .value = 9 },
};
const mouse_wheel_actions = [_]EnumName{
    .{ .name = "None", .value = 0 },
    .{ .name = "SwitchWorkspaces", .value = 4 },
    .{ .name = "SwitchWindows", .value = 7 },
};
const iconification_styles = [_]EnumName{
    .{ .name = "Zoom", .value = 0 },
    .{ .name = "Twist", .value = 1 },
    .{ .name = "Flip", .value = 2 },
    .{ .name = "None", .value = 3 },
    .{ .name = "random", .value = 4 },
    .{ .name = "Genie", .value = 5 },
};
const justifications = [_]EnumName{
    .{ .name = "Left", .value = 1 },
    .{ .name = "Center", .value = 0 },
    .{ .name = "Right", .value = 2 },
};
const icon_positions = [_]EnumName{
    .{ .name = "blv", .value = 1 },
    .{ .name = "blh", .value = 0 },
    .{ .name = "brv", .value = 5 },
    .{ .name = "brh", .value = 4 },
    .{ .name = "tlv", .value = 3 },
    .{ .name = "tlh", .value = 2 },
    .{ .name = "trv", .value = 7 },
    .{ .name = "trh", .value = 6 },
};
const menu_styles = [_]EnumName{
    .{ .name = "normal", .value = 0 },
    .{ .name = "singletexture", .value = 1 },
    .{ .name = "flat", .value = 2 },
};
const display_positions = [_]EnumName{
    .{ .name = "none", .value = 0 },
    .{ .name = "center", .value = 1 },
    .{ .name = "top", .value = 2 },
    .{ .name = "bottom", .value = 3 },
    .{ .name = "topleft", .value = 4 },
    .{ .name = "topright", .value = 5 },
    .{ .name = "bottomleft", .value = 6 },
    .{ .name = "bottomright", .value = 7 },
};
const workspace_border = [_]EnumName{
    .{ .name = "None", .value = 0 },
    .{ .name = "LeftRight", .value = 1 },
    .{ .name = "TopBottom", .value = 2 },
    .{ .name = "AllDirections", .value = 3 },
};
const drag_maximized_window = [_]EnumName{
    .{ .name = "Move", .value = 0 },
    .{ .name = "RestoreGeometry", .value = 1 },
    .{ .name = "Unmaximize", .value = 2 },
    .{ .name = "NoMove", .value = 3 },
};

// Typed views of the enumeration values, for `Defaults.enumeration`.

pub const FocusMode = enum(u8) { click = 0, sloppy = 2, _ };
pub const TitlebarStyle = enum(u8) { new = 0, old = 1, next = 2, _ };
pub const ColormapMode = enum(u8) { click = 0, pointer = 1, _ };
pub const Placement = enum(u8) { manual = 0, cascade = 1, smart = 2, random = 3, auto = 4, center = 5, _ };
pub const GeometryDisplay = enum(u8) { line = 0, center = 1, corner = 2, floating = 3, none = 4, _ };
pub const Speed = enum(u8) { ultra_fast = 0, fast = 1, medium = 2, slow = 3, ultra_slow = 4, _ };
pub const MouseAction = enum(u8) {
    none = 0,
    select_windows = 1,
    open_applications_menu = 2,
    open_window_list_menu = 3,
    switch_workspaces = 4,
    move_to_prev_workspace = 5,
    move_to_next_workspace = 6,
    switch_windows = 7,
    move_to_prev_window = 8,
    move_to_next_window = 9,
    _,
};
pub const IconificationStyle = enum(u8) { zoom = 0, twist = 1, flip = 2, none = 3, random = 4, genie = 5, _ };
pub const Justification = enum(u8) { center = 0, left = 1, right = 2, _ };
/// IY_VERT, IY_TOP and IY_RIGHT; clear bits are horizontal, bottom, left.
pub const IconPosition = packed struct(u8) { vertical: bool, top: bool, right: bool, _: u5 = 0 };
pub const MenuStyle = enum(u8) { normal = 0, single_texture = 1, flat = 2, _ };
pub const DisplayPosition = enum(u8) {
    none = 0,
    center = 1,
    top = 2,
    bottom = 3,
    top_left = 4,
    top_right = 5,
    bottom_left = 6,
    bottom_right = 7,
    _,
};
pub const WorkspaceBorder = packed struct(u8) { left_right: bool, top_bottom: bool, _: u6 = 0 };
pub const DragMaximized = enum(u8) { move = 0, restore_geometry = 1, unmaximize = 2, no_move = 3, _ };
pub const BellMode = enum(u8) { visual = 0, sound = 1, none = 2, _ };
pub const PowerAction = enum(u8) { @"suspend" = 0, hibernate = 1, power_off = 2, lock = 3, nothing = 4, _ };
pub const SwipeAction = enum(u8) { none = 0, overview = 1, tile_windows = 2, next_workspace = 3, previous_workspace = 4, _ };

// Loading and converting.

/// Install locations of a default `./configure` (PKGDATADIR, PIXMAPDIR).
pub const default_pkgdatadir = "/usr/local/share/waystep";
pub const default_pixmapdir = "/usr/local/share/pixmaps";

pub const ImageUse = enum { texture, cursor_bitmap };

/// Dock and Clip flags the Disable* options and ClipMergedInDock add to
/// (wPreferences.flags).
pub const Flags = struct {
    nodock: bool = false,
    noclip: bool = false,
    nodrawer: bool = false,
    clip_merged_in_dock: bool = false,
    wrap_appicons_in_dock: bool = false,
};

pub const Options = struct {
    modifiers: ModifierMap = .xwayland,
    /// WindowPlaceOrigin is limited to a third of the screen.
    screen_width: i32,
    screen_height: i32,
    pkgdatadir: []const u8 = default_pkgdatadir,
    pixmapdir: []const u8 = default_pixmapdir,
    /// FindImage on the ':'-separated `pixmap_path` and loading the file
    /// (RLoadImage for textures, XReadBitmapFile for cursors). A texture
    /// or cursor whose image fails falls back to its default. Null
    /// accepts every file.
    image_found: ?*const fn (ctx: ?*anyopaque, use: ImageUse, pixmap_path: []const u8, file: []const u8) bool = null,
    /// XKeysymToKeycode != 0: a key binding the keymap cannot type is
    /// rejected. Null accepts every keysym.
    keysym_mapped: ?*const fn (ctx: ?*anyopaque, keysym: u32) bool = null,
    ctx: ?*anyopaque = null,
    warn: *const fn (message: []const u8) void = logWarning,
    /// Flags from the command line (--no-dock, --no-clip).
    flags: Flags = .{},
};

pub fn logWarning(message: []const u8) void {
    std.log.scoped(.defaults).warn("{s}", .{message});
}

/// Options whose value was converted by the last `read`.
pub const Changes = std.StaticBitSet(options.len);

pub fn changed(changes: Changes, comptime key: []const u8) bool {
    const loc = comptime locate(key);
    if (loc.static) @compileError(key ++ " is read only at startup");
    return changes.isSet(loc.index);
}

const Location = struct { static: bool, index: usize, kind: Kind };

fn locate(comptime key: []const u8) Location {
    @setEvalBranchQuota(200_000);
    for (static_options, 0..) |o, i| {
        if (std.mem.eql(u8, o.key, key)) return .{ .static = true, .index = i, .kind = o.kind };
    }
    for (options, 0..) |o, i| {
        if (std.mem.eql(u8, o.key, key)) return .{ .static = false, .index = i, .kind = o.kind };
    }
    @compileError("unknown option " ++ key);
}

pub const Defaults = struct {
    gpa: Allocator,
    opts: Options,
    /// The parsed default of each option (entry->plvalue).
    static_defaults: [static_options.len]*PropList,
    defaults: [options.len]*PropList,
    static_values: [static_options.len]Value,
    values: [options.len]Value,
    /// The merged domain the values came from, with every missing option
    /// filled in with its default, as Window Maker keeps it.
    dictionary: ?*PropList = null,
    flags: Flags,
    /// HotCornerActions without the "None" entries.
    hot_corner_actions: [4]?[]u8 = @splat(null),
    modifier_labels: [7]?[]u8 = @splat(null),

    /// initDefaults: parses every default and makes property lists
    /// case-insensitive for good, as Window Maker does.
    pub fn init(gpa: Allocator, opts: Options) !Defaults {
        proplist.setCaseSensitive(false);
        var d: Defaults = .{
            .gpa = gpa,
            .opts = opts,
            .static_defaults = undefined,
            .defaults = undefined,
            .static_values = undefined,
            .values = undefined,
            .flags = opts.flags,
        };
        for (static_options, 0..) |o, i| d.static_values[i] = .zero(o.kind);
        for (options, 0..) |o, i| d.values[i] = .zero(o.kind);
        var parsed: usize = 0;
        errdefer for (0..parsed) |i| {
            if (i < static_options.len) d.static_defaults[i].release() else d.defaults[i - static_options.len].release();
        };
        for (static_options, 0..) |o, i| {
            d.static_defaults[i] = try d.parseDefault(o.default);
            parsed += 1;
        }
        for (options, 0..) |o, i| {
            d.defaults[i] = try d.parseDefault(o.default);
            parsed += 1;
        }
        return d;
    }

    fn parseDefault(d: *Defaults, text: []const u8) !*PropList {
        const expanded = try substitutePlaceholders(d.gpa, text, &.{
            .{ "#pkgdatadir#", d.opts.pkgdatadir },
            .{ "#pixmapdir#", d.opts.pixmapdir },
        });
        defer d.gpa.free(expanded);
        return proplist.parse(d.gpa, expanded, null) catch |e| switch (e) {
            error.InvalidPropList => unreachable,
            else => |err| return err,
        };
    }

    pub fn deinit(d: *Defaults) void {
        for (&d.static_values) |v| v.deinit(d.gpa);
        for (&d.values) |v| v.deinit(d.gpa);
        for (d.static_defaults) |p| p.release();
        for (d.defaults) |p| p.release();
        for (d.hot_corner_actions ++ d.modifier_labels) |s| if (s) |ss| d.gpa.free(ss);
        if (d.dictionary) |p| p.release();
        d.* = undefined;
    }

    /// Loads the Settings domain (the user file merged over the global
    /// one) and converts every option, as Window Maker does at startup.
    pub fn load(gpa: Allocator, io: Io, opts: Options, global_path: ?[]const u8, user_path: []const u8) !Defaults {
        var d = try init(gpa, opts);
        errdefer d.deinit();
        const dict = try readDomain(gpa, io, global_path, user_path, true, opts.warn);
        defer if (dict) |p| p.release();
        try d.readStatic(dict);
        _ = try d.read(dict);
        return d;
    }

    /// wReadStaticDefaults
    pub fn readStatic(d: *Defaults, dict: ?*const PropList) !void {
        for (&static_options, 0..) |*o, i| {
            const pl = (if (dict) |p| p.getStr(o.key) else null) orelse d.static_defaults[i];
            if (try d.convert(o, pl, d.static_defaults[i])) |v| {
                d.static_values[i].deinit(d.gpa);
                d.static_values[i] = v;
                try d.update(o.key, v);
            }
        }
    }

    /// wReadDefaults: converts the options whose value differs from the
    /// current dictionary's. A missing option gets its default, which is
    /// also put into `new_dict`; an option removed since the last read
    /// keeps its value. `new_dict` becomes the current dictionary.
    pub fn read(d: *Defaults, new_dict: ?*PropList) !Changes {
        var changes: Changes = .empty;
        const old_dict = if (d.dictionary != new_dict) d.dictionary else null;
        for (&options, 0..) |*o, i| {
            var value = if (new_dict) |p| p.getStr(o.key) else null;
            const old = if (old_dict) |p| p.getStr(o.key) else null;
            if (value == null and old == null) {
                value = d.defaults[i];
                if (new_dict) |p| try p.putStr(o.key, d.defaults[i]);
            } else if (value == null) {
                continue;
            } else if (old != null and value.?.isEqual(old.?)) {
                continue;
            }
            if (try d.convert(o, value.?, d.defaults[i])) |v| {
                d.values[i].deinit(d.gpa);
                d.values[i] = v;
                try d.update(o.key, v);
                changes.set(i);
            }
        }
        if (new_dict != d.dictionary) {
            if (new_dict) |p| _ = p.retain();
            if (d.dictionary) |p| p.release();
            d.dictionary = new_dict;
        }
        return changes;
    }

    /// The Settings part of wDefaultsCheckDomains, for when the user
    /// file changed: re-reads both files and applies the result. Returns
    /// null, keeping everything, when the user file is missing or invalid.
    pub fn reloadFromFiles(d: *Defaults, io: Io, global_path: ?[]const u8, user_path: []const u8) !?Changes {
        var shared = if (global_path) |g| try readGlobalDomain(d.gpa, io, g, true, d.opts.warn) else null;
        defer if (shared) |p| p.release();
        var dict = try readDomainFile(d.gpa, io, user_path, d.opts.warn) orelse {
            warnf(d.opts.warn, "could not load domain {s} from user defaults database", .{"Settings"});
            return null;
        };
        defer dict.release();
        if (!dict.isDictionary()) {
            warnf(d.opts.warn, "Domain {s} ({s}) of defaults database is corrupted!", .{ "Settings", user_path });
            return null;
        }
        if (shared) |s| {
            try s.merge(dict, true);
            dict.release();
            dict = s;
            shared = null;
        }
        return try d.read(dict);
    }

    pub fn get(d: *const Defaults, comptime key: []const u8) Value {
        const loc = comptime locate(key);
        return if (loc.static) d.static_values[loc.index] else d.values[loc.index];
    }

    fn typed(d: *const Defaults, comptime key: []const u8, comptime kind: Kind) @FieldType(Value, @tagName(kind)) {
        if (comptime locate(key).kind != kind) @compileError(key ++ " is not of kind " ++ @tagName(kind));
        return @field(d.get(key), @tagName(kind));
    }

    pub fn boolean(d: *const Defaults, comptime key: []const u8) bool {
        return d.typed(key, .boolean);
    }
    pub fn int(d: *const Defaults, comptime key: []const u8) i32 {
        return d.typed(key, .int);
    }
    pub fn coord(d: *const Defaults, comptime key: []const u8) [2]i32 {
        return d.typed(key, .coord);
    }
    pub fn pathList(d: *const Defaults, comptime key: []const u8) []const u8 {
        return d.typed(key, .path_list);
    }
    pub fn texture(d: *const Defaults, comptime key: []const u8) ?Texture {
        return d.typed(key, .texture);
    }
    pub fn font(d: *const Defaults, comptime key: []const u8) []const u8 {
        return d.typed(key, .font);
    }
    pub fn color(d: *const Defaults, comptime key: []const u8) ?Color {
        return d.typed(key, .color);
    }
    pub fn keybind(d: *const Defaults, comptime key: []const u8) Shortcut {
        return d.typed(key, .keybind);
    }
    pub fn modMask(d: *const Defaults, comptime key: []const u8) u32 {
        return d.typed(key, .mod_mask);
    }
    pub fn cursor(d: *const Defaults, comptime key: []const u8) ?Cursor {
        return d.typed(key, .cursor);
    }

    /// An enumeration as one of the typed views above, such as
    /// `d.enumeration("FocusMode", FocusMode)`.
    pub fn enumeration(d: *const Defaults, comptime key: []const u8, comptime E: type) E {
        const v = d.typed(key, .enumeration);
        return if (@typeInfo(E) == .@"enum") @fromBackingInt(@intCast(v)) else @bitCast(v);
    }

    fn warn(d: *const Defaults, comptime fmt: []const u8, args: anytype) void {
        warnf(d.opts.warn, fmt, args);
    }

    /// The update functions' effects on state other than the value.
    fn update(d: *Defaults, key: []const u8, v: Value) !void {
        const eql = std.mem.eql;
        if (eql(u8, key, "DisableDock")) {
            d.flags.nodock = d.flags.nodock or v.boolean;
            d.flags.nodrawer = d.flags.nodrawer or d.flags.nodock;
        } else if (eql(u8, key, "DisableClip")) {
            d.flags.noclip = d.flags.noclip or v.boolean;
        } else if (eql(u8, key, "DisableDrawers")) {
            d.flags.nodrawer = d.flags.nodrawer or v.boolean;
        } else if (eql(u8, key, "ClipMergedInDock")) {
            d.flags.clip_merged_in_dock = v.boolean;
            d.flags.noclip = d.flags.noclip or v.boolean;
        } else if (eql(u8, key, "WrapAppiconsInDock")) {
            d.flags.wrap_appicons_in_dock = v.boolean;
        } else if (eql(u8, key, "DoubleClickTime")) {
            // setDoubleClick
            if (v.int <= 0) d.values[comptime locate("DoubleClickTime").index].int = 1;
        } else if (eql(u8, key, "HotCornerActions")) {
            try d.setStrings(key, v.proplist.?, &d.hot_corner_actions, true);
        } else if (eql(u8, key, "ModifierKeyLabels")) {
            try d.setStrings(key, v.proplist.?, &d.modifier_labels, false);
        }
    }

    /// setHotCornerActions and setModifierKeyLabels: an array of exactly
    /// `out.len` items replaces every entry, else nothing changes.
    fn setStrings(d: *Defaults, key: []const u8, array: *const PropList, out: []?[]u8, none_is_null: bool) !void {
        if (!array.isArray() or array.count() != out.len) {
            d.warn("Value for option \"{s}\" must be an array of {d} strings", .{ key, out.len });
            return;
        }
        for (out, 0..) |*slot, i| {
            if (slot.*) |s| d.gpa.free(s);
            slot.* = null;
            const s = array.at(i).?.getString() orelse {
                d.warn("Invalid argument for option \"{s}\" item {d}", .{ key, i });
                continue;
            };
            if (none_is_null and std.ascii.eqlIgnoreCase(s, "NONE")) continue;
            slot.* = try d.gpa.dupe(u8, s);
        }
    }

    /// The `get*` converter for the option's kind. Null when it fails.
    fn convert(d: *Defaults, o: *const Option, value: *PropList, default: *PropList) !?Value {
        return switch (o.kind) {
            .boolean => d.getBool(o, value, default),
            .int => d.getInt(o, value, default),
            .coord => d.getCoord(o, value, default),
            .path_list => try d.getPathList(o, value, default),
            .enumeration => d.getEnum(o, value),
            .texture => try d.getTexture(o, value, default),
            .ws_back => d.getWSBackground(o, value, default),
            .ws_specific_back => d.getWSSpecificBackground(o, value, default),
            .font => .{ .font = try d.gpa.dupe(u8, d.stringOrDefault(o, value, "Font")) },
            .color => d.getColor(o, value, default),
            .keybind => d.getKeybind(o, value),
            .mod_mask => d.getModMask(o, value),
            .proplist => .{ .proplist = value.retain() },
            .cursor => try d.getCursor(o, value, default),
        };
    }

    /// GET_STRING_OR_DEFAULT: a non-string falls back to the default's
    /// description text, quotes and all.
    fn stringOrDefault(d: *Defaults, o: *const Option, value: *const PropList, what: []const u8) []const u8 {
        if (value.getString()) |s| return s;
        d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, what });
        d.warn("using default \"{s}\" instead", .{o.default});
        return o.default;
    }

    fn useDefault(d: *Defaults, o: *const Option, changed_once: *bool) bool {
        if (changed_once.*) return false;
        changed_once.* = true;
        d.warn("using default \"{s}\" instead", .{o.default});
        return true;
    }

    fn getBool(d: *Defaults, o: *const Option, value: *const PropList, default: *const PropList) ?Value {
        const s = d.stringOrDefault(o, value, "Boolean");
        if (parseBool(s)) |b| return .{ .boolean = b };
        d.warn("can't convert \"{s}\" to boolean for key \"{s}\"", .{ s, o.key });
        const def = default.getString().?;
        d.warn("using default \"{s}\" instead", .{def});
        if (parseBool(def)) |b| return .{ .boolean = b };
        return null;
    }

    fn getInt(d: *Defaults, o: *const Option, value: *const PropList, default: *const PropList) ?Value {
        const s = d.stringOrDefault(o, value, "Integer");
        if (scanInt(s)) |n| {
            const l = o.limits orelse return .{ .int = n };
            const v = std.math.clamp(n, l[0], l[1]);
            if (v != n) d.warn("value {d} for key \"{s}\" is out of range; using {d}", .{ n, o.key, v });
            return .{ .int = v };
        }
        d.warn("can't convert \"{s}\" to integer for key \"{s}\"", .{ s, o.key });
        const def = default.getString().?;
        d.warn("using default \"{s}\" instead", .{def});
        if (scanInt(def)) |n| return .{ .int = n };
        return null;
    }

    fn getCoord(d: *Defaults, o: *const Option, value_in: *const PropList, default: *const PropList) ?Value {
        var value = value_in;
        var changed_once = false;
        while (true) {
            const problem: ?[]const u8 = blk: {
                if (!value.isArray()) {
                    d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, "Coordinate" });
                    break :blk "";
                }
                if (value.count() != 2) {
                    d.warn("Incorrect number of elements in array for key \"{s}\".", .{o.key});
                    break :blk "";
                }
                const sx = value.at(0).?.getString();
                const sy = value.at(1).?.getString();
                if (sx == null or sy == null) {
                    d.warn("Wrong value for key \"{s}\". Should be Coordinate.", .{o.key});
                    break :blk "";
                }
                const x = scanInt(sx.?);
                const y = if (x != null) scanInt(sy.?) else null;
                if (x == null or y == null) {
                    d.warn("can't convert array to integers for \"{s}\".", .{o.key});
                    break :blk "";
                }
                const w3 = @divTrunc(d.opts.screen_width, 3);
                const h3 = @divTrunc(d.opts.screen_height, 3);
                return .{ .coord = .{
                    if (x.? < 0) 0 else @min(x.?, w3),
                    if (y.? < 0) 0 else @min(y.?, h3),
                } };
            };
            _ = problem;
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
    }

    fn getPathList(d: *Defaults, o: *const Option, value_in: *const PropList, default: *const PropList) !?Value {
        var value = value_in;
        var changed_once = false;
        while (true) {
            if (!value.isArray()) {
                d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, "an array of paths" });
            } else if (value.count() >= 1) {
                break;
            }
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
        // The paths up to the first non-string, joined with ':'.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(d.gpa);
        for (value.items(), 0..) |item, i| {
            const s = item.getString() orelse break;
            if (i != 0) try out.append(d.gpa, ':');
            try out.appendSlice(d.gpa, s);
        }
        return .{ .path_list = try out.toOwnedSlice(d.gpa) };
    }

    /// getEnum through string2index. An unknown name fails (string2index
    /// retries the same name), keeping the previous value.
    fn getEnum(d: *Defaults, o: *const Option, value: *const PropList) ?Value {
        if (value.getString()) |s| {
            for (o.names) |n| {
                if (std.ascii.eqlIgnoreCase(n.name, s)) return .{ .enumeration = n.value };
            }
        }
        var buf: [80]u8 = undefined;
        var w: Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        for (o.names) |n| {
            if (n.alias) continue;
            if (w.end != 0) w.writeAll(", ") catch {};
            w.print("\"{s}\"", .{n.name}) catch {};
        }
        for (0..2) |_| {
            d.warn("wrong option value for key \"{s}\"; got \"{s}\", should be one of {s}.", .{
                o.key, value.getString() orelse "(unknown)", w.buffered(),
            });
        }
        return null;
    }

    fn getTexture(d: *Defaults, o: *const Option, value_in: *const PropList, default: *const PropList) !?Value {
        var value = value_in;
        var changed_once = false;
        while (true) {
            if (!value.isArray()) {
                d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, "Texture" });
                if (!d.useDefault(o, &changed_once)) return null;
                value = default;
                continue;
            }
            if (std.mem.eql(u8, o.key, "WidgetColor") and !changed_once) {
                const first = if (value.count() > 0) value.at(0).?.getString() else null;
                if (first == null or !std.ascii.eqlIgnoreCase(first.?, "solid")) {
                    d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, "Solid Texture" });
                    _ = d.useDefault(o, &changed_once);
                    value = default;
                    continue;
                }
            }
            if (try d.parseTexture(value)) |t| return .{ .texture = t };
            d.warn("Error in texture specification for key \"{s}\"", .{o.key});
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
    }

    fn colorAt(d: *Defaults, pl: *const PropList, index: usize) ?Color {
        const s = pl.at(index).?.getString() orelse return null;
        return parseColor(s) orelse {
            d.warn("\"{s}\" is not a valid color name", .{s});
            return null;
        };
    }

    fn rcolorAt(d: *Defaults, pl: *const PropList, index: usize) ?RColor {
        return (d.colorAt(pl, index) orelse return null).rgb8();
    }

    fn imageFound(d: *Defaults, use: ImageUse, file: []const u8) bool {
        const f = d.opts.image_found orelse return true;
        return f(d.opts.ctx, use, d.pathList("PixmapPath"), file);
    }

    /// parse_texture
    fn parseTexture(d: *Defaults, pl: *const PropList) !?Texture {
        const n = pl.count();
        if (n < 1) return null;
        const kind = pl.at(0).?.getString() orelse return null;
        const is = std.ascii.eqlIgnoreCase;
        if (is(kind, "solid")) {
            if (n != 2) return null;
            return .{ .solid = d.colorAt(pl, 1) orelse return null };
        } else if (is(kind, "dgradient") or is(kind, "vgradient") or is(kind, "hgradient")) {
            if (n != 3) {
                d.warn("bad number of arguments in gradient specification", .{});
                return null;
            }
            const from = d.rcolorAt(pl, 1) orelse return null;
            const to = d.rcolorAt(pl, 2) orelse return null;
            return .{ .gradient = .{ .direction = direction(kind[0]), .from = from, .to = to } };
        } else if (is(kind, "igradient")) {
            if (n != 7) {
                d.warn("bad number of arguments in gradient specification", .{});
                return null;
            }
            var t: @FieldType(Texture, "igradient") = undefined;
            for (0..2) |i| t.colors1[i] = d.rcolorAt(pl, 1 + i) orelse return null;
            t.thickness1 = atoi(pl.at(3).?.getString() orelse return null);
            for (0..2) |i| t.colors2[i] = d.rcolorAt(pl, 4 + i) orelse return null;
            t.thickness2 = atoi(pl.at(6).?.getString() orelse return null);
            return .{ .igradient = t };
        } else if (is(kind, "mhgradient") or is(kind, "mvgradient") or is(kind, "mdgradient")) {
            if (n < 3) {
                d.warn("too few arguments in multicolor gradient specification", .{});
                return null;
            }
            const colors = try d.gpa.alloc(RColor, n - 1);
            errdefer d.gpa.free(colors);
            for (colors, 1..) |*col, i| col.* = d.rcolorAt(pl, i) orelse {
                d.gpa.free(colors);
                return null;
            };
            return .{ .mgradient = .{ .direction = direction(kind[1]), .colors = colors } };
        } else if (is(kind, "spixmap") or is(kind, "cpixmap") or is(kind, "tpixmap")) {
            if (n != 3) return null;
            const col = d.colorAt(pl, 2) orelse return null;
            const file = pl.at(1).?.getString() orelse return null;
            if (!d.textureImage(file)) return null;
            const style: PixmapStyle = switch (std.ascii.toLower(kind[0])) {
                's' => .scale,
                'c' => .center,
                else => .tile,
            };
            return .{ .pixmap = .{ .style = style, .file = try d.gpa.dupe(u8, file), .color = col } };
        } else if (is(kind, "thgradient") or is(kind, "tvgradient") or is(kind, "tdgradient")) {
            if (n != 5) {
                d.warn("bad number of arguments in textured gradient specification", .{});
                return null;
            }
            const from = d.rcolorAt(pl, 3) orelse return null;
            const to = d.rcolorAt(pl, 4) orelse return null;
            // A non-string opacity leaves the last string read, the second
            // colour, to be converted in its place.
            const text = pl.at(2).?.getString() orelse pl.at(4).?.getString().?;
            var opacity = atoi(text);
            if (opacity < 0 or opacity > 255) {
                d.warn("bad opacity value for tgradient texture \"{s}\". Should be [0..255]", .{text});
                opacity = 128;
            }
            const file = pl.at(1).?.getString() orelse return null;
            if (!d.textureImage(file)) return null;
            return .{ .tgradient = .{
                .direction = direction(kind[1]),
                .file = try d.gpa.dupe(u8, file),
                .opacity = opacity,
                .from = from,
                .to = to,
            } };
        } else if (is(kind, "function")) {
            d.warn("function texture support has been removed", .{});
            return null;
        }
        d.warn("invalid texture type {s}", .{kind});
        return null;
    }

    fn textureImage(d: *Defaults, file: []const u8) bool {
        if (d.imageFound(.texture, file)) return true;
        d.warn("image file \"{s}\" used as texture could not be found.", .{file});
        return false;
    }

    fn getWSBackground(d: *Defaults, o: *const Option, value_in: *PropList, default: *PropList) ?Value {
        var value = value_in;
        var changed_once = false;
        while (true) {
            if (!value.isArray()) {
                d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ "WorkspaceBack", "Texture or None" });
            } else if (value.count() > 0 and !value.at(0).?.isString()) {
                d.warn("Wrong type for workspace background. Should be a texture type.", .{});
            } else {
                break;
            }
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
        if (value.count() > 0 and std.ascii.eqlIgnoreCase(value.at(0).?.getString().?, "None")) {
            return .{ .ws_back = null };
        }
        return .{ .ws_back = value.retain() };
    }

    fn getWSSpecificBackground(d: *Defaults, o: *const Option, value_in: *PropList, default: *PropList) ?Value {
        var value = value_in;
        var changed_once = false;
        while (!value.isArray()) {
            d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ "WorkspaceSpecificBack", "an array of textures" });
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
        var i = value.count();
        while (i > 0) {
            i -= 1;
            if (!value.at(i).?.isArray()) {
                d.warn("Wrong type for background of workspace {d}. Should be a texture.", .{i});
            }
        }
        return .{ .ws_specific_back = value.retain() };
    }

    fn getColor(d: *Defaults, o: *const Option, value: *const PropList, default: *const PropList) ?Value {
        const s = d.stringOrDefault(o, value, "Color");
        if (parseColor(s)) |col| return .{ .color = col };
        d.warn("could not parse color \"{s}\"", .{s});
        d.warn("could not get color for key \"{s}\"", .{o.key});
        const def = default.getString().?;
        d.warn("using default \"{s}\" instead", .{def});
        if (parseColor(def)) |col| return .{ .color = col };
        return null;
    }

    fn getKeybind(d: *Defaults, o: *const Option, value: *const PropList) ?Value {
        const s = d.stringOrDefault(o, value, "Key spec");
        const sc = parseShortcut(d.opts.modifiers, s) catch |e| {
            switch (e) {
                error.InvalidModifier => d.warn("{s}: invalid key modifier in \"{s}\"", .{ o.key, s }),
                error.InvalidKeysym => d.warn("{s}:invalid kbd shortcut specification \"{s}\"", .{ o.key, s }),
            }
            return null;
        };
        if (sc.keysym != 0) if (d.opts.keysym_mapped) |f| if (!f(d.opts.ctx, sc.keysym)) {
            d.warn("{s}:invalid key in shortcut \"{s}\"", .{ o.key, s });
            return null;
        };
        return .{ .keybind = sc };
    }

    fn getModMask(d: *Defaults, o: *const Option, value: *const PropList) ?Value {
        const s = d.stringOrDefault(o, value, "Modifier Key");
        const mask = modifierFromName(d.opts.modifiers, s) orelse {
            d.warn("{s}: modifier key {s} is not valid", .{ o.key, s });
            return null;
        };
        return .{ .mod_mask = mask };
    }

    fn getCursor(d: *Defaults, o: *const Option, value_in: *const PropList, default: *const PropList) !?Value {
        var value = value_in;
        var changed_once = false;
        while (true) {
            if (!value.isArray()) {
                d.warn("Wrong option format for key \"{s}\". Should be {s}.", .{ o.key, "cursor specification" });
            } else if (try d.parseCursor(value)) |cur| {
                return .{ .cursor = cur };
            } else {
                d.warn("Error in cursor specification for key \"{s}\"", .{o.key});
            }
            if (!d.useDefault(o, &changed_once)) return null;
            value = default;
        }
    }

    /// parse_cursor
    fn parseCursor(d: *Defaults, pl: *const PropList) !?Cursor {
        const n = pl.count();
        if (n < 1) return null;
        const kind = pl.at(0).?.getString() orelse return null;
        if (std.ascii.eqlIgnoreCase(kind, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(kind, "builtin")) {
            if (n != 2) {
                d.warn("bad number of arguments in cursor specification", .{});
                return null;
            }
            const name = pl.at(1).?.getString() orelse return null;
            for (cursor_names) |cn| {
                if (std.ascii.eqlIgnoreCase(cn[0], name)) return .{ .builtin = cn[1] };
            }
            d.warn("unknown builtin cursor name \"{s}\"", .{name});
            return null;
        }
        if (std.ascii.eqlIgnoreCase(kind, "bitmap")) {
            if (n != 3) {
                d.warn("bad number of arguments in cursor specification", .{});
                return null;
            }
            const bitmap = pl.at(1).?.getString() orelse return null;
            const mask = pl.at(2).?.getString() orelse return null;
            for ([_][]const u8{ bitmap, mask }) |f| if (!d.imageFound(.cursor_bitmap, f)) {
                d.warn("could not find cursor bitmap file \"{s}\"", .{f});
                return null;
            };
            const b = try d.gpa.dupe(u8, bitmap);
            errdefer d.gpa.free(b);
            return .{ .bitmap = .{ .bitmap = b, .mask = try d.gpa.dupe(u8, mask) } };
        }
        return null;
    }
};

fn direction(ch: u8) GradientDirection {
    return switch (std.ascii.toLower(ch)) {
        'h' => .horizontal,
        'v' => .vertical,
        else => .diagonal,
    };
}

/// defaults.c's getBool: y, n, yes or no in any case, else any integer
/// (non-zero is true). Unlike WindowAttributes, "t" and "true" fail.
fn parseBool(s: []const u8) ?bool {
    if ((s.len == 1 and (s[0] == 'y' or s[0] == 'Y')) or std.ascii.eqlIgnoreCase(s, "YES")) return true;
    if ((s.len == 1 and (s[0] == 'n' or s[0] == 'N')) or std.ascii.eqlIgnoreCase(s, "NO")) return false;
    const n = scanInt(s) orelse return null;
    return n != 0;
}

/// The name of an X cursor font glyph (XC_*), which is also its legacy
/// xcursor theme name.
pub fn glyphName(glyph: u8) ?[:0]const u8 {
    for (cursor_names) |cn| if (cn[1] == glyph) return cn[0];
    return null;
}

/// The X cursor font glyphs Window Maker knows by name.
const cursor_names = [_]struct { [:0]const u8, u8 }{
    .{ "X_cursor", 0 },            .{ "arrow", 2 },                .{ "based_arrow_down", 4 },
    .{ "based_arrow_up", 6 },      .{ "boat", 8 },                 .{ "bogosity", 10 },
    .{ "bottom_left_corner", 12 }, .{ "bottom_right_corner", 14 }, .{ "bottom_side", 16 },
    .{ "bottom_tee", 18 },         .{ "box_spiral", 20 },          .{ "center_ptr", 22 },
    .{ "circle", 24 },             .{ "clock", 26 },               .{ "coffee_mug", 28 },
    .{ "cross", 30 },              .{ "cross_reverse", 32 },       .{ "crosshair", 34 },
    .{ "diamond_cross", 36 },      .{ "dot", 38 },                 .{ "dotbox", 40 },
    .{ "double_arrow", 42 },       .{ "draft_large", 44 },         .{ "draft_small", 46 },
    .{ "draped_box", 48 },         .{ "exchange", 50 },            .{ "fleur", 52 },
    .{ "gobbler", 54 },            .{ "gumby", 56 },               .{ "hand1", 58 },
    .{ "hand2", 60 },              .{ "heart", 62 },               .{ "icon", 64 },
    .{ "iron_cross", 66 },         .{ "left_ptr", 68 },            .{ "left_side", 70 },
    .{ "left_tee", 72 },           .{ "leftbutton", 74 },          .{ "ll_angle", 76 },
    .{ "lr_angle", 78 },           .{ "man", 80 },                 .{ "middlebutton", 82 },
    .{ "mouse", 84 },              .{ "pencil", 86 },              .{ "pirate", 88 },
    .{ "plus", 90 },               .{ "question_arrow", 92 },      .{ "right_ptr", 94 },
    .{ "right_side", 96 },         .{ "right_tee", 98 },           .{ "rightbutton", 100 },
    .{ "rtl_logo", 102 },          .{ "sailboat", 104 },           .{ "sb_down_arrow", 106 },
    .{ "sb_h_double_arrow", 108 }, .{ "sb_left_arrow", 110 },      .{ "sb_right_arrow", 112 },
    .{ "sb_up_arrow", 114 },       .{ "sb_v_double_arrow", 116 },  .{ "shuttle", 118 },
    .{ "sizing", 120 },            .{ "spider", 122 },             .{ "spraycan", 124 },
    .{ "star", 126 },              .{ "target", 128 },             .{ "tcross", 130 },
    .{ "top_left_arrow", 132 },    .{ "top_left_corner", 134 },    .{ "top_right_corner", 136 },
    .{ "top_side", 138 },          .{ "top_tee", 140 },            .{ "trek", 142 },
    .{ "ul_angle", 144 },          .{ "umbrella", 146 },           .{ "ur_angle", 148 },
    .{ "watch", 150 },             .{ "xterm", 152 },
};

fn warnf(warn_fn: *const fn ([]const u8) void, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    warn_fn(std.fmt.bufPrint(&buf, fmt, args) catch &buf);
}

/// Replaces each placeholder (such as "#pkgdatadir#") with its value, as
/// the install step does for the stock domain files.
pub fn substitutePlaceholders(gpa: Allocator, text: []const u8, pairs: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    outer: while (i < text.len) {
        for (pairs) |p| {
            if (std.mem.startsWith(u8, text[i..], p[0])) {
                try out.appendSlice(gpa, p[1]);
                i += p[0].len;
                continue :outer;
            }
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

// Domain files.

/// WMReadPropListFromFile: null when the file is missing or unreadable,
/// or its syntax is wrong (which is reported).
pub fn readDomainFile(gpa: Allocator, io: Io, path: []const u8, warn_fn: *const fn ([]const u8) void) !?*PropList {
    var diag: proplist.Diagnostic = .{};
    return proplist.parseFile(gpa, io, .cwd(), path, &diag) catch |e| switch (e) {
        error.OutOfMemory => |err| return err,
        error.InvalidPropList => {
            if (diag.complaints > 0) warnf(warn_fn, "syntax error in file {s}, line {d}: {s}", .{ path, diag.line, diag.message });
            if (diag.comment_hint) warn_fn("Comments are not allowed inside WayStep owned domain files.");
            return null;
        },
        error.FileNotFound => return null,
        else => {
            warnf(warn_fn, "error reading from file '{s}'", .{path});
            return null;
        },
    };
}

/// readGlobalDomain
pub fn readGlobalDomain(gpa: Allocator, io: Io, path: []const u8, require_dictionary: bool, warn_fn: *const fn ([]const u8) void) !?*PropList {
    if (!fileExists(io, path)) return null;
    const name = std.fs.path.basename(path);
    const dict = try readDomainFile(gpa, io, path, warn_fn) orelse {
        warnf(warn_fn, "could not load domain {s} from global defaults database", .{name});
        return null;
    };
    if (require_dictionary and !dict.isDictionary()) {
        warnf(warn_fn, "Domain {s} ({s}) of global defaults database is corrupted!", .{ name, path });
        dict.release();
        return null;
    }
    return dict;
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// wDefaultsInitDomain: the user domain merged recursively over the global
/// one. Either may be missing; a user domain that is not a dictionary when
/// one is required is dropped.
pub fn readDomain(gpa: Allocator, io: Io, global_path: ?[]const u8, user_path: []const u8, require_dictionary: bool, warn_fn: *const fn ([]const u8) void) !?*PropList {
    const name = std.fs.path.basename(user_path);
    var user: ?*PropList = null;
    if (fileExists(io, user_path)) {
        user = try readDomainFile(gpa, io, user_path, warn_fn);
        if (user) |u| {
            if (require_dictionary and !u.isDictionary()) {
                u.release();
                user = null;
                warnf(warn_fn, "Domain {s} ({s}) of defaults database is corrupted!", .{ name, user_path });
            }
        } else {
            warnf(warn_fn, "could not load domain {s} from user defaults database", .{name});
        }
    }
    errdefer if (user) |u| u.release();
    const shared = if (global_path) |g| try readGlobalDomain(gpa, io, g, require_dictionary, warn_fn) else null;
    if (shared) |s| {
        if (user) |u| {
            if (s.isDictionary() and u.isDictionary()) {
                s.merge(u, true) catch |e| {
                    s.release();
                    return e;
                };
                u.release();
                return s;
            }
            s.release();
            return u;
        }
        return s;
    }
    return user;
}

/// UpdateDomainFile: writes a dictionary domain without the values it
/// shares with the global one.
pub fn writeDomain(gpa: Allocator, io: Io, dict: *const PropList, global_path: ?[]const u8, user_path: []const u8) !void {
    if (dict.isDictionary()) if (global_path) |g| if (fileExists(io, g)) {
        if (try readDomainFile(gpa, io, g, logWarning)) |shared| {
            defer shared.release();
            if (shared.isDictionary()) {
                const copy = try dict.deepCopy(gpa);
                defer copy.release();
                try copy.subtract(shared, true);
                return copy.writeToFile(io, .cwd(), user_path);
            }
        }
    };
    return dict.writeToFile(io, .cwd(), user_path);
}

/// The stock domain files, before installation substitutes their
/// placeholders (#pkgdatadir#, #pixmapdir#, #extension#).
pub const stock = struct {
    pub const settings_in = @embedFile("defaults/Settings.in");
    pub const window_attributes_in = @embedFile("defaults/WindowAttributes.in");
};

// Tests.

const testing = std.testing;

fn ignoreWarning(_: []const u8) void {}

test "parseColor matches XParseColor on the reference X server" {
    // Answers from XParseColor on Xwayland with the reference session.
    const cases = [_]struct { []const u8, ?[3]u16 }{
        .{ "#f00", .{ 61440, 0, 0 } },
        .{ "#fff000fff", .{ 65520, 0, 65520 } },
        .{ "#ffff0000ffff", .{ 65535, 0, 65535 } },
        .{ "#1234", null },
        .{ "#GGG", null },
        .{ "#abc ", null },
        .{ "rgb:1/22/333", .{ 4369, 8738, 13107 } },
        .{ "rgb:a/b/c/d", .{ 43690, 48059, 52428 } },
        .{ "Rgb:f/f/f", .{ 65535, 65535, 65535 } },
        .{ "rgb:12345/0/0", null },
        .{ "rgb:1//2", null },
        .{ "rgb:1/2/3 ", null },
        .{ "rgb:61/61/61", .{ 0x6161, 0x6161, 0x6161 } },
        .{ "grey50", .{ 32639, 32639, 32639 } },
        .{ "GREY", .{ 48830, 48830, 48830 } },
        .{ "light goldenrod", .{ 61166, 56797, 33410 } },
        .{ "lightgoldenrod", .{ 61166, 56797, 33410 } },
        .{ "DarkSlateGray4", .{ 21074, 35723, 35723 } },
        .{ "dark  gray", null },
        .{ "gray101", null },
        .{ " red", null },
        .{ "", null },
    };
    for (cases) |cs| {
        const got = parseColor(cs[0]);
        if (cs[1]) |e| {
            try testing.expectEqual(Color{ .red = e[0], .green = e[1], .blue = e[2] }, got.?);
        } else {
            try testing.expect(got == null);
        }
    }
}

test "scanInt and atoi follow glibc" {
    try testing.expectEqual(@as(?i32, 42), scanInt("  42abc"));
    try testing.expectEqual(@as(?i32, 16), scanInt("0x10"));
    try testing.expectEqual(@as(?i32, 8), scanInt("010"));
    try testing.expectEqual(@as(?i32, 0), scanInt("0x"));
    try testing.expectEqual(@as(?i32, -5), scanInt("-5"));
    try testing.expectEqual(@as(?i32, null), scanInt("yes"));
    try testing.expectEqual(@as(?i32, -1), scanInt("99999999999999999999")); // LONG_MAX truncated
    try testing.expectEqual(@as(i32, 10), atoi("010"));
    try testing.expectEqual(@as(i32, 0), atoi("x"));
}

test "key bindings" {
    const map: ModifierMap = .xwayland;
    try testing.expectEqual(Shortcut{ .modifiers = Mod.mod1 | Mod.shift, .keysym = 0xff09 }, try parseShortcut(map, "Mod1+Shift+Tab"));
    try testing.expectEqual(Shortcut{ .modifiers = Mod.mod1, .keysym = 'm' }, try parseShortcut(map, "META+m"));
    try testing.expectEqual(Shortcut{}, try parseShortcut(map, "none"));
    try testing.expectError(error.InvalidModifier, parseShortcut(map, "Alt+x"));
    try testing.expectError(error.InvalidKeysym, parseShortcut(map, "Mod1+NoSuchKey"));

    // Written back, a shortcut reads as the same one.
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "Mod1+Shift+Tab", "Control+Mod4+F3", "XF86LaunchA", "None" }) |spec| {
        const sc = try parseShortcut(map, spec);
        try testing.expectEqual(sc, try parseShortcut(map, shortcutSpec(&buf, sc).?));
    }
    try testing.expectEqualStrings("Control+Mod1+Delete", shortcutSpec(&buf, .{ .modifiers = Mod.mod1 | Mod.control, .keysym = 0xffff }).?);
    try testing.expectEqual(@as(?[]const u8, null), shortcutSpec(buf[0..6], .{ .modifiers = Mod.mod1, .keysym = 0xffff }));

    // Labelled as on the keys.
    try testing.expectEqualStrings("Ctrl+Alt+T", shortcutLabel(&buf, .{ .modifiers = Mod.mod1 | Mod.control, .keysym = 't' }).?);
    try testing.expectEqualStrings("Shift+Super+Tab", shortcutLabel(&buf, .{ .modifiers = Mod.mod4 | Mod.shift, .keysym = 0xfe20 }).?);
    try testing.expectEqualStrings("Window Overview", shortcutLabel(&buf, try parseShortcut(map, "XF86LaunchA")).?);
    try testing.expectEqualStrings("AudioMute", shortcutLabel(&buf, try parseShortcut(map, "XF86AudioMute")).?);
    try testing.expectEqualStrings("Alt+F4", shortcutLabel(&buf, try parseShortcut(map, "Mod1+F4")).?);
    try testing.expectEqualStrings("", shortcutLabel(&buf, .{}).?);
}

/// The stock Settings.in with its placeholders filled in.
fn stockDomain(gpa: Allocator) !*PropList {
    const text = try substitutePlaceholders(gpa, stock.settings_in, &.{
        .{ "#pkgdatadir#", default_pkgdatadir },
        .{ "#pixmapdir#", default_pixmapdir },
    });
    defer gpa.free(text);
    return proplist.parse(gpa, text, null);
}

test "the option table matches the stock Settings domain" {
    const gpa = testing.allocator;
    var d = try Defaults.init(gpa, .{ .screen_width = 1024, .screen_height = 768 });
    defer d.deinit();
    defer proplist.setCaseSensitive(true);
    const dict = try stockDomain(gpa);
    defer dict.release();
    // Options newer than the stock file, which Window Maker fills in
    // from their built-in defaults, and WayStep's own.
    const not_in_stock = [_][]const u8{
        "SwitchPanelIconSize",        "EnforceIconMargin",                    "HotCorners",               "HotCornerDelay",
        "HotCornerEdge",              "HotCornerActions",                     "CenterKey",                "MoveTo12to6Head",
        "MoveTo6to12Head",            "OverviewKey",                          "TileWindowsKey",           "CaptureCursor",
        "DbClickFullScreen",          "CloseRootMenuByLeftOrRightMouseClick", "BellMode",                 "OutputScales",
        "OutputLayout",               "CursorTheme",                          "CursorSize",               "WindowShadows",
        "FrameCornerRadius",          "KeyboardLayouts",                      "KeyboardModel",            "KeyboardOptions",
        "KeyRepeat",                  "KeyRepeatDelay",                       "KeyRepeatRate",            "LeftHanded",
        "MouseSpeed",                 "MouseAcceleration",                    "MouseNaturalScroll",       "MouseMiddleEmulation",
        "Touchpad",                   "TouchpadSpeed",                        "TouchpadTapToClick",       "TouchpadTapAndDrag",
        "TouchpadDragLock",           "TouchpadNaturalScroll",                "TouchpadScrollMethod",     "TouchpadClickMethod",
        "TouchpadDisableWhileTyping", "NumLock",                              "MouseScrollSpeed",         "TouchpadScrollSpeed",
        "TouchpadAcceleration",       "TouchpadMiddleEmulation",              "TouchpadTapButtons",       "SwipeUpAction",
        "SwipeDownAction",            "SwipeLeftAction",                      "SwipeRightAction",         "Notifications",
        "NotificationPosition",       "NotificationTimeout",                  "NotificationDoNotDisturb", "ScreenBlankDelay",
        "ScreenDim",                  "ScreenLock",                           "ScreenLockDelay",          "LockOnSuspend",
        "LockCommand",                "SuspendOnBatteryDelay",                "SuspendOnACDelay",         "PowerButtonAction",
        "LidCloseAction",             "LowBatteryLevel",                      "CriticalBatteryLevel",     "CriticalBatteryAction",
        "PowerSaverOnLowBattery",     "KeyboardBacklight",                    "KeyboardBacklightAuto",    "KeyboardBacklightIdleDelay",
    };
    // The stock file sets every other option to its built-in default, except
    // that Window Maker 0.96.0 ships ScreenCaptureKey = Print over a
    // built-in None.
    var missing: usize = 0;
    var differing: usize = 0;
    for (static_options ++ options, d.static_defaults ++ d.defaults) |o, def| {
        const v = dict.getStr(o.key) orelse {
            try testing.expectEqualStrings(not_in_stock[missing], o.key);
            missing += 1;
            continue;
        };
        // The stock file writes INT_MAX as 0x7fffffff.
        const same_int = o.kind == .int and scanInt(v.getString().?).? == scanInt(def.getString().?).?;
        if (!v.isEqual(def) and !same_int) {
            try testing.expectEqualStrings("ScreenCaptureKey", o.key);
            differing += 1;
        }
    }
    try testing.expectEqual(not_in_stock.len, missing);
    try testing.expectEqual(@as(usize, 1), differing);
    try testing.expectEqual(static_options.len + options.len - not_in_stock.len, dict.count());
}

test "converting the stock domain, a user domain and a reload" {
    const gpa = testing.allocator;
    const io = testing.io;
    defer proplist.setCaseSensitive(true);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const global = try stockDomain(gpa);
    defer global.release();
    try global.writeToFile(io, tmp.dir, "global/Settings");
    try tmp.dir.createDirPath(io, "user");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/Settings", .data =
        \\{
        \\  focusmode = sloppy;
        \\  IconPosition = TRV;
        \\  WindowPlaceOrigin = (500, "-3");
        \\  FTitleBack = (hgradient, red, "#00f");
        \\  UTitleBack = (solid, nosuchcolour);
        \\  WidgetColor = (dgradient, red, blue);
        \\  RaiseDelay = 0x20;
        \\  AutoFocus = t;
        \\  MenuStyle = bogus;
        \\  RootMenuKey = "Mod4+Shift+F1";
        \\  HotCornerActions = (None, "xterm", none, X);
        \\  ClipMergedInDock = YES;
        \\  WorkspaceBack = (none);
        \\  MenuTextFont = (not, a, string);
        \\  EdgeResistance = 2147483647;
        \\  IconSize = "-5";
        \\}
    });
    const gpath = try tmp.dir.realPathFileAlloc(io, "global/Settings", gpa);
    defer gpa.free(gpath);
    const upath = try tmp.dir.realPathFileAlloc(io, "user/Settings", gpa);
    defer gpa.free(upath);

    var d = try Defaults.load(gpa, io, .{ .screen_width = 1024, .screen_height = 768, .warn = ignoreWarning }, gpath, upath);
    defer d.deinit();

    try testing.expectEqual(FocusMode.sloppy, d.enumeration("FocusMode", FocusMode));
    try testing.expectEqual(IconPosition{ .vertical = true, .top = true, .right = true }, d.enumeration("IconPosition", IconPosition));
    try testing.expectEqual([2]i32{ 341, 0 }, d.coord("WindowPlaceOrigin"));
    const ft = d.texture("FTitleBack").?.gradient;
    try testing.expectEqual(GradientDirection.horizontal, ft.direction);
    try testing.expectEqual(RColor{ .red = 255, .green = 0, .blue = 0 }, ft.from);
    try testing.expectEqual(RColor{ .red = 0, .green = 0, .blue = 0xf0 }, ft.to);
    // An invalid colour falls back to the default texture.
    try testing.expectEqual(Color{ .red = 0xaaaa, .green = 0xaaaa, .blue = 0xaaaa }, d.texture("UTitleBack").?.solid);
    // WidgetColor must be solid.
    try testing.expectEqual(Color{ .red = 48830, .green = 48830, .blue = 48830 }, d.texture("WidgetColor").?.solid);
    try testing.expectEqual(@as(i32, 32), d.int("RaiseDelay"));
    // Integers with limits are held to them.
    try testing.expectEqual(@as(i32, 1000), d.int("EdgeResistance"));
    try testing.expectEqual(@as(i32, 16), d.int("IconSize"));
    // "t" is not a boolean here, so the default YES is used.
    try testing.expect(d.boolean("AutoFocus"));
    // An invalid enumeration keeps the previous value, zero at startup.
    try testing.expectEqual(MenuStyle.normal, d.enumeration("MenuStyle", MenuStyle));
    try testing.expectEqual(Shortcut{ .modifiers = Mod.mod4 | Mod.shift, .keysym = 0xffbe }, d.keybind("RootMenuKey"));
    try testing.expectEqual(Shortcut{ .modifiers = Mod.control, .keysym = 0xff1b }, d.keybind("WindowMenuKey"));
    try testing.expect(d.hot_corner_actions[0] == null);
    try testing.expectEqualStrings("xterm", d.hot_corner_actions[1].?);
    try testing.expectEqualStrings("X", d.hot_corner_actions[3].?);
    try testing.expect(d.flags.clip_merged_in_dock and d.flags.noclip and !d.flags.nodock);
    try testing.expect(d.get("WorkspaceBack").ws_back == null);
    // A non-string font uses the default's text, quotes included.
    try testing.expectEqualStrings("\"Sans:pixelsize=12\"", d.font("MenuTextFont"));
    try testing.expectEqualStrings("Sans:bold:pixelsize=12", d.font("WindowTitleFont"));
    try testing.expectEqualStrings("~/pixmaps:/usr/local/share/waystep/Pixmaps:" ++
        "/usr/local/share/waystep/Backgrounds:/usr/local/share/pixmaps", d.pathList("PixmapPath"));
    try testing.expectEqual(Cursor{ .builtin = 68 }, d.cursor("NormalCursor").?);

    // Reload: only changed options convert; removed ones keep their value.
    try tmp.dir.writeFile(io, .{ .sub_path = "user/Settings", .data = "{FocusMode = Manual; RaiseDelay = 7;}" });
    const changes = (try d.reloadFromFiles(io, gpath, upath)).?;
    try testing.expect(changed(changes, "RaiseDelay"));
    try testing.expect(changed(changes, "IconPosition")); // back to the global blh
    try testing.expect(!changed(changes, "OpaqueMove"));
    try testing.expect(changed(changes, "FTitleBack")); // back to the global value
    try testing.expectEqual(@as(i32, 7), d.int("RaiseDelay"));
    // FocusMode is read only at startup, so it stays sloppy.
    try testing.expectEqual(FocusMode.sloppy, d.enumeration("FocusMode", FocusMode));

    try tmp.dir.writeFile(io, .{ .sub_path = "user/Settings", .data = "(not a dictionary)" });
    try testing.expect(try d.reloadFromFiles(io, gpath, upath) == null);
}
