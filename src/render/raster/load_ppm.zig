//! PBM, PGM and PPM (P1 to P6): wrlib's load_ppm.c, with its reading
//! helpers from Netpbm (Copyright (C) 1988 Jef Poskanzer).
//!
//! The file is read into memory and the stdio calls wrlib makes (fgets
//! with a 255-byte buffer, sscanf "%i", getc) are emulated on it. Two
//! cases differ from C on purpose: a comment running to end of file stops
//! instead of looping forever, and a maxval of 256 or more fails instead
//! of returning uninitialised pixels.

const std = @import("std");
const image_mod = @import("image.zig");
const Image = image_mod.Image;

pub const Error = error{ BadImageFile, BadFormat, OutOfMemory, InvalidSize };

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    const eof: u8 = 0xff; // (char)EOF, with char unsigned on aarch64

    fn getc(self: *Reader) ?u8 {
        if (self.pos >= self.buf.len) return null;
        defer self.pos += 1;
        return self.buf[self.pos];
    }

    /// fgets(buffer, 255, file): up to 254 bytes, through the newline.
    fn fgets(self: *Reader) ?[]const u8 {
        if (self.pos >= self.buf.len) return null;
        const start = self.pos;
        while (self.pos < self.buf.len and self.pos - start < 254) {
            const c = self.buf[self.pos];
            self.pos += 1;
            if (c == '\n') break;
        }
        return self.buf[start..self.pos];
    }

    /// pm_getc. Returns null where C would loop forever on EOF inside a
    /// comment.
    fn pmGetc(self: *Reader) ?u8 {
        const ch = self.getc() orelse eof;
        if (ch == '#') {
            while (true) {
                const c = self.getc() orelse return null;
                if (c == '\n' or c == '\r') return c;
            }
        }
        return ch;
    }

    /// pm_getuint: -1 on junk or overflow.
    fn pmGetuint(self: *Reader) i32 {
        var ch: u8 = undefined;
        while (true) {
            ch = self.pmGetc() orelse return -1;
            if (ch != ' ' and ch != '\t' and ch != '\n' and ch != '\r') break;
        }
        if (ch < '0' or ch > '9') return -1;
        var i: u32 = 0;
        while (true) {
            const digit: u32 = ch - '0';
            if (i > std.math.maxInt(i32) / 10) return -1;
            i *= 10;
            if (i > std.math.maxInt(i32) - digit) return -1;
            i += digit;
            ch = self.pmGetc() orelse return @intCast(i);
            if (ch < '0' or ch > '9') break;
        }
        return @intCast(i);
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// One sscanf "%i" conversion from s[pos.*..].
fn scanInt(s: []const u8, pos: *usize) ?i64 {
    var i = pos.*;
    while (i < s.len and isSpace(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i < s.len and s[i] == '0') {
        if (i + 2 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X') and std.ascii.isHex(s[i + 2])) {
            base = 16;
            i += 2;
        } else {
            base = 8;
        }
    }
    const start = i;
    var v: i64 = 0;
    while (i < s.len) : (i += 1) {
        const d = std.fmt.charToDigit(s[i], base) catch break;
        v = @min(v * base + d, std.math.maxInt(i32) + 1);
    }
    if (i == start) return null;
    pos.* = i;
    v = if (neg) -v else v;
    return std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32));
}

pub fn loadPpm(gpa: std.mem.Allocator, buf: []const u8) Error!*Image {
    var r = Reader{ .buf = buf };
    const sig = r.fgets() orelse return error.BadImageFile;
    if (sig.len < 2 or sig[0] != 'P' or sig[1] < '1' or sig[1] > '6') return error.BadFormat;
    const kind = sig[1];

    var line: []const u8 = undefined;
    while (true) {
        line = r.fgets() orelse return error.BadImageFile;
        if (line[0] != '#') break;
    }
    var p: usize = 0;
    const w = scanInt(line, &p) orelse return error.BadImageFile;
    const h = scanInt(line, &p) orelse return error.BadImageFile;
    if (w < 1 or h < 1) return error.BadImageFile;
    var m: i64 = 1;
    if (kind != '1' and kind != '4') {
        line = r.fgets() orelse return error.BadImageFile;
        p = 0;
        m = scanInt(line, &p) orelse return error.BadImageFile;
        if (m < 1) return error.BadImageFile;
        if (m >= 256) return error.BadImageFile;
    }
    if (w > 20000 or h > 20000) return error.OutOfMemory;
    const image = try Image.create(gpa, @intCast(w), @intCast(h), false);
    errdefer image.release();
    const n: usize = @intCast(w * h);
    const max: i32 = @intCast(m);
    const d = image.data;
    switch (kind) {
        '1' => for (0..n) |i| {
            const val = r.pmGetuint();
            if (val > max or val < 0) return error.BadImageFile;
            @memset(d[i * 3 ..][0..3], if (val == 0) 255 else 0);
        },
        '4' => {
            var i: usize = 0;
            for (0..@intCast(h)) |_| {
                var byte: u8 = 0;
                var bitshift: i32 = -1;
                for (0..@intCast(w)) |_| {
                    if (bitshift == -1) {
                        byte = r.getc() orelse Reader.eof;
                        bitshift = 7;
                    }
                    const bit = (byte >> @intCast(bitshift)) & 1;
                    bitshift -= 1;
                    @memset(d[i * 3 ..][0..3], if (bit == 0) 255 else 0);
                    i += 1;
                }
            }
        },
        '2' => for (0..n) |i| {
            const val = r.pmGetuint();
            if (val > max or val < 0) return error.BadImageFile;
            @memset(d[i * 3 ..][0..3], @intCast(@divTrunc(val * 255, max)));
        },
        '5' => {
            const wu: usize = @intCast(w);
            for (0..@intCast(h)) |y| {
                if (r.buf.len - r.pos < wu) return error.BadImageFile;
                for (r.buf[r.pos..][0..wu], 0..) |g, x| @memset(d[(y * wu + x) * 3 ..][0..3], g);
                r.pos += wu;
            }
        },
        '3' => for (0..n * 3) |i| {
            const val = r.pmGetuint();
            if (val > max or val < 0) return error.BadImageFile;
            d[i] = @intCast(@divTrunc(val * 255, max));
        },
        '6' => {
            if (r.buf.len - r.pos < n * 3) return error.BadImageFile;
            @memcpy(d[0 .. n * 3], r.buf[r.pos..][0 .. n * 3]);
        },
        else => unreachable,
    }
    return image;
}
