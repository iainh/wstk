//! wstk, the WayStep Toolkit: the libraries WayStep and its programs,
//! such as the control centre, build on. It has the user interface
//! toolkit (`ui`), text and raster images, the defaults domains, Window
//! Maker's textures and themes, and the configuration tools' code. None of
//! it links wlroots.
//!
//! A program imports this as the module "wstk" that build.zig exports,
//! which is rooted here so that these files may import each other across
//! src/, and links render/raster/codec.c's decoders for the image formats
//! the program turned on (PNG by default; see build.zig) and their
//! libraries, but not libpulse, which a program that plays sounds links
//! itself. The program
//! provides the "c" module they import, which includes wstk.h (or
//! wstk-client.h, for `client`) and libpulse's header for `sound`.

pub const ui = @import("ui/public.zig");
/// Wayland windows for the client programs; needs the client protocol
/// headers in "c" (see client.zig).
pub const client = @import("client.zig");
/// Pop-up menus for client windows; needs the same headers as `client`.
pub const menu = @import("menu.zig");
pub const font = @import("render/font.zig");
pub const raster = @import("render/raster.zig");
pub const proplist = @import("config/proplist.zig");
pub const defaults = @import("config/defaults.zig");
pub const xdg_paths = @import("config/xdg_paths.zig");
pub const gtk_settings = @import("config/gtk_settings.zig");
pub const store = @import("config/store.zig");
pub const icon_theme = @import("config/icon_theme.zig");
pub const gnustep_paths = @import("config/gnustep_paths.zig");
pub const texture = @import("wm/texture.zig");
pub const theme = @import("wm/theme.zig");
pub const wsback = @import("wm/wsback.zig");
pub const outputscale = @import("wm/outputscale.zig");
pub const xdgmenu = @import("wm/xdgmenu.zig");
pub const sound = @import("sound.zig");

/// What WayStep's screen locker and login screen share: the password
/// being typed, the blurred workspace background behind it, and the
/// session lock's surfaces and input (wstk-lock.h).
pub const lock = struct {
    pub const password = @import("lock/password.zig");
    pub const background = @import("lock/background.zig");
    pub const display = @import("lock/display.zig");
};

/// The retained WINGs widgets WayStep's own panels are built from, and
/// what they share with the immediate-mode widgets; programs use `ui`.
pub const wings = @import("ui/wings.zig");
pub const widgets = @import("ui/widgets.zig");
/// Window Maker's built-in pixmaps, for WayStep's title bars and menus.
pub const pixmaps = @import("wm/pixmaps.zig");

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
