//! waystep-default: runs the user's default terminal, web browser, file
//! manager or mail client, so menus, key bindings and the Dock name a
//! role instead of a program.
//!
//!   waystep-default [-n] terminal [-e] [COMMAND [ARG...]]
//!   waystep-default [-n] browser [URL]
//!   waystep-default [-n] files [DIRECTORY]
//!   waystep-default [-n] mail [ADDRESS]
//!
//! The terminal is xdg-terminal-exec when it is installed, else the first
//! installed terminal in the default terminal specification's
//! xdg-terminals.list files (read here as xdg-terminal-exec reads them),
//! else $TERMINAL, else the first of a few common terminals on PATH, else
//! xterm. The others are the default application in mimeapps.list for
//! x-scheme-handler/https (then http and text/html), inode/directory and
//! x-scheme-handler/mailto, looked up as xdg-mime does, else xdg-open.
//! -n prints the command instead of running it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("common.zig");
const Ctx = common.Ctx;
const Env = common.Env;
const xdgmenu = @import("../wm/xdgmenu.zig");

pub const Kind = enum { terminal, browser, files, mail };

/// Terminals tried after $TERMINAL, with the option that comes before a
/// command (null when the command follows the options directly).
const terminals = [_]struct { []const u8, ?[]const u8 }{
    .{ "foot", null },
    .{ "alacritty", "-e" },
    .{ "kitty", null },
    .{ "gnome-terminal", "--" },
    .{ "konsole", "-e" },
    .{ "xfce4-terminal", "-x" },
};

const default_path = "/usr/local/bin:/usr/bin:/bin";

/// The command that opens `kind` with `args` (a terminal's command, or
/// one URL, directory or address), or null when nothing can.
pub fn resolve(arena: Allocator, io: Io, env: *const Env, home: []const u8, kind: Kind, args: []const []const u8) !?[]const []const u8 {
    const path = env.get("PATH") orelse default_path;
    if (kind == .terminal) {
        var cmd = args;
        if (cmd.len > 0 and (std.mem.eql(u8, cmd[0], "-e") or std.mem.eql(u8, cmd[0], "--"))) cmd = cmd[1..];
        return try terminal(arena, io, env, home, path, cmd);
    }
    var target: ?[]const u8 = if (args.len > 0) args[0] else null;
    if (kind == .mail) if (target) |t| if (!std.mem.startsWith(u8, t, "mailto:")) {
        target = try std.mem.concat(arena, u8, &.{ "mailto:", t });
    };
    const types: []const []const u8 = switch (kind) {
        .terminal => unreachable,
        .browser => &.{ "x-scheme-handler/https", "x-scheme-handler/http", "text/html" },
        .files => &.{"inode/directory"},
        .mail => &.{"x-scheme-handler/mailto"},
    };
    for (types) |t| if (try handler(arena, io, env, home, path, t, target)) |argv| return argv;
    if (!xdgmenu.findInPath(path, "xdg-open")) return null;
    // xdg-open needs something to open.
    const fallback = target orelse switch (kind) {
        .terminal => unreachable,
        .browser => "about:blank",
        .files => home,
        .mail => "mailto:",
    };
    return try arena.dupe([]const u8, &.{ "xdg-open", fallback });
}

fn terminal(arena: Allocator, io: Io, env: *const Env, home: []const u8, path: []const u8, cmd: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    if (xdgmenu.findInPath(path, "xdg-terminal-exec")) {
        try argv.append(arena, "xdg-terminal-exec");
    } else if (try listedTerminal(arena, io, env, home, path, cmd)) |sh| {
        return sh;
    } else if (fromTerminalVar(env, path)) |words| {
        var it = std.mem.tokenizeAny(u8, words, " \t");
        while (it.next()) |w| try argv.append(arena, w);
        if (cmd.len > 0) try argv.append(arena, "-e");
    } else for (terminals) |t| {
        if (!xdgmenu.findInPath(path, t[0])) continue;
        try argv.append(arena, t[0]);
        if (cmd.len > 0) if (t[1]) |opt| try argv.append(arena, opt);
        break;
    } else {
        try argv.append(arena, "xterm");
        if (cmd.len > 0) try argv.append(arena, "-e");
    }
    try argv.appendSlice(arena, cmd);
    return argv.items;
}

/// The first installed terminal the xdg-terminals.list files name, as
/// `sh -c` of its Exec line followed by its X-TerminalArgExec (default
/// -e) and `cmd`.
fn listedTerminal(arena: Allocator, io: Io, env: *const Env, home: []const u8, path: []const u8, cmd: []const []const u8) !?[]const []const u8 {
    const app_dirs = try xdgmenu.applicationDirs(arena, env, home);
    for (try terminalsFiles(arena, env, home)) |file| {
        const data = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20)) catch continue;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            var id = std.mem.trim(u8, raw, " \t\r");
            // Comments and exclusions ("-ID"); "+ID" is an ID.
            if (id.len == 0 or id[0] == '#' or id[0] == '-') continue;
            if (id[0] == '+') id = id[1..];
            // An action ("ID:action") runs the entry's main command.
            if (std.mem.indexOfScalar(u8, id, ':')) |colon| id = id[0..colon];
            for (app_dirs) |dir| {
                const found = try findDesktopFile(arena, io, dir, id) orelse continue;
                const e = try xdgmenu.parse(arena, found.data, .{}) orelse break;
                if (!std.mem.eql(u8, e.type, "Application") or e.hidden) break;
                if (e.try_exec) |prog| if (!xdgmenu.findInPath(path, prog)) break;
                var sh: std.ArrayList(u8) = .empty;
                try sh.appendSlice(arena, try xdgmenu.shellCommand(arena, e, found.path, null) orelse break);
                if (cmd.len > 0) {
                    const opt = e.terminal_arg_exec orelse "-e";
                    if (opt.len > 0) {
                        try sh.append(arena, ' ');
                        try xdgmenu.appendShellWord(arena, &sh, opt);
                    }
                    for (cmd) |w| {
                        try sh.append(arena, ' ');
                        try xdgmenu.appendShellWord(arena, &sh, w);
                    }
                }
                return try arena.dupe([]const u8, &.{ "/bin/sh", "-c", sh.items });
            }
        }
    }
    return null;
}

/// The xdg-terminals.list files, most important first, as
/// xdg-terminal-exec reads them: in $XDG_CONFIG_HOME, each of
/// $XDG_CONFIG_DIRS, then xdg-terminal-exec under $XDG_DATA_HOME and each
/// of $XDG_DATA_DIRS, a DESKTOP-xdg-terminals.list for each of
/// $XDG_CURRENT_DESKTOP (lowercase) before xdg-terminals.list.
pub fn terminalsFiles(arena: Allocator, env: *const Env, home: []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try configDirs(arena, env, home, &dirs);
    for (try xdgmenu.applicationDirs(arena, env, home)) |apps| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ std.fs.path.dirname(apps).?, "xdg-terminal-exec" }));
    }
    return desktopFiles(arena, env, dirs.items, "xdg-terminals.list");
}

/// $XDG_CONFIG_HOME (default ~/.config), then each of $XDG_CONFIG_DIRS
/// (default /etc/xdg).
fn configDirs(arena: Allocator, env: *const Env, home: []const u8, dirs: *std.ArrayList([]const u8)) !void {
    const config_home = env.get("XDG_CONFIG_HOME") orelse "";
    try dirs.append(arena, if (config_home.len > 0 and config_home[0] == '/')
        config_home
    else
        try std.fs.path.join(arena, &.{ home, ".config" }));
    var config_dirs = env.get("XDG_CONFIG_DIRS") orelse "";
    if (config_dirs.len == 0) config_dirs = "/etc/xdg";
    var it = std.mem.tokenizeScalar(u8, config_dirs, ':');
    while (it.next()) |d| if (d[0] == '/') try dirs.append(arena, d);
}

/// `name` in each of `dirs`, after DESKTOP-`name` for each of
/// $XDG_CURRENT_DESKTOP (lowercase).
fn desktopFiles(arena: Allocator, env: *const Env, dirs: []const []const u8, name: []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (dirs) |d| {
        var desktops = std.mem.tokenizeScalar(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", ':');
        while (desktops.next()) |desktop| {
            const lower = try std.ascii.allocLowerString(arena, desktop);
            try files.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ d, lower, name }));
        }
        try files.append(arena, try std.fs.path.join(arena, &.{ d, name }));
    }
    return files.items;
}

/// $TERMINAL when its program is on PATH.
fn fromTerminalVar(env: *const Env, path: []const u8) ?[]const u8 {
    const t = env.get("TERMINAL") orelse return null;
    var it = std.mem.tokenizeAny(u8, t, " \t");
    const prog = it.next() orelse return null;
    return if (xdgmenu.findInPath(path, prog)) t else null;
}

/// The default application for `mime` in the mimeapps.list files, most
/// important first, as `sh -c` of its Exec line: the first desktop file
/// ID listed under [Default Applications] that is installed.
fn handler(arena: Allocator, io: Io, env: *const Env, home: []const u8, path: []const u8, mime: []const u8, target: ?[]const u8) !?[]const []const u8 {
    const app_dirs = try xdgmenu.applicationDirs(arena, env, home);
    for (try mimeappsFiles(arena, env, home, app_dirs)) |file| {
        const data = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20)) catch continue;
        var ids = std.mem.tokenizeScalar(u8, defaultsFor(data, mime) orelse continue, ';');
        while (ids.next()) |raw| {
            const id = std.mem.trim(u8, raw, " \t");
            for (app_dirs) |dir| {
                const found = try findDesktopFile(arena, io, dir, id) orelse continue;
                const e = try xdgmenu.parse(arena, found.data, .{}) orelse break;
                if (!std.mem.eql(u8, e.type, "Application") or e.hidden) break;
                if (e.try_exec) |prog| if (!xdgmenu.findInPath(path, prog)) break;
                const sh = try xdgmenu.shellCommand(arena, e, found.path, target) orelse break;
                return try arena.dupe([]const u8, &.{ "/bin/sh", "-c", sh });
            }
        }
    }
    return null;
}

/// The mimeapps.list files in xdg-mime's order: in $XDG_CONFIG_HOME,
/// each of $XDG_CONFIG_DIRS, then each applications directory, a
/// DESKTOP-mimeapps.list for each of $XDG_CURRENT_DESKTOP (lowercase)
/// before mimeapps.list.
pub fn mimeappsFiles(arena: Allocator, env: *const Env, home: []const u8, app_dirs: []const []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try configDirs(arena, env, home, &dirs);
    try dirs.appendSlice(arena, app_dirs);
    return desktopFiles(arena, env, dirs.items, "mimeapps.list");
}

/// The value of `mime` in a mimeapps.list's [Default Applications].
pub fn defaultsFor(data: []const u8, mime: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Default Applications]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line[0..eq], " \t"), mime)) return line[eq + 1 ..];
    }
    return null;
}

pub const DesktopFile = struct { path: []const u8, data: []const u8 };

/// The desktop file with ID `id` under `dir`: dir/ID, or, with each '-'
/// standing for a subdirectory, dir/a/b.desktop for a-b.desktop.
pub fn findDesktopFile(arena: Allocator, io: Io, dir: []const u8, id: []const u8) !?DesktopFile {
    const p = try std.fs.path.join(arena, &.{ dir, id });
    if (Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20))) |data| {
        return .{ .path = p, .data = data };
    } else |_| {}
    var start: usize = 1;
    while (std.mem.indexOfScalarPos(u8, id, start, '-')) |dash| : (start = dash + 1) {
        const sub = try std.fs.path.join(arena, &.{ dir, id[0..dash] });
        if (try findDesktopFile(arena, io, sub, id[dash + 1 ..])) |f| return f;
    }
    return null;
}

fn usage(ctx: *Ctx, code: u8) u8 {
    ctx.print(
        \\Usage: {s} [-n] terminal [-e] [COMMAND [ARG...]]
        \\       {s} [-n] browser|files|mail [URL|DIRECTORY|ADDRESS]
        \\Run the default terminal, web browser, file manager or mail client.
        \\
        \\  -n, --dry-run     print the command instead of running it
        \\  -h, --help        display this help message
        \\  -v, --version     output version information and exit
        \\
    , .{ ctx.prog, ctx.prog });
    return code;
}

pub fn run(ctx: *Ctx, args_: []const []const u8) !u8 {
    var args = args_;
    var dry_run = false;
    // Options only before the role: the terminal's command has its own.
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        const a = args[0];
        if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return usage(ctx, 0);
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            return ctx.printVersion();
        } else {
            ctx.warn("unknown option {s}", .{a});
            return usage(ctx, 1);
        }
    }
    if (args.len == 0) return usage(ctx, 1);
    const kind = std.meta.stringToEnum(Kind, args[0]) orelse {
        ctx.warn("unknown role {s}: use terminal, browser, files or mail", .{args[0]});
        return 1;
    };
    if (kind != .terminal and args.len > 2) return usage(ctx, 1);

    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try resolve(arena, ctx.io, ctx.env, ctx.home(), kind, args[1..]) orelse {
        ctx.warn("no default {t} application and no xdg-open", .{kind});
        return 1;
    };
    if (dry_run) {
        var line: std.ArrayList(u8) = .empty;
        for (argv, 0..) |a, i| {
            if (i > 0) try line.append(arena, ' ');
            try xdgmenu.appendShellWord(arena, &line, a);
        }
        ctx.print("{s}\n", .{line.items});
        return 0;
    }
    ctx.out.flush() catch {};
    const err = std.process.replace(ctx.io, .{ .argv = argv });
    ctx.warn("cannot run {s}: {t}", .{ argv[0], err });
    return 127;
}

// ---- tests ----

const testing = std.testing;

/// A HOME with stub programs in HOME/bin, which is all of PATH.
const Fixture = struct {
    t: common.TestHome,
    arena: std.heap.ArenaAllocator,

    fn init(f: *Fixture) !void {
        try f.t.init();
        f.arena = .init(testing.allocator);
        try f.t.putDir("bin");
        const ar = f.arena.allocator();
        try f.t.env.put("PATH", try std.fmt.allocPrint(ar, "{s}/bin", .{f.t.root}));
        try f.t.env.put("XDG_DATA_DIRS", try std.fmt.allocPrint(ar, "{s}/sys", .{f.t.root}));
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.t.deinit();
    }

    fn program(f: *Fixture, name: []const u8) !void {
        const p = try std.fmt.allocPrint(f.arena.allocator(), "bin/{s}", .{name});
        try f.t.tmp.dir.writeFile(testing.io, .{ .sub_path = p, .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    }

    /// The resolved command as -n prints it.
    fn expect(f: *Fixture, expected: []const u8, kind: Kind, args: []const []const u8) !void {
        const ar = f.arena.allocator();
        const argv = try resolve(ar, testing.io, &f.t.env, f.t.root, kind, args) orelse
            return testing.expectEqualStrings(expected, "(none)");
        var line: std.ArrayList(u8) = .empty;
        for (argv, 0..) |a, i| {
            if (i > 0) try line.append(ar, ' ');
            try xdgmenu.appendShellWord(ar, &line, a);
        }
        const want = try std.mem.replaceOwned(u8, ar, expected, "@H@", f.t.root);
        try testing.expectEqualStrings(want, line.items);
    }
};

test "terminal: xdg-terminal-exec, then xdg-terminals.list, then $TERMINAL, then common terminals, then xterm" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Nothing installed: xterm, with -e only before a command.
    try f.expect("xterm", .terminal, &.{});
    try f.expect("xterm -e top -d 2", .terminal, &.{ "-e", "top", "-d", "2" });
    // Later entries of the list lose to earlier ones, whatever the
    // order they were installed in.
    try f.program("xfce4-terminal");
    try f.expect("xfce4-terminal -x vi", .terminal, &.{"vi"});
    try f.program("gnome-terminal");
    try f.expect("gnome-terminal -- vi", .terminal, &.{"vi"});
    try f.program("foot");
    try f.expect("foot vi a", .terminal, &.{ "vi", "a" });
    // $TERMINAL wins over the list, but not when it is not installed.
    try f.t.env.put("TERMINAL", "myterm --login");
    try f.expect("foot", .terminal, &.{});
    try f.program("myterm");
    try f.expect("myterm --login -e top", .terminal, &.{"top"});
    try f.expect("myterm --login", .terminal, &.{});
    // A terminal the xdg-terminals.list files name wins over $TERMINAL:
    // the first installed one, with its X-TerminalArgExec, the user's
    // list before the system's.
    try f.t.putDir("sys/applications");
    try f.t.putDir("sys/xdg-terminal-exec");
    try f.t.put("sys/applications/my-term.desktop", "[Desktop Entry]\nType=Application\nName=My Term\nExec=myterm2 --x\nX-TerminalArgExec=--\n");
    try f.t.put("sys/applications/plain.desktop", "[Desktop Entry]\nType=Application\nName=Plain\nExec=plain\n");
    try f.t.put("sys/xdg-terminal-exec/xdg-terminals.list", "plain.desktop\n");
    try f.expect("/bin/sh -c 'exec plain -e top'", .terminal, &.{"top"});
    try f.t.putDir(".config");
    try f.t.put(".config/xdg-terminals.list", "# mine\n-plain.desktop\nmissing.desktop\n+my-term.desktop:new-window\n");
    try f.expect("/bin/sh -c 'exec myterm2 --x -- top -d 2'", .terminal, &.{ "-e", "top", "-d", "2" });
    try f.expect("/bin/sh -c 'exec myterm2 --x'", .terminal, &.{});
    // xdg-terminal-exec wins over everything and takes the command as is.
    try f.program("xdg-terminal-exec");
    try f.expect("xdg-terminal-exec top -d 2", .terminal, &.{ "-e", "top", "-d", "2" });
}

test "browser, files and mail: mimeapps.list defaults, then xdg-open" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect("(none)", .browser, &.{});
    try f.program("xdg-open");
    try f.expect("xdg-open about:blank", .browser, &.{});
    try f.expect("xdg-open https://x.org", .browser, &.{"https://x.org"});
    try f.expect("xdg-open @H@", .files, &.{});
    try f.expect("xdg-open mailto:a@b.c", .mail, &.{"a@b.c"});

    try f.t.putDir("sys/applications/org");
    try f.t.putDir(".local/share/applications");
    try f.t.put("sys/applications/web.desktop", "[Desktop Entry]\nType=Application\nName=Web\nExec=web --new %u\n");
    try f.t.put("sys/applications/old.desktop", "[Desktop Entry]\nType=Application\nName=Old\nExec=old %u\n");
    try f.t.put("sys/applications/org/fm.desktop", "[Desktop Entry]\nType=Application\nName=FM\nExec=fm %F\n");
    try f.t.put("sys/applications/tui.desktop", "[Desktop Entry]\nType=Application\nName=Tui\nExec=mutt %u\nTerminal=true\n");
    try f.t.put("sys/applications/gone.desktop", "[Desktop Entry]\nType=Application\nName=Gone\nExec=gone\nTryExec=gone\n");
    // The system's list, overridden by the user's.
    try f.t.put("sys/applications/mimeapps.list",
        \\[Default Applications]
        \\x-scheme-handler/https=old.desktop
        \\inode/directory=org-fm.desktop
        \\
    );
    try f.expect("/bin/sh -c 'exec old'", .browser, &.{});
    try f.expect("/bin/sh -c 'exec fm /tmp'", .files, &.{"/tmp"});
    try f.t.putDir(".config");
    try f.t.put(".config/mimeapps.list",
        \\[Added Associations]
        \\x-scheme-handler/https=old.desktop;
        \\[Default Applications]
        \\x-scheme-handler/https=missing.desktop;gone.desktop;web.desktop;old.desktop
        \\x-scheme-handler/mailto=tui.desktop
        \\
    );
    // Uninstalled and TryExec-missing entries are skipped.
    try f.expect("/bin/sh -c 'exec web --new'", .browser, &.{});
    try f.expect("/bin/sh -c 'exec web --new '\\''https://a.b/?q=1&r'\\'''", .browser, &.{"https://a.b/?q=1&r"});
    // A Terminal=true handler runs in the default terminal.
    try f.expect("/bin/sh -c 'exec waystep-default terminal mutt mailto:x@y'", .mail, &.{"x@y"});
    // A desktop's own list comes first.
    try f.t.env.put("XDG_CURRENT_DESKTOP", "Foo:WayStep");
    try f.t.put(".config/waystep-mimeapps.list", "[Default Applications]\nx-scheme-handler/https=old.desktop\n");
    try f.expect("/bin/sh -c 'exec old'", .browser, &.{});
    // A user copy of a desktop file replaces the system's.
    try f.t.put(".local/share/applications/old.desktop", "[Desktop Entry]\nType=Application\nName=Old\nExec=newer %u\n");
    try f.expect("/bin/sh -c 'exec newer'", .browser, &.{});
}

test "run: -n prints the command; bad roles and options fail" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(0, try run(&f.t.ctx, &.{ "-n", "terminal", "-n", "1" }));
    try testing.expectEqualStrings("xterm -e -n 1\n", f.t.out.written());
    try testing.expectEqual(1, try run(&f.t.ctx, &.{"editor"}));
    try testing.expectEqual(1, try run(&f.t.ctx, &.{"-x"}));
    try testing.expectEqual(1, try run(&f.t.ctx, &.{ "-n", "browser" }));
    try testing.expect(std.mem.endsWith(u8, f.t.err.written(), "tool: no default browser application and no xdg-open\n"));
}
