//! Thumbnails of pictures, made on a worker thread so a folder of large
//! pictures does not stall the program, and kept where the freedesktop
//! thumbnail specification keeps them, shared with other programs:
//! $XDG_CACHE_HOME/thumbnails/SIZE, named by the MD5 of the file's URI,
//! with the URI and the file's modification time in the PNG. A cached
//! thumbnail older than its file is made again.

const std = @import("std");
const c = @import("c");
const raster = @import("../raster.zig");
const Image = raster.Image;

const gpa = std.heap.c_allocator;

/// The specification's sizes: a thumbnail fits a square this many pixels
/// wide.
pub const Size = enum(u32) {
    normal = 128,
    large = 256,
    x_large = 512,
    xx_large = 1024,

    fn dirName(s: Size) []const u8 {
        return switch (s) {
            .normal => "normal",
            .large => "large",
            .x_large => "x-large",
            .xx_large => "xx-large",
        };
    }
};

/// Loads `path` to fit a square `max` pixels wide; null when it cannot.
pub const Load = *const fn (path: [:0]const u8, max: u32) ?*Image;
/// Turns a thumbnail into what the program shows, on the worker thread,
/// such as a crop to the shape of its tiles. Takes `img` over.
pub const Finish = *const fn (img: *Image) ?*Image;

pub const Options = struct {
    size: Size = .normal,
    /// How a picture is loaded: by default with `raster`.
    load: Load = loadFit,
    finish: ?Finish = null,
};

const State = enum { queued, ready, failed };
const Item = struct { state: State = .queued, image: ?*Image = null, mtime: ?i64 = null };

pub const Thumbs = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    /// Every picture asked for, by path (owned). Images stay until deinit.
    items: std.StringHashMapUnmanaged(Item) = .empty,
    /// Paths still to make, as keys of `items`; the last is made first,
    /// so the pictures shown most recently come before ones scrolled
    /// away from.
    queue: std.ArrayList([]const u8) = .empty,
    /// Written when a thumbnail is ready.
    wake_fd: i32,
    /// The cache; null keeps nothing.
    dir: ?[:0]u8,
    opts: Options,
    thread: ?std.Thread = null,
    quit: bool = false,

    pub fn init(t: *Thumbs, wake_fd: i32, env: *const std.process.Environ.Map, home: []const u8, opts: Options) void {
        t.* = .{ .wake_fd = wake_fd, .dir = cacheDir(env, home, opts.size), .opts = opts };
        _ = c.pthread_mutex_init(&t.mutex, null);
        _ = c.pthread_cond_init(&t.cond, null);
        if (t.dir) |d| {
            makePath(d);
            _ = c.chmod(d.ptr, 0o700);
        }
    }

    pub fn deinit(t: *Thumbs) void {
        _ = c.pthread_mutex_lock(&t.mutex);
        t.quit = true;
        _ = c.pthread_cond_signal(&t.cond);
        _ = c.pthread_mutex_unlock(&t.mutex);
        if (t.thread) |th| th.join();
        var it = t.items.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            if (e.value_ptr.image) |img| img.release();
        }
        t.items.deinit(gpa);
        t.queue.deinit(gpa);
        if (t.dir) |d| gpa.free(d);
    }

    /// The thumbnail of `path` once it is made; until then null, and it
    /// is made next. `mtime` is the file's modification time as the
    /// caller last saw it: when it changes, the thumbnail is made again,
    /// and the old one is shown meanwhile. Null when the caller does not
    /// follow changes. The image stays valid until deinit.
    pub fn get(t: *Thumbs, path: []const u8, mtime: ?i64) ?*Image {
        _ = c.pthread_mutex_lock(&t.mutex);
        defer _ = c.pthread_mutex_unlock(&t.mutex);
        if (t.items.getEntry(path)) |e| {
            const item = e.value_ptr;
            if (item.state == .queued) {
                // Asked for again: make it sooner.
                for (t.queue.items, 0..) |q, i| if (q.ptr == e.key_ptr.ptr) {
                    _ = t.queue.orderedRemove(i);
                    t.queue.append(gpa, q) catch {};
                    break;
                };
            } else if (item.mtime != mtime) {
                // Changed since: make it again.
                item.* = .{ .mtime = mtime, .image = item.image };
                t.queue.append(gpa, e.key_ptr.*) catch {};
                _ = c.pthread_cond_signal(&t.cond);
            }
            return item.image;
        }
        const key = gpa.dupe(u8, path) catch return null;
        t.items.put(gpa, key, .{ .mtime = mtime }) catch {
            gpa.free(key);
            return null;
        };
        t.queue.append(gpa, key) catch {};
        if (t.thread == null) t.thread = std.Thread.spawn(.{}, work, .{t}) catch null;
        _ = c.pthread_cond_signal(&t.cond);
        return null;
    }

    /// Whether making `path`'s thumbnail failed, so it shows no picture.
    pub fn failed(t: *Thumbs, path: []const u8) bool {
        _ = c.pthread_mutex_lock(&t.mutex);
        defer _ = c.pthread_mutex_unlock(&t.mutex);
        const item = t.items.get(path) orelse return false;
        return item.state == .failed;
    }

    fn work(t: *Thumbs) void {
        while (true) {
            _ = c.pthread_mutex_lock(&t.mutex);
            while (!t.quit and t.queue.items.len == 0) _ = c.pthread_cond_wait(&t.cond, &t.mutex);
            if (t.quit) {
                _ = c.pthread_mutex_unlock(&t.mutex);
                return;
            }
            // Keys are never removed before deinit, so the path stays.
            const path = t.queue.pop().?;
            const mtime = t.items.get(path).?.mtime;
            _ = c.pthread_mutex_unlock(&t.mutex);

            const img = t.make(path);

            _ = c.pthread_mutex_lock(&t.mutex);
            const item = t.items.getPtr(path).?;
            if (item.mtime == mtime) {
                // An older image stays valid: the program may be drawing it.
                if (img != null) item.image = img;
                item.state = if (img != null) .ready else .failed;
            } else if (img) |i| i.release();
            _ = c.pthread_mutex_unlock(&t.mutex);
            const one: u64 = 1;
            _ = c.write(t.wake_fd, &one, 8);
        }
    }

    fn make(t: *Thumbs, path: []const u8) ?*Image {
        const img = t.makeCached(path) orelse return null;
        const finish = t.opts.finish orelse return img;
        return finish(img);
    }

    fn makeCached(t: *Thumbs, path: []const u8) ?*Image {
        const pz = gpa.dupeSentinel(u8, path, 0) catch return null;
        defer gpa.free(pz);
        const max = @intFromEnum(t.opts.size);
        var st: c.struct_stat = undefined;
        if (c.stat(pz.ptr, &st) != 0) return null;
        const dir = t.dir orelse return t.opts.load(pz, max);
        // Thumbnails of thumbnails are not kept.
        if (std.mem.startsWith(u8, path, dir)) return t.opts.load(pz, max);

        var ubuf: std.Io.Writer.Allocating = .init(gpa);
        defer ubuf.deinit();
        writeUri(&ubuf.writer, path) catch return null;
        ubuf.writer.writeByte(0) catch return null;
        const uri = ubuf.written();
        const cached = cachePath(dir, uri[0 .. uri.len - 1]) catch return null;
        defer gpa.free(cached);
        var cst: c.struct_stat = undefined;
        if (c.stat(cached.ptr, &cst) == 0 and cst.st_mtim.tv_sec >= st.st_mtim.tv_sec) {
            if (raster.loadImage(gpa, cached, .{ .png_screen_gamma = 2.2 })) |img| return img else |_| {}
        }

        const img = t.opts.load(pz, max) orelse return null;
        var mbuf: [24]u8 = undefined;
        const mt = std.fmt.bufPrintSentinel(&mbuf, "{d}", .{st.st_mtim.tv_sec}, 0) catch return img;
        const tmp = std.fmt.allocPrintSentinel(gpa, "{s}.{d}.tmp", .{ cached, c.getpid() }, 0) catch return img;
        defer gpa.free(tmp);
        const text = [_][2][*:0]const u8{ .{ "Thumb::URI", @ptrCast(uri.ptr) }, .{ "Thumb::MTime", mt.ptr } };
        if (!raster.savePngText(img, tmp, &text) or c.rename(tmp.ptr, cached.ptr) != 0) _ = c.unlink(tmp.ptr);
        return img;
    }
};

/// `path` loaded with `raster` and scaled down, when it is larger, to fit
/// a square `max` pixels wide.
pub fn loadFit(path: [:0]const u8, max: u32) ?*Image {
    const img = raster.loadImage(gpa, path, .{}) catch return null;
    if (img.width <= max and img.height <= max) return img;
    defer img.release();
    const size = fit(img.width, img.height, max);
    return raster.smoothScaleImage(img, size[0], size[1], .mitchell) catch null;
}

/// A w x h picture's size scaled to fit a square `max` pixels wide.
fn fit(w: u32, h: u32, max: u32) [2]u32 {
    if (w >= h) return .{ max, @intCast(@max(1, (@as(u64, h) * max + w / 2) / w)) };
    return .{ @intCast(@max(1, (@as(u64, w) * max + h / 2) / h)), max };
}

/// The cache for thumbnails of `size`: $XDG_CACHE_HOME/thumbnails/SIZE,
/// else under ~/.cache; null without a home. The caller frees it.
fn cacheDir(env: *const std.process.Environ.Map, home: []const u8, size: Size) ?[:0]u8 {
    if (env.get("XDG_CACHE_HOME")) |d| if (d.len > 0 and d[0] == '/')
        return std.fmt.allocPrintSentinel(gpa, "{s}/thumbnails/{s}", .{ d, size.dirName() }, 0) catch null;
    if (home.len == 0) return null;
    return std.fmt.allocPrintSentinel(gpa, "{s}/.cache/thumbnails/{s}", .{ home, size.dirName() }, 0) catch null;
}

/// The file: URI of an absolute path, escaped as the specification asks.
fn writeUri(w: *std.Io.Writer, path: []const u8) !void {
    try w.writeAll("file://");
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~/", ch) != null) {
            try w.writeByte(ch);
        } else try w.print("%{X:0>2}", .{ch});
    }
}

/// `dir`/<md5 of the URI>.png. The caller frees it.
fn cachePath(dir: []const u8, uri: []const u8) ![:0]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(uri, &digest, .{});
    return std.fmt.allocPrintSentinel(gpa, "{s}/{x}.png", .{ dir, &digest }, 0);
}

/// mkdir -p.
fn makePath(dir: [:0]u8) void {
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i < dir.len and dir[i] != '/') continue;
        const saved = dir[i];
        dir[i] = 0;
        _ = c.mkdir(dir.ptr, 0o755);
        dir[i] = saved;
    }
}

test "thumbnails are named as the specification's example names them" {
    // https://specifications.freedesktop.org/thumbnail-spec/latest/thumbsave.html
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeUri(&buf.writer, "/home/jens/photos/me.png");
    try std.testing.expectEqualStrings("file:///home/jens/photos/me.png", buf.written());
    const p = try cachePath("/c", buf.written());
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/c/c6ee772d9e49320e97ec29a7eb5b1697.png", p);

    buf.clearRetainingCapacity();
    try writeUri(&buf.writer, "/a b/é%");
    try std.testing.expectEqualStrings("file:///a%20b/%C3%A9%25", buf.written());
}

test "a thumbnail is made on the worker, cached with its URI and time, and read back from the cache" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = rbuf[0..try tmp.dir.realPath(testing.io, &rbuf)];
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", root);

    const pic = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/wide pic.png", .{root}, 0);
    defer testing.allocator.free(pic);
    const src = try Image.create(gpa, 400, 100, false);
    defer src.release();
    try testing.expect(raster.savePng(src, pic));

    var fds: [2]i32 = undefined;
    try testing.expectEqual(0, c.pipe2(&fds, c.O_CLOEXEC));
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    for (0..2) |round| {
        var t: Thumbs = undefined;
        t.init(fds[1], &env, "", .{});
        defer t.deinit();
        try testing.expectEqual(null, t.get(pic, null));
        var one: u64 = 0;
        _ = c.read(fds[0], &one, 8);
        const img = t.get(pic, null) orelse return error.NoThumbnail;
        try testing.expectEqual([2]u32{ 128, 32 }, [2]u32{ img.width, img.height });
        if (round == 1) break;

        var dir = try tmp.dir.openDir(testing.io, "thumbnails/normal", .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        const entry = (try it.next(testing.io)) orelse return error.NotCached;
        const data = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .unlimited);
        defer testing.allocator.free(data);
        const uri = try std.fmt.allocPrint(testing.allocator, "Thumb::URI\x00file://{s}/wide%20pic.png", .{root});
        defer testing.allocator.free(uri);
        try testing.expect(std.mem.indexOf(u8, data, uri) != null);
        try testing.expect(std.mem.indexOf(u8, data, "Thumb::MTime\x00") != null);
        // The second round must read this file: make the picture unreadable.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "wide pic.png", .data = "", .flags = .{} });
        _ = c.utimensat(c.AT_FDCWD, pic.ptr, &[2]c.struct_timespec{ .{ .tv_sec = 1, .tv_nsec = 0 }, .{ .tv_sec = 1, .tv_nsec = 0 } }, 0);
    }
}

test "a picture is scaled to fit, its longer side the size" {
    try std.testing.expectEqual([2]u32{ 256, 144 }, fit(1920, 1080, 256));
    try std.testing.expectEqual([2]u32{ 72, 128 }, fit(1080, 1920, 128));
    try std.testing.expectEqual([2]u32{ 512, 1 }, fit(4000, 1, 512));
}
