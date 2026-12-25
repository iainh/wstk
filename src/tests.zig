//! Root of the unit tests (`zig build test`). Import each module with
//! tests here.

test {
    _ = @import("std");
    _ = @import("render/font.zig");
    _ = @import("wm/outputscale.zig");
    _ = @import("sound.zig");
    _ = @import("config/proplist.zig");
    _ = @import("config/gnustep_paths.zig");
    _ = @import("config/xdg_paths.zig");
    _ = @import("config/gtk_settings.zig");
    _ = @import("config/store.zig");
    _ = @import("config/icon_theme.zig");
    _ = @import("config/defaults.zig");
    _ = @import("config/defaults/window_attributes.zig");
    _ = @import("render/raster.zig");
    _ = @import("render/Tiles.zig");
    _ = @import("render/raster/blur.zig");
    _ = @import("render/raster/thumbnails.zig");
    // Only the menus' Wayland-free helpers are analysed here.
    _ = @import("menu.zig");
    _ = @import("lock/password.zig");
    _ = @import("lock/background.zig");
    _ = @import("wm/pixmaps.zig");
    _ = @import("wm/texture.zig");
    _ = @import("wm/theme.zig");
    _ = @import("wm/wsback.zig");
    _ = @import("wm/xdgmenu.zig");
    _ = @import("ui/wings.zig");
    _ = @import("ui/widgets.zig");
    _ = @import("ui/keys.zig");
    _ = @import("ui/Theme.zig");
    _ = @import("ui/Palette.zig");
    _ = @import("ui/Layout.zig");
    _ = @import("ui/Paint.zig");
    _ = @import("ui/look.zig");
    _ = @import("ui/public.zig");
    _ = @import("wstk.zig");
    _ = @import("tools/common.zig");
    _ = @import("tools/fontconv.zig");
    _ = @import("tools/setstyle.zig");
    _ = @import("tools/getstyle.zig");
    _ = @import("tools/wdefaults.zig");
    _ = @import("tools/setbg.zig");
    _ = @import("tools/default.zig");
}
