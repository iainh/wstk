//! XPM loading as libwraster does it: libXpm 3.5's parser (parse.c and
//! data.c, reading a file as a stdio stream or a C string array) followed
//! by wrlib's load_xpm.c colour conversion. The result is always RGBA.
//!
//! wrlib's colour rules: the first colour key present among c, g, g4, m
//! and s is used; a value starting with "None" (case-sensitive) is
//! transparent; a value XParseColor rejects (including "none") and a
//! colour without keys become opaque #bebebe. A pixel whose characters
//! match no colour fails the whole load. XPM1 files are not supported.

const std = @import("std");
const image_mod = @import("image.zig");
const color = @import("color.zig");
const Image = image_mod.Image;

pub const Error = error{ BadImageFile, OutOfMemory, InvalidSize };

const EOF: i32 = -1;
const BUFSIZ = 8192;

const DataType = struct { name: []const u8, bcmt: []const u8, ecmt: []const u8, bos: u8, eos: u8 };
const data_types = [_]DataType{
    .{ .name = "", .bcmt = "!", .ecmt = "\n", .bos = 0, .eos = '\n' },
    .{ .name = "C", .bcmt = "/*", .ecmt = "*/", .bos = '"', .eos = '"' },
    .{ .name = "Lisp", .bcmt = ";", .ecmt = "\n", .bos = '"', .eos = '"' },
};

fn isSpace(c: i32) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// libXpm's xpmData: a stdio stream over a file's bytes, or a C string
/// array (XpmCreateXpmImageFromData).
const Data = struct {
    // stream mode
    buf: []const u8 = "",
    pos: usize = 0,
    pushback: std.ArrayList(u8) = .empty,
    // array mode
    lines: ?[]const []const u8 = null,
    line: usize = 0,
    col: usize = 0,

    bos: u8 = 0,
    eos: u8 = 0,
    bcmt: ?[]const u8 = null,
    ecmt: ?[]const u8 = null,
    gpa: std.mem.Allocator,

    fn isFile(self: *const Data) bool {
        return self.lines == null;
    }

    fn cur(self: *const Data) []const u8 {
        const lines = self.lines.?;
        return if (self.line < lines.len) lines[self.line] else "";
    }

    /// xpmGetC: getc on a stream, *cptr++ on an array (0 past the end).
    fn getc(self: *Data) i32 {
        if (self.lines != null) {
            const s = self.cur();
            defer self.col += 1;
            return if (self.col < s.len) s[self.col] else 0;
        }
        if (self.pushback.pop()) |c| return c;
        if (self.pos >= self.buf.len) return EOF;
        defer self.pos += 1;
        return self.buf[self.pos];
    }

    fn ungetc(self: *Data, c: i32) void {
        if (c == EOF) return;
        self.pushback.append(self.gpa, @truncate(@as(u32, @bitCast(c)))) catch {};
    }

    /// ParseComment for a stream. The opening character has been read.
    fn parseComment(self: *Data) void {
        const bcmt = self.bcmt.?;
        const ecmt = self.ecmt.?;
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(self.gpa);
        var c: i32 = undefined;
        var s2: usize = 0;
        while (true) {
            c = self.getc();
            read.append(self.gpa, @truncate(@as(u32, @bitCast(c)))) catch return;
            s2 += 1;
            if (!(s2 < bcmt.len and c == bcmt[s2] and c != EOF)) break;
        }
        if (s2 < bcmt.len) {
            // Not a comment: put the characters back, last first.
            var i = read.items.len;
            while (i > 0) {
                i -= 1;
                self.ungetc(read.items[i]);
            }
            return;
        }
        var last: u8 = read.items[read.items.len - 1];
        while (true) {
            while (last != ecmt[0] and c != EOF) {
                c = self.getc();
                last = @truncate(@as(u32, @bitCast(c)));
            }
            s2 = 0;
            while (true) {
                c = self.getc();
                last = @truncate(@as(u32, @bitCast(c)));
                s2 += 1;
                if (!(s2 < ecmt.len and c == ecmt[s2] and c != EOF)) break;
            }
            if (s2 >= ecmt.len) {
                self.ungetc(last);
                return;
            }
            if (c == EOF) return;
        }
    }

    /// xpmNextString.
    fn nextString(self: *Data) bool {
        if (self.lines != null) {
            self.line += 1;
            self.col = 0;
            return true;
        }
        var c: i32 = undefined;
        if (self.eos != 0) {
            while (true) {
                c = self.getc();
                if (c == self.eos or c == EOF) break;
            }
            if (c == EOF) return false;
        }
        if (self.bos != 0) {
            while (true) {
                c = self.getc();
                if (c == self.bos or c == EOF) break;
                if (self.bcmt) |b| if (c == b[0]) self.parseComment();
            }
        } else if (self.bcmt) |b| {
            while (true) {
                c = self.getc();
                if (c != b[0]) break;
                self.parseComment();
            }
            self.ungetc(c);
        }
        return true;
    }

    /// xpmNextWord. Returns the word in out[0..n].
    fn nextWord(self: *Data, out: []u8) usize {
        var n: usize = 0;
        if (self.lines != null) {
            const s = self.cur();
            while (self.col < s.len and isSpace(s[self.col])) self.col += 1;
            while (self.col < s.len and !isSpace(s[self.col]) and n < out.len) : (self.col += 1) {
                out[n] = s[self.col];
                n += 1;
            }
            return n;
        }
        var c: i32 = undefined;
        while (true) {
            c = self.getc();
            if (!(c != EOF and isSpace(c) and c != self.eos)) break;
        }
        while (!isSpace(c) and c != self.eos and c != EOF and n < out.len) {
            out[n] = @intCast(c);
            n += 1;
            c = self.getc();
        }
        self.ungetc(c);
        return n;
    }

    fn nextUI(self: *Data, word: []u8) ?u32 {
        const l = self.nextWord(word);
        return atoui(word[0..l]);
    }
};

/// xpmatoui: all digits, at least one (wrapping like unsigned int).
fn atoui(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    var n: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = n *% 10 +% (ch - '0');
    }
    return n;
}

/// xpmParseHeader for a stream.
fn parseHeader(d: *Data, word: []u8) Error!void {
    d.bos = 0;
    d.eos = '\n';
    d.bcmt = null;
    d.ecmt = null;
    var l = d.nextWord(word);
    if (std.mem.eql(u8, word[0..l], "#define")) return error.BadImageFile; // XPM1
    l = d.nextWord(word);
    var n: usize = 0;
    if (std.mem.eql(u8, word[0..l], "XPM")) {
        n = 1;
    } else if (std.mem.eql(u8, word[0..l], "XPM2")) {
        l = d.nextWord(word);
        // strncmp(type, buf, l): the word only has to be a prefix.
        while (n < data_types.len and !std.mem.startsWith(u8, data_types[n].name, word[0..l])) n += 1;
        if (n == data_types.len) return error.BadImageFile;
    } else return error.BadImageFile;
    const t = data_types[n];
    d.bcmt = t.bcmt;
    d.ecmt = t.ecmt;
    if (n == 0) {
        _ = d.nextString();
        d.bos = t.bos;
        d.eos = t.eos;
    } else {
        d.bos = t.bos;
        d.eos = 0;
        _ = d.nextString();
        d.eos = t.eos;
    }
}

const XpmColor = struct {
    string: []u8,
    /// symbolic, m, g4, g, c
    keys: [5]?[]u8 = .{ null, null, null, null, null },
};

const color_keys = [_][]const u8{ "s", "m", "g4", "g", "c" };

const Parsed = struct { width: u32, height: u32, colors: []XpmColor, pixels: []u32 };

/// xpmParseData (XPM 2 and 3). Allocates from an arena.
fn parseData(a: std.mem.Allocator, d: *Data) Error!Parsed {
    const word = try a.alloc(u8, BUFSIZ);
    if (d.isFile()) try parseHeader(d, word);

    const width = d.nextUI(word) orelse return error.BadImageFile;
    const height = d.nextUI(word) orelse return error.BadImageFile;
    const ncolors = d.nextUI(word) orelse return error.BadImageFile;
    const cpp = d.nextUI(word) orelse return error.BadImageFile;
    // Optional hotspot and XPMEXT words; their values are not used.
    var l = d.nextWord(word);
    if (l != 0 and !std.mem.eql(u8, word[0..l], "XPMEXT")) {
        _ = d.nextWord(word);
        l = d.nextWord(word);
    }

    // xpmParseColors
    if (cpp >= std.math.maxInt(u32) - 1) return error.OutOfMemory;
    if (ncolors > 1 << 20) return error.OutOfMemory;
    const colors = try a.alloc(XpmColor, ncolors);
    var curbuf: std.ArrayList(u8) = .empty;
    for (colors) |*col| {
        _ = d.nextString();
        col.* = .{ .string = try a.alloc(u8, cpp) };
        for (col.string) |*ch| {
            const c = d.getc();
            if (c < 0) return error.BadImageFile;
            ch.* = @intCast(c);
        }
        var curkey: usize = 0;
        var lastwaskey = false;
        curbuf.clearRetainingCapacity();
        var key: usize = color_keys.len;
        while (true) {
            l = d.nextWord(word);
            if (l == 0) break;
            const w = word[0..l];
            if (!lastwaskey) {
                key = 0;
                while (key < color_keys.len and !std.mem.eql(u8, color_keys[key], w)) key += 1;
            }
            if (!lastwaskey and key < color_keys.len) {
                if (curkey != 0) col.keys[curkey - 1] = try a.dupe(u8, curbuf.items);
                curkey = key + 1;
                curbuf.clearRetainingCapacity();
                lastwaskey = true;
            } else {
                if (curkey == 0) return error.BadImageFile;
                if (!lastwaskey) try curbuf.append(a, ' ');
                try curbuf.appendSlice(a, w);
                if (curbuf.items.len >= BUFSIZ) return error.BadImageFile;
                lastwaskey = false;
            }
        }
        if (curkey == 0) return error.BadImageFile;
        col.keys[curkey - 1] = try a.dupe(u8, curbuf.items);
    }

    // ParsePixels
    if ((width == 0) != (height == 0)) return error.BadImageFile;
    if (width > 20000 or height > 20000) return error.OutOfMemory;
    const pixels = try a.alloc(u32, @as(usize, width) * height);
    var lookup = std.StringHashMap(u32).init(a);
    switch (cpp) {
        1 => if (ncolors > 256) return error.BadImageFile,
        2 => {},
        else => if (cpp >= BUFSIZ) return error.BadImageFile,
    }
    // One- and two-character tables keep the last duplicate; the hash
    // table and the linear search keep the first.
    // Longer keys are compared as C strings.
    for (colors, 0..) |col, i| {
        if (cpp == 1 or cpp == 2) {
            try lookup.put(col.string, @intCast(i));
        } else if (!lookup.contains(std.mem.sliceTo(col.string, 0))) {
            try lookup.put(std.mem.sliceTo(col.string, 0), @intCast(i));
        }
    }
    const key_buf = try a.alloc(u8, cpp);
    var p: usize = 0;
    for (0..height) |_| {
        if (!d.nextString()) return error.BadImageFile;
        for (0..width) |_| {
            for (key_buf) |*ch| {
                const c = d.getc();
                // cpp 1 and 2 reject NUL too (c > 0).
                if (c < 0 or ((cpp == 1 or cpp == 2) and c == 0)) return error.BadImageFile;
                ch.* = @intCast(c);
            }
            const k = if (cpp != 1 and cpp != 2) std.mem.sliceTo(key_buf, 0) else key_buf;
            pixels[p] = lookup.get(k) orelse return error.BadImageFile;
            p += 1;
        }
    }
    return .{ .width = width, .height = height, .colors = colors, .pixels = pixels };
}

/// create_rimage_from_xpm.
fn toImage(gpa: std.mem.Allocator, x: Parsed) Error!*Image {
    if (x.width < 1 or x.height < 1) return error.BadImageFile;
    const image = try Image.create(gpa, x.width, x.height, true);
    errdefer image.release();
    const table = try gpa.alloc([4]u8, x.colors.len);
    defer gpa.free(table);
    for (x.colors, table) |col, *t| {
        const spec = col.keys[4] orelse col.keys[3] orelse col.keys[2] orelse col.keys[1] orelse col.keys[0];
        t.* = .{ 0xbe, 0xbe, 0xbe, 0xff };
        const s = spec orelse continue;
        if (std.mem.startsWith(u8, s, "None")) {
            t.* = .{ 0, 0, 0, 0 };
        } else if (color.parseColor(s)) |c| {
            t.* = .{ c.red, c.green, c.blue, 0xff };
        }
    }
    for (x.pixels, 0..) |idx, i| image.data[i * 4 ..][0..4].* = table[idx];
    return image;
}

/// RLoadXPM on a file's contents.
pub fn loadXpm(gpa: std.mem.Allocator, buf: []const u8) Error!*Image {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d = Data{ .buf = buf, .gpa = arena.allocator() };
    return toImage(gpa, try parseData(arena.allocator(), &d));
}

/// RGetImageFromXPMData: the strings of a C XPM array (as in
/// def_pixmaps.h), without the header comment.
pub fn getImageFromXpmData(gpa: std.mem.Allocator, lines: []const []const u8) Error!*Image {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d = Data{ .lines = lines, .gpa = arena.allocator() };
    return toImage(gpa, try parseData(arena.allocator(), &d));
}
