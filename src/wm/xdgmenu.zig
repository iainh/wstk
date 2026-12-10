//! The applications from XDG desktop entries, for the root menu's
//! XDG_MENU entry: the Desktop Entry Specification's parsing, filtering
//! and Exec rules, the Desktop Menu Specification's data directories and
//! main categories, and an inotify watch that tells when to scan again.
//!
//! Entries come from `applications/` under $XDG_DATA_HOME, then each
//! directory of $XDG_DATA_DIRS; the first file with a desktop file ID
//! wins, so a user's copy (even a Hidden one) replaces the system's.
//! Entries are shown unless NoDisplay or Hidden is true, OnlyShowIn or
//! NotShowIn excludes $XDG_CURRENT_DESKTOP (default "waystep"), or the
//! TryExec program is missing. Each entry appears under every main
//! category it lists, Audio and Video counting as AudioVideo, or under
//! Other when it lists none.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const linux = std.os.linux;

/// The desktop name entries are filtered for when $XDG_CURRENT_DESKTOP
/// is unset.
pub const desktop_name = "waystep";

/// The menu's groups, in the order they are shown.
pub const Category = enum {
    accessories,
    development,
    education,
    games,
    graphics,
    internet,
    multimedia,
    office,
    science,
    settings,
    system,
    other,

    pub fn title(cat: Category) []const u8 {
        return switch (cat) {
            .accessories => "Accessories",
            .development => "Development",
            .education => "Education",
            .games => "Games",
            .graphics => "Graphics",
            .internet => "Internet",
            .multimedia => "Multimedia",
            .office => "Office",
            .science => "Science",
            .settings => "Settings",
            .system => "System",
            .other => "Other",
        };
    }

    /// The group of a main category from the Desktop Menu Specification.
    fn fromKey(key: []const u8) ?Category {
        const table = [_]struct { []const u8, Category }{
            .{ "AudioVideo", .multimedia }, .{ "Audio", .multimedia },
            .{ "Video", .multimedia },      .{ "Development", .development },
            .{ "Education", .education },   .{ "Game", .games },
            .{ "Graphics", .graphics },     .{ "Network", .internet },
            .{ "Office", .office },         .{ "Science", .science },
            .{ "Settings", .settings },     .{ "System", .system },
            .{ "Utility", .accessories },
        };
        for (table) |t| if (std.mem.eql(u8, key, t[0])) return t[1];
        return null;
    }
};

pub const Categories = std.EnumSet(Category);

/// The groups of a Categories value.
pub fn categoriesOf(list: []const u8) Categories {
    var set: Categories = .empty;
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |key| if (Category.fromKey(key)) |cat| set.insert(cat);
    if (set.count() == 0) set.insert(.other);
    return set;
}

/// The message locale, lang_COUNTRY.ENCODING@MODIFIER, without the
/// encoding.
pub const Locale = struct {
    lang: []const u8 = "",
    country: []const u8 = "",
    modifier: []const u8 = "",

    pub fn fromEnv(env: *const Environ.Map) Locale {
        inline for (.{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
            if (env.get(name)) |v| if (v.len > 0) return of(v);
        }
        return .{};
    }

    pub fn of(s_: []const u8) Locale {
        var s = s_;
        var out: Locale = .{};
        if (std.mem.indexOfScalar(u8, s, '@')) |at| {
            out.modifier = s[at + 1 ..];
            s = s[0..at];
        }
        if (std.mem.indexOfScalar(u8, s, '.')) |dot| s = s[0..dot];
        if (std.mem.indexOfScalar(u8, s, '_')) |us| {
            out.country = s[us + 1 ..];
            s = s[0..us];
        }
        out.lang = s;
        if (std.mem.eql(u8, s, "C") or std.mem.eql(u8, s, "POSIX")) return .{};
        return out;
    }

    /// How well a key's locale suits this one: lang_COUNTRY@MODIFIER (4),
    /// lang_COUNTRY (3), lang@MODIFIER (2), lang (1), or null when it
    /// does not match.
    fn rank(loc: Locale, key: []const u8) ?u8 {
        if (loc.lang.len == 0) return null;
        const k = of(key);
        if (!std.mem.eql(u8, k.lang, loc.lang)) return null;
        var r: u8 = 1;
        if (k.country.len > 0) {
            if (!std.mem.eql(u8, k.country, loc.country)) return null;
            r += 2;
        }
        if (k.modifier.len > 0) {
            if (!std.mem.eql(u8, k.modifier, loc.modifier)) return null;
            r += 1;
        }
        return r;
    }
};

/// The keys of a [Desktop Entry] group that the menu uses. Strings are
/// unescaped (\s, \n, \t, \r, \\); lists keep their ';' separators.
pub const DesktopEntry = struct {
    type: []const u8 = "",
    name: ?[]const u8 = null,
    name_rank: u8 = 0,
    exec: ?[]const u8 = null,
    try_exec: ?[]const u8 = null,
    path: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    categories: []const u8 = "",
    /// MimeType: the ';'-separated types the application opens.
    mime_type: []const u8 = "",
    /// X-TerminalArgExec, a terminal's option that comes before the
    /// command it runs (the default terminal specification's).
    terminal_arg_exec: ?[]const u8 = null,
    only_show_in: ?[]const u8 = null,
    not_show_in: []const u8 = "",
    terminal: bool = false,
    no_display: bool = false,
    hidden: bool = false,
};

/// Parses a desktop file's [Desktop Entry] group, allocating in `arena`.
/// Null when the file has no such group.
pub fn parse(arena: Allocator, data: []const u8, locale: Locale) !?DesktopEntry {
    var e: DesktopEntry = .{};
    var in_group = false;
    var found = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Desktop Entry]");
            if (in_group) {
                // Only the first [Desktop Entry] group counts.
                if (found) break;
                found = true;
            }
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..eq], " \t");
        const value = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        if (std.mem.startsWith(u8, key, "Name[") and std.mem.endsWith(u8, key, "]")) {
            const r = locale.rank(key[5 .. key.len - 1]) orelse continue;
            if (r > e.name_rank) {
                e.name = try unescape(arena, value);
                e.name_rank = r;
            }
            continue;
        }
        const eql = std.mem.eql;
        if (eql(u8, key, "Type")) {
            e.type = try unescape(arena, value);
        } else if (eql(u8, key, "Name")) {
            if (e.name_rank == 0) e.name = try unescape(arena, value);
        } else if (eql(u8, key, "Exec")) {
            e.exec = try unescape(arena, value);
        } else if (eql(u8, key, "TryExec")) {
            e.try_exec = try unescape(arena, value);
        } else if (eql(u8, key, "Path")) {
            e.path = try unescape(arena, value);
        } else if (eql(u8, key, "Icon")) {
            e.icon = try unescape(arena, value);
        } else if (eql(u8, key, "Categories")) {
            e.categories = try arena.dupe(u8, value);
        } else if (eql(u8, key, "MimeType")) {
            e.mime_type = try arena.dupe(u8, value);
        } else if (eql(u8, key, "X-TerminalArgExec")) {
            e.terminal_arg_exec = try unescape(arena, value);
        } else if (eql(u8, key, "OnlyShowIn")) {
            e.only_show_in = try arena.dupe(u8, value);
        } else if (eql(u8, key, "NotShowIn")) {
            e.not_show_in = try arena.dupe(u8, value);
        } else if (eql(u8, key, "Terminal")) {
            e.terminal = eql(u8, value, "true");
        } else if (eql(u8, key, "NoDisplay")) {
            e.no_display = eql(u8, value, "true");
        } else if (eql(u8, key, "Hidden")) {
            e.hidden = eql(u8, value, "true");
        }
    }
    return if (found) e else null;
}

/// A string value's escapes: \s, \n, \t, \r and \\.
fn unescape(arena: Allocator, s: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const x: ?u8 = switch (s[i + 1]) {
                's' => ' ',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                else => null,
            };
            if (x) |ch| {
                out.appendAssumeCapacity(ch);
                i += 1;
                continue;
            }
        }
        out.appendAssumeCapacity(s[i]);
    }
    return out.items;
}

fn listHas(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// Which entries the menu shows.
pub const Filter = struct {
    /// $XDG_CURRENT_DESKTOP: ':'-separated desktop names.
    desktops: []const u8 = desktop_name,
    /// $PATH, for TryExec.
    path: []const u8 = "/usr/local/bin:/usr/bin:/bin",

    pub fn fromEnv(env: *const Environ.Map) Filter {
        var f: Filter = .{};
        if (env.get("XDG_CURRENT_DESKTOP")) |d| if (d.len > 0) {
            f.desktops = d;
        };
        if (env.get("PATH")) |p| f.path = p;
        return f;
    }

    fn currentIn(f: Filter, list: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, f.desktops, ':');
        while (it.next()) |d| if (listHas(list, d)) return true;
        return false;
    }

    pub fn shows(f: Filter, e: DesktopEntry) bool {
        if (!std.mem.eql(u8, e.type, "Application")) return false;
        if (e.name == null or e.exec == null) return false;
        if (e.no_display or e.hidden) return false;
        if (e.only_show_in) |only| if (!f.currentIn(only)) return false;
        if (f.currentIn(e.not_show_in)) return false;
        if (e.try_exec) |prog| if (!findInPath(f.path, prog)) return false;
        return true;
    }
};

/// Whether `prog` runs: an absolute path that is executable, or a name
/// found on the ':'-separated `path` (TryExec's rule).
pub fn findInPath(path: []const u8, prog: []const u8) bool {
    var buf: [std.posix.PATH_MAX + 1]u8 = undefined;
    if (prog.len == 0) return false;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{prog}, 0) catch return false;
        return c.access(z.ptr, c.X_OK) == 0;
    }
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, prog }, 0) catch continue;
        if (c.access(z.ptr, c.X_OK) == 0) return true;
    }
    return false;
}

/// What runs a Terminal=true entry's command: the user's default
/// terminal (src/tools/default.zig).
pub const terminal_command = "waystep-default terminal";

/// The shell command that runs an entry: Exec split by its quoting rules,
/// with %f %F %u %U replaced by `target` (or removed without one: the
/// menu opens no files), the deprecated codes removed, %i, %c and %k
/// expanded, each argument quoted for the shell, in the default terminal
/// when Terminal is true and in the Path directory when there is one.
/// `file` is the desktop file, for %k. Null when Exec is malformed.
pub fn shellCommand(arena: Allocator, e: DesktopEntry, file: []const u8, target: ?[]const u8) !?[]u8 {
    const exec = e.exec orelse return null;
    var args: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var has = false;
    var quoted = false;
    var i: usize = 0;
    while (i < exec.len) {
        const ch = exec[i];
        i += 1;
        if (quoted) {
            if (ch == '"') {
                quoted = false;
                continue;
            }
            if (ch == '\\' and i < exec.len and std.mem.indexOfScalar(u8, "\"`$\\", exec[i]) != null) {
                try cur.append(arena, exec[i]);
                i += 1;
                continue;
            }
        } else switch (ch) {
            ' ', '\t', '\n' => {
                if (has or cur.items.len > 0) try args.append(arena, try cur.toOwnedSlice(arena));
                has = false;
                continue;
            },
            '"' => {
                quoted = true;
                has = true;
                continue;
            },
            '\\' => if (i < exec.len) {
                try cur.append(arena, exec[i]);
                i += 1;
                continue;
            },
            else => {},
        }
        if (ch != '%') {
            try cur.append(arena, ch);
            continue;
        }
        if (i >= exec.len) break;
        const code = exec[i];
        i += 1;
        switch (code) {
            '%' => try cur.append(arena, '%'),
            'c' => try cur.appendSlice(arena, e.name orelse ""),
            'k' => try cur.appendSlice(arena, file),
            // %i alone is "--icon ICON", or nothing without an icon.
            'i' => if (!quoted and !has and cur.items.len == 0 and (i >= exec.len or exec[i] == ' ')) {
                if (e.icon) |icon| if (icon.len > 0) {
                    try args.append(arena, "--icon");
                    try args.append(arena, icon);
                };
            },
            'f', 'F', 'u', 'U' => if (target) |t| try cur.appendSlice(arena, t),
            // %d %D %n %N %v %m are deprecated and others invalid: all are
            // removed.
            else => {},
        }
    }
    if (quoted) return null;
    if (has or cur.items.len > 0) try args.append(arena, try cur.toOwnedSlice(arena));
    if (args.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    if (e.path) |dir| if (dir.len > 0) {
        try out.appendSlice(arena, "cd ");
        try appendShellWord(arena, &out, dir);
        try out.appendSlice(arena, " && ");
    };
    try out.appendSlice(arena, "exec ");
    if (e.terminal) try out.appendSlice(arena, terminal_command ++ " ");
    for (args.items, 0..) |a, n| {
        if (n > 0) try out.append(arena, ' ');
        try appendShellWord(arena, &out, a);
    }
    return out.items;
}

pub fn appendShellWord(arena: Allocator, out: *std.ArrayList(u8), w: []const u8) !void {
    const safe = w.len > 0 and for (w) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_@%+=:,./-", ch) == null) break false;
    } else true;
    if (safe) return out.appendSlice(arena, w);
    try out.append(arena, '\'');
    for (w) |ch| {
        if (ch == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, ch);
    }
    try out.append(arena, '\'');
}

/// A shell command as the root menu's EXEC argument: '\' and '%' escaped
/// so the menu's command expansion (%a, %w and the like) leaves it as is.
pub fn menuCommand(arena: Allocator, sh: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(arena, sh.len);
    for (sh) |ch| {
        if (ch == '\\' or ch == '%') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    return out.items;
}

/// The `applications` directories, most important first: under
/// $XDG_DATA_HOME (default ~/.local/share), then each of $XDG_DATA_DIRS
/// (default /usr/local/share:/usr/share).
pub fn applicationDirs(arena: Allocator, env: *const Environ.Map, home: []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0 and d[0] == '/') {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ d, "applications" }));
    };
    if (dirs.items.len == 0)
        try dirs.append(arena, try std.fs.path.join(arena, &.{ home, ".local/share/applications" }));
    var data_dirs: []const u8 = "/usr/local/share:/usr/share";
    if (env.get("XDG_DATA_DIRS")) |d| if (d.len > 0) {
        data_dirs = d;
    };
    var it = std.mem.tokenizeScalar(u8, data_dirs, ':');
    while (it.next()) |d| {
        if (d[0] != '/') continue;
        try dirs.append(arena, try std.fs.path.join(arena, &.{ d, "applications" }));
    }
    return dirs.items;
}

/// An entry the menu shows.
pub const App = struct {
    name: []const u8,
    /// The root menu EXEC argument (see `menuCommand`).
    command: []const u8,
    categories: Categories,
};

/// The shown entries, sorted by name.
pub const Apps = struct {
    arena: std.heap.ArenaAllocator,
    list: []App = &.{},

    pub fn deinit(a: *Apps) void {
        a.arena.deinit();
    }
};

/// Reads the entries in `dirs` (most important first) that `filter`
/// shows.
pub fn scan(gpa: Allocator, io: Io, dirs: []const []const u8, filter: Filter, locale: Locale) !Apps {
    var apps: Apps = .{ .arena = .init(gpa) };
    errdefer apps.deinit();
    var s: Scan = .{
        .gpa = gpa,
        .io = io,
        .out = apps.arena.allocator(),
        .scratch = .init(gpa),
        .filter = filter,
        .locale = locale,
    };
    defer {
        var it = s.seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.seen.deinit(gpa);
        s.scratch.deinit();
    }
    for (dirs) |d| try s.dir(d, "", 0);
    std.mem.sort(App, s.list.items, {}, struct {
        fn f(_: void, a: App, b: App) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.f);
    apps.list = s.list.items;
    return apps;
}

const Scan = struct {
    gpa: Allocator,
    io: Io,
    out: Allocator,
    scratch: std.heap.ArenaAllocator,
    filter: Filter,
    locale: Locale,
    /// Desktop file IDs already read.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    list: std.ArrayList(App) = .empty,

    /// Subdirectories nest IDs with '-': applications/a/b.desktop is
    /// a-b.desktop.
    fn dir(s: *Scan, path: []const u8, prefix: []const u8, depth: u32) !void {
        if (depth > 8) return;
        var d = Io.Dir.cwd().openDir(s.io, path, .{ .iterate = true }) catch return;
        defer d.close(s.io);
        var it = d.iterate();
        while (it.next(s.io) catch null) |de| {
            if (de.name.len == 0 or de.name[0] == '.') continue;
            const full = try std.fs.path.join(s.gpa, &.{ path, de.name });
            defer s.gpa.free(full);
            var kind = de.kind;
            if (kind == .sym_link or kind == .unknown) {
                const st = Io.Dir.cwd().statFile(s.io, full, .{}) catch continue;
                kind = st.kind;
            }
            if (kind == .directory) {
                const sub = try std.mem.concat(s.gpa, u8, &.{ prefix, de.name, "-" });
                defer s.gpa.free(sub);
                try s.dir(full, sub, depth + 1);
            } else if (kind == .file and std.mem.endsWith(u8, de.name, ".desktop")) {
                const id = try std.mem.concat(s.gpa, u8, &.{ prefix, de.name });
                const gop = s.seen.getOrPut(s.gpa, id) catch |err| {
                    s.gpa.free(id);
                    return err;
                };
                if (gop.found_existing) {
                    s.gpa.free(id);
                    continue;
                }
                try s.file(full);
            }
        }
    }

    fn file(s: *Scan, path: []const u8) !void {
        defer _ = s.scratch.reset(.retain_capacity);
        const arena = s.scratch.allocator();
        const data = Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(1 << 20)) catch return;
        const e = (try parse(arena, data, s.locale)) orelse return;
        if (!s.filter.shows(e)) return;
        const sh = (try shellCommand(arena, e, path, null)) orelse return;
        try s.list.append(s.out, .{
            .name = try s.out.dupe(u8, e.name.?),
            .command = try menuCommand(s.out, sh),
            .categories = categoriesOf(e.categories),
        });
    }
};

/// Tells when the application directories change: an inotify instance
/// watching each directory (and subdirectory) that exists, or the nearest
/// existing directory above one that does not yet.
pub const Watcher = struct {
    fd: i32 = -1,

    pub fn deinit(w: *Watcher) void {
        if (w.fd >= 0) _ = linux.close(w.fd);
        w.fd = -1;
    }

    /// Whether anything changed since `arm`, draining the queue. Always
    /// true when there is no watch.
    pub fn changed(w: *Watcher) bool {
        if (w.fd < 0) return true;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var any = false;
        while (true) {
            const rc = linux.read(w.fd, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            any = true;
        }
        return any;
    }

    /// Watches `dirs` afresh.
    pub fn arm(w: *Watcher, gpa: Allocator, io: Io, dirs: []const []const u8) void {
        w.deinit();
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        w.fd = @intCast(rc);
        for (dirs) |d| {
            if (w.watchTree(gpa, io, d, 0)) continue;
            // Not there yet: watch for it, or a directory above it, being
            // created.
            var parent = std.fs.path.dirname(d);
            while (parent) |p| : (parent = std.fs.path.dirname(p)) {
                if (w.add(gpa, p, linux.IN.CREATE | linux.IN.MOVED_TO)) break;
            }
        }
    }

    const tree_mask = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
        linux.IN.CLOSE_WRITE | linux.IN.ATTRIB | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;

    fn add(w: *Watcher, gpa: Allocator, path: []const u8, mask: u32) bool {
        const z = gpa.dupeSentinel(u8, path, 0) catch return false;
        defer gpa.free(z);
        return linux.errno(linux.inotify_add_watch(w.fd, z.ptr, mask | linux.IN.ONLYDIR)) == .SUCCESS;
    }

    fn watchTree(w: *Watcher, gpa: Allocator, io: Io, path: []const u8, depth: u32) bool {
        if (depth > 8 or !w.add(gpa, path, tree_mask)) return false;
        var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return true;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |de| {
            if (de.kind != .directory or de.name[0] == '.') continue;
            const full = std.fs.path.join(gpa, &.{ path, de.name }) catch continue;
            defer gpa.free(full);
            _ = w.watchTree(gpa, io, full, depth + 1);
        }
        return true;
    }
};

// ---- tests ----

const testing = std.testing;
const fixtures = "xdgmenu-testdata/applications/";

fn fixture(comptime name: []const u8) []const u8 {
    return @embedFile(fixtures ++ name);
}

fn parseFixture(arena: Allocator, comptime name: []const u8, locale: Locale) !DesktopEntry {
    return (try parse(arena, fixture(name), locale)).?;
}

test "locale matching picks the most specific Name" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const names = .{
        .{ "C", "Text Editor" },
        .{ "de_AT.UTF-8", "Texteditor" },
        .{ "de_DE.UTF-8", "Texteditor (Deutschland)" },
        .{ "sr_RS@latin", "Uređivač teksta" },
        .{ "sr_RS", "Уређивач текста" },
        .{ "fr_FR", "Text Editor" },
    };
    inline for (names) |n| {
        const e = try parseFixture(ar, "editor.desktop", .of(n[0]));
        try testing.expectEqualStrings(n[1], e.name.?);
    }
}

test "parse reads only the Desktop Entry group and unescapes strings" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const e = try parseFixture(ar, "editor.desktop", .{});
    try testing.expectEqualStrings("Application", e.type);
    // The [Desktop Action new-window] group's Exec is not the entry's.
    try testing.expectEqualStrings("xdgmark editor %F", e.exec.?);
    try testing.expectEqualStrings("accessories-text-editor", e.icon.?);
    try testing.expect(categoriesOf(e.categories).eql(.initOne(.accessories)));
    try testing.expectEqual(@as(?DesktopEntry, null), try parse(ar, "[Other]\nName=x\n", .{}));
    const s = (try parse(ar, "[Desktop Entry]\nName = A\\sb\\\\c\\;\n", .{})).?;
    try testing.expectEqualStrings("A b\\c\\;", s.name.?);
}

test "categories group by main category" {
    try testing.expect(categoriesOf("Audio;Video;AudioVideo;Player;").eql(.initOne(.multimedia)));
    var both: Categories = .empty;
    both.insert(.development);
    both.insert(.graphics);
    try testing.expect(categoriesOf("Graphics;Development;IDE").eql(both));
    try testing.expect(categoriesOf("").eql(.initOne(.other)));
    try testing.expect(categoriesOf("X-Custom;Viewer;").eql(.initOne(.other)));
}

test "filter honours Type, NoDisplay, Hidden, OnlyShowIn, NotShowIn and TryExec" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const f: Filter = .{ .desktops = "waystep", .path = "/nonexistent:/bin:/usr/bin" };
    const cases = .{
        .{ "editor.desktop", true },
        .{ "hidden.desktop", false },
        .{ "nodisplay.desktop", false },
        .{ "kde-only.desktop", false },
        .{ "waystep-only.desktop", true },
        .{ "not-waystep.desktop", false },
        .{ "tryexec-missing.desktop", false },
        .{ "tryexec-sh.desktop", true },
        .{ "link.desktop", false },
        .{ "noexec.desktop", false },
    };
    inline for (cases) |cs| {
        const e = try parseFixture(ar, cs[0], .{});
        testing.expectEqual(cs[1], f.shows(e)) catch |err| {
            std.debug.print("{s}\n", .{cs[0]});
            return err;
        };
    }
    // Any desktop in the ':'-list counts.
    const kde: Filter = .{ .desktops = "foo:KDE", .path = "" };
    try testing.expect(kde.shows(try parseFixture(ar, "kde-only.desktop", .{})));
    try testing.expect(!kde.shows(try parseFixture(ar, "waystep-only.desktop", .{})));
}

test "Exec field codes, quoting and Terminal" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const cases = .{
        .{ "editor.desktop", "exec xdgmark editor" },
        .{ "browser.desktop", "exec xdgmark browser --new-window" },
        // Quoted arguments with \" \$ \\ escapes and a literal %%.
        .{ "quoting.desktop", "exec xdgmark quoting 'a b' 'say \"hi\"' '$HOME' 'back\\slash' 100% 'it'\\''s'" },
        // %i, %c and %k.
        .{ "codes.desktop", "exec xdgmark codes --icon utilities-terminal 'Codes App' /x/codes.desktop" },
        .{ "terminal.desktop", "cd /tmp && exec waystep-default terminal top -d 2" },
    };
    inline for (cases) |cs| {
        const e = try parseFixture(ar, cs[0], .{});
        try testing.expectEqualStrings(cs[1], (try shellCommand(ar, e, "/x/" ++ cs[0], null)).?);
    }
    // Unterminated quote, and Exec with only field codes.
    try testing.expect(try shellCommand(ar, .{ .exec = "foo \"bar" }, "", null) == null);
    try testing.expect(try shellCommand(ar, .{ .exec = "%U" }, "", null) == null);
    // %i without an icon is nothing; the menu's expansion sees no codes.
    try testing.expectEqualStrings("exec app", (try shellCommand(ar, .{ .exec = "app %i %u" }, "", null)).?);
    // A target fills %f %F %u %U, alone or inside an argument.
    try testing.expectEqualStrings("exec app 'a b' '--url=a b'", (try shellCommand(ar, .{ .exec = "app %F --url=%u" }, "", "a b")).?);
    try testing.expectEqualStrings("exec printf 100\\% '\\\\n'", try menuCommand(ar, "exec printf 100% '\\n'"));
}

test "scan applies precedence, subdirectory IDs, filtering and sorting" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];

    // home: the user's copies; sys: the system's.
    try tmp.dir.createDirPath(io, "home/applications");
    try tmp.dir.createDirPath(io, "sys/applications/vendor");
    const sys = [_]struct { []const u8, []const u8 }{
        .{ "editor.desktop", fixture("editor.desktop") },
        .{ "browser.desktop", fixture("browser.desktop") },
        .{ "player.desktop", fixture("player.desktop") },
        .{ "hidden.desktop", fixture("hidden.desktop") },
        .{ "kde-only.desktop", fixture("kde-only.desktop") },
        .{ "vendor/game.desktop", fixture("vendor/game.desktop") },
        .{ "notes.txt", "[Desktop Entry]\nType=Application\nName=Not a desktop file\nExec=x\n" },
    };
    for (sys) |f| {
        const p = try std.mem.concat(gpa, u8, &.{ "sys/applications/", f[0] });
        defer gpa.free(p);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = f[1] });
    }
    // The user's editor.desktop replaces the system's; their Hidden
    // browser.desktop removes it; vendor-game.desktop is the ID of
    // vendor/game.desktop, so this one wins over it.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/applications/editor.desktop", .data = "[Desktop Entry]\nType=Application\nName=My Editor\nExec=myedit %f\nCategories=Development;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/applications/browser.desktop", .data = "[Desktop Entry]\nHidden=true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/applications/vendor-game.desktop", .data = "[Desktop Entry]\nType=Application\nName=user game\nExec=mygame\nCategories=Game;\n" });

    const home_apps = try std.fs.path.join(gpa, &.{ root, "home/applications" });
    defer gpa.free(home_apps);
    const sys_apps = try std.fs.path.join(gpa, &.{ root, "sys/applications" });
    defer gpa.free(sys_apps);
    var apps = try scan(gpa, io, &.{ home_apps, "/nonexistent/applications", sys_apps }, .{ .desktops = "waystep", .path = "" }, .{});
    defer apps.deinit();

    try testing.expectEqual(@as(usize, 3), apps.list.len);
    try testing.expectEqualStrings("Media Player", apps.list[0].name);
    try testing.expect(apps.list[0].categories.eql(.initOne(.multimedia)));
    try testing.expectEqualStrings("My Editor", apps.list[1].name);
    try testing.expectEqualStrings("exec myedit", apps.list[1].command);
    try testing.expect(apps.list[1].categories.eql(.initOne(.development)));
    // Sorting ignores case.
    try testing.expectEqualStrings("user game", apps.list[2].name);
}

test "applicationDirs follows XDG_DATA_HOME and XDG_DATA_DIRS" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const defaults = try applicationDirs(ar, &env, "/home/u");
    try testing.expectEqual(@as(usize, 3), defaults.len);
    try testing.expectEqualStrings("/home/u/.local/share/applications", defaults[0]);
    try testing.expectEqualStrings("/usr/share/applications", defaults[2]);
    try env.put("XDG_DATA_HOME", "/data");
    try env.put("XDG_DATA_DIRS", "/a:relative:/b/");
    const set = try applicationDirs(ar, &env, "/home/u");
    try testing.expectEqual(@as(usize, 3), set.len);
    try testing.expectEqualStrings("/data/applications", set[0]);
    try testing.expectEqualStrings("/a/applications", set[1]);
    try testing.expectEqualStrings("/b/applications", set[2]);
}

test "watcher sees entries added and removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "share/applications/sub");
    const apps = try std.fs.path.join(gpa, &.{ root, "share/applications" });
    defer gpa.free(apps);
    const missing = try std.fs.path.join(gpa, &.{ root, "home/.local/share/applications" });
    defer gpa.free(missing);
    try tmp.dir.createDirPath(io, "home");

    var w: Watcher = .{};
    defer w.deinit();
    w.arm(gpa, io, &.{ missing, apps });
    try testing.expect(w.fd >= 0);
    try testing.expect(!w.changed());
    try tmp.dir.writeFile(io, .{ .sub_path = "share/applications/sub/a.desktop", .data = "" });
    try testing.expect(w.changed());
    try testing.expect(!w.changed());
    try tmp.dir.deleteFile(io, "share/applications/sub/a.desktop");
    try testing.expect(w.changed());
    // The missing directory appearing counts too, though its parent was
    // missing as well.
    try tmp.dir.createDirPath(io, "home/.local/share/applications");
    try testing.expect(w.changed());
}
