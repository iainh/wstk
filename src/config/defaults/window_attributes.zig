//! WMWindowAttributes lookups (src/wdefaults.c): per-window attributes,
//! the icon file and the start workspace, chosen from the domain's
//! "instance.class", "instance", "class" and "*" dictionaries.
//!
//! Keys are looked up case-sensitively, as Window Maker switches property
//! lists to case-sensitive around every lookup here and back to
//! case-insensitive afterwards.

const std = @import("std");
const proplist = @import("../proplist.zig");
const PropList = proplist.PropList;

/// The attributes wDefaultFillAttributes reads, in its order, with the
/// WWindowAttributes field each sets. XKB_BUTTON_HINT is off.
pub const Attribute = enum {
    no_titlebar,
    no_resizebar,
    no_miniaturize_button,
    no_miniaturizable,
    no_close_button,
    no_border,
    no_hide_others,
    no_bind_mouse,
    no_bind_keys,
    no_appicon,
    shared_appicon,
    floating,
    sunken,
    omnipresent,
    skip_window_list,
    skip_switchpanel,
    dont_move_off,
    no_focusable,
    always_user_icon,
    start_miniaturized,
    start_hidden,
    start_maximized,
    dont_save_session,
    emulate_appicon,
    focus_across_wksp,
    full_maximize,
    ignore_decoration_changes,

    /// The key in WMWindowAttributes.
    pub fn key(a: Attribute) []const u8 {
        return switch (a) {
            .no_titlebar => "NoTitlebar",
            .no_resizebar => "NoResizebar",
            .no_miniaturize_button => "NoMiniaturizeButton",
            .no_miniaturizable => "NoMiniaturizable",
            .no_close_button => "NoCloseButton",
            .no_border => "NoBorder",
            .no_hide_others => "NoHideOthers",
            .no_bind_mouse => "NoMouseBindings",
            .no_bind_keys => "NoKeyBindings",
            .no_appicon => "NoAppIcon",
            .shared_appicon => "SharedAppIcon",
            .floating => "KeepOnTop",
            .sunken => "KeepOnBottom",
            .omnipresent => "Omnipresent",
            .skip_window_list => "SkipWindowList",
            .skip_switchpanel => "SkipSwitchPanel",
            .dont_move_off => "KeepInsideScreen",
            .no_focusable => "Unfocusable",
            .always_user_icon => "AlwaysUserIcon",
            .start_miniaturized => "StartMiniaturized",
            .start_hidden => "StartHidden",
            .start_maximized => "StartMaximized",
            .dont_save_session => "DontSaveSession",
            .emulate_appicon => "EmulateAppIcon",
            .focus_across_wksp => "FocusAcrossWorkspace",
            .full_maximize => "FullMaximize",
            .ignore_decoration_changes => "IgnoreDecorationChanges",
        };
    }
};

pub const Set = std.EnumSet(Attribute);

/// The attribute values and which of them the domain defines.
pub const Filled = struct { attr: Set, mask: Set };

pub const Warn = *const fn (message: []const u8) void;

fn warnf(warn: Warn, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    warn(std.fmt.bufPrint(&buf, fmt, args) catch &buf);
}

fn lookup(dict: ?*const PropList, key: []const u8) ?*PropList {
    const d = dict orelse return null;
    if (!d.isDictionary()) return null;
    const saved = proplist.case_sensitive;
    proplist.setCaseSensitive(true);
    defer proplist.setCaseSensitive(saved);
    return d.getStr(key);
}

/// The window's dictionaries: "instance.class", "instance", "class", "*".
const Dicts = struct { win: ?*PropList, name: ?*PropList, class: ?*PropList, any: ?*PropList };

fn dicts(domain: ?*const PropList, instance: ?[]const u8, class: ?[]const u8, any: bool) Dicts {
    var buf: [1024]u8 = undefined;
    const win = if (instance != null and class != null)
        if (std.fmt.bufPrint(&buf, "{s}.{s}", .{ instance.?, class.? })) |k| lookup(domain, k) else |_| null
    else
        null;
    return .{
        .win = win,
        .name = if (instance) |i| lookup(domain, i) else null,
        .class = if (class) |cl| lookup(domain, cl) else null,
        .any = if (any) lookup(domain, "*") else null,
    };
}

/// wDefaultFillAttributes. Note get_value's order: "instance.class",
/// "instance", "class", then "*" when `use_global_default`, then "No"
/// (which sets the mask bit too).
pub fn fill(domain: ?*const PropList, instance: ?[]const u8, class: ?[]const u8, use_global_default: bool, warn: Warn) Filled {
    const ds = dicts(domain, instance, class, use_global_default);
    var out: Filled = .{ .attr = .empty, .mask = .empty };
    for (std.enums.values(Attribute)) |a| {
        const k = a.key();
        const value: ?[]const u8 = blk: {
            for ([_]?*PropList{ ds.win, ds.name, ds.class }) |d| {
                if (lookup(d, k)) |v| break :blk stringOf(k, v, warn) orelse "";
            }
            if (!use_global_default) break :blk null;
            if (lookup(ds.any, k)) |v| break :blk stringOf(k, v, warn) orelse "";
            break :blk "No";
        };
        if (value) |v| {
            if (attributeBool(v, warn)) out.attr.insert(a);
            out.mask.insert(a);
        }
    }
    return out;
}

fn stringOf(key: []const u8, value: *const PropList, warn: Warn) ?[]const u8 {
    return value.getString() orelse {
        warnf(warn, "Wrong option format for key \"{s}\". Should be {s}.", .{ key, "Boolean" });
        return null;
    };
}

/// wdefaults.c's getBool: y, t, 1, yes, true are true; n, f, 0, no,
/// false are false (any case); anything else warns and is false.
pub fn attributeBool(s: []const u8, warn: Warn) bool {
    const is = std.ascii.eqlIgnoreCase;
    if ((s.len == 1 and std.mem.indexOfScalar(u8, "yYtT1", s[0]) != null) or is(s, "YES") or is(s, "TRUE")) return true;
    if ((s.len == 1 and std.mem.indexOfScalar(u8, "nNfF0", s[0]) != null) or is(s, "NO") or is(s, "FALSE")) return false;
    warnf(warn, "can't convert \"{s}\" to boolean", .{s});
    return false;
}

/// get_generic_value: the first of "instance.class", "instance", "class"
/// and, with `default_icon`, "*" whose dictionary has `option`.
fn genericValue(domain: ?*const PropList, instance: ?[]const u8, class: ?[]const u8, option: []const u8, default_icon: bool) ?*PropList {
    const ds = dicts(domain, instance, class, default_icon);
    for ([_]?*PropList{ ds.win, ds.name, ds.class, ds.any }) |d| {
        if (lookup(d, option)) |v| return v;
    }
    return null;
}

/// wDefaultGetIconFile: the Icon file name (not yet searched for).
pub fn iconFile(domain: ?*const PropList, instance: ?[]const u8, class: ?[]const u8, default_icon: bool, warn: Warn) ?[]const u8 {
    const v = genericValue(domain, instance, class, "Icon", default_icon) orelse return null;
    return v.getString() orelse {
        warnf(warn, "Wrong option format for key \"{s}\". Should be {s}.", .{ "Icon", "String" });
        return null;
    };
}

/// wDefaultGetStartWorkspace with wGetWorkspaceNumber: a number counts
/// from 1, else a workspace name. -1 when unset or unknown.
pub fn startWorkspace(domain: ?*const PropList, instance: ?[]const u8, class: ?[]const u8, workspace_names: []const []const u8, warn: Warn) i32 {
    const v = genericValue(domain, instance, class, "StartWorkspace", true) orelse return -1;
    const s = v.getString() orelse {
        warnf(warn, "Wrong option format for key \"{s}\". Should be {s}.", .{ "StartWorkspace", "String" });
        return -1;
    };
    if (s.len == 0) return -1;
    if (@import("../defaults.zig").scanInt(s)) |n| return n -% 1;
    for (workspace_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, s)) return @intCast(i);
    }
    return -1;
}

fn ignoreWarning(_: []const u8) void {}

test "attribute precedence and the stock domain" {
    const gpa = std.testing.allocator;
    const domain = try proplist.parse(gpa,
        \\{
        \\  "*" = {Icon = "defaultAppIcon.tiff"; NoTitlebar = No; Omnipresent = t;};
        \\  Logo.WMDock = {Icon = GNUstepGlow.xpm;};
        \\  xterm = {NoTitlebar = Yes; StartWorkspace = 2;};
        \\  XTerm = {NoTitlebar = No; NoBorder = 1; StartWorkspace = Mail;};
        \\  xterm.XTerm = {NoBorder = false; Icon = term.xpm;};
        \\  foo = {NoTitlebar = maybe; noborder = yes;};
        \\}
    , null);
    defer domain.release();
    proplist.setCaseSensitive(false);
    defer proplist.setCaseSensitive(true);

    const f = fill(domain, "xterm", "XTerm", true, ignoreWarning);
    try std.testing.expect(f.attr.contains(.no_titlebar)); // instance beats class
    try std.testing.expect(!f.attr.contains(.no_border)); // instance.class beats class
    try std.testing.expect(f.attr.contains(.omnipresent)); // from "*"
    try std.testing.expect(f.mask.contains(.full_maximize)); // the "No" fallback
    try std.testing.expect(!f.attr.contains(.full_maximize));

    const g = fill(domain, "foo", null, false, ignoreWarning);
    try std.testing.expect(!g.attr.contains(.no_titlebar)); // unconvertible is false
    try std.testing.expect(g.mask.contains(.no_titlebar));
    try std.testing.expect(!g.mask.contains(.no_border)); // keys are case-sensitive
    try std.testing.expect(!g.mask.contains(.omnipresent));

    try std.testing.expectEqualStrings("term.xpm", iconFile(domain, "xterm", "XTerm", true, ignoreWarning).?);
    try std.testing.expectEqualStrings("GNUstepGlow.xpm", iconFile(domain, "Logo", "WMDock", true, ignoreWarning).?);
    try std.testing.expectEqualStrings("defaultAppIcon.tiff", iconFile(domain, "x", "y", true, ignoreWarning).?);
    try std.testing.expect(iconFile(domain, "x", "y", false, ignoreWarning) == null);

    const names = [_][]const u8{ "Main", "Mail" };
    try std.testing.expectEqual(1, startWorkspace(domain, "xterm", "XTerm", &names, ignoreWarning));
    try std.testing.expectEqual(1, startWorkspace(domain, "other", "XTerm", &names, ignoreWarning));
    try std.testing.expectEqual(-1, startWorkspace(domain, "other", "Other", &names, ignoreWarning));
}
