//! The libraries WayStep's own client programs build on, such as the
//! control centre: the user interface toolkit (`ui`), text and raster
//! images, the defaults domains, Window Maker's
//! textures and themes, and the configuration tools' code. None of it
//! links wlroots.
//!
//! A client imports this as a module rooted here, so that these files may
//! import each other across src/. It provides the modules they import:
//! "c" (the C headers they use: fontconfig, FreeType, xkbcommon, libpng,
//! libjpeg, libpulse and render/raster/codec.h) and "build_options" (with
//! at least `leak_check`), and compiles render/raster/codec.c.

pub const ui = @import("ui/public.zig");
/// Wayland windows for the client programs; needs the client protocol
/// headers in "c" (see client.zig).
pub const client = @import("client.zig");
pub const font = @import("render/font.zig");
pub const raster = @import("render/raster.zig");
pub const proplist = @import("config/proplist.zig");
pub const defaults = @import("config/defaults.zig");
pub const xdg_paths = @import("config/xdg_paths.zig");
pub const gtk_settings = @import("config/gtk_settings.zig");
pub const gnustep_paths = @import("config/gnustep_paths.zig");
pub const texture = @import("wm/texture.zig");
pub const theme = @import("wm/theme.zig");
pub const wsback = @import("wm/wsback.zig");
pub const outputscale = @import("wm/outputscale.zig");
pub const xdgmenu = @import("wm/xdgmenu.zig");
pub const sound = @import("sound.zig");

/// The configuration tools (waystep-setstyle and the rest), run in-process
/// with a `tools.common.Ctx`.
pub const tools = struct {
    pub const common = @import("tools/common.zig");
    pub const setstyle = @import("tools/setstyle.zig");
    pub const getstyle = @import("tools/getstyle.zig");
    pub const setbg = @import("tools/setbg.zig");
    pub const wdefaults = @import("tools/wdefaults.zig");
    pub const default = @import("tools/default.zig");
};
