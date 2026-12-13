//! WINGs property lists (WINGs/proplist.c and the WMHashTable it uses from
//! WINGs/hashtable.c), ported so that parsing, writing and dictionary order
//! match libWUtil byte for byte.
//!
//! Dictionaries are not insertion ordered: like WINGs they are chained hash
//! tables that start with 23 buckets, push new items onto the head of their
//! chain and double when the item count exceeds the bucket count. Every
//! traversal (writing, keys, merging, copying) walks the buckets in order,
//! so re-reading a written file can reorder its keys exactly as WINGs does.
//!
//! Values are reference counted. A container holds one reference to each
//! child; `put`, `append` and `insert` take a new one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const paths = @import("gnustep_paths.zig");

/// WMPLSetCaseSensitive. When false, string equality (and so dictionary
/// key lookup) ignores ASCII case. Hashing always ignores case.
pub var case_sensitive: bool = true;

pub fn setCaseSensitive(on: bool) void {
    case_sensitive = on;
}

pub const Kind = enum { string, data, array, dictionary };

const initial_capacity = 23;
const max_hash_length = 64;

/// A dictionary key as WINGs hashes and compares it.
const Key = union(enum) {
    string: []const u8,
    data: []const u8,

    fn of(pl: *const PropList) Key {
        return switch (pl.value) {
            .string => |s| .{ .string = s },
            .data => |d| .{ .data = d },
            // WINGs warns and hashes to 0; equality then compares by type.
            .array, .dictionary => .{ .data = &.{} },
        };
    }

    /// hashPropList. C `char` is signed on some targets, which changes the
    /// hash of bytes >= 0x80, so this follows the target's C ABI.
    fn hash(k: Key) u32 {
        const bytes, const lower = switch (k) {
            .string => |s| .{ s, true },
            .data => |d| .{ d, false },
        };
        var ret: u32 = 0;
        var ctr: u5 = 0;
        for (bytes[0..@min(bytes.len, max_hash_length)]) |b| {
            var ch: i32 = if (char_is_signed) @as(i8, @bitCast(b)) else b;
            if (lower and ch >= 'A' and ch <= 'Z') ch += 'a' - 'A';
            ret ^= @bitCast(ch << ctr);
            ctr = @intCast((@as(u32, ctr) + 1) % @sizeOf(usize));
        }
        return ret;
    }

    fn eql(k: Key, pl: *const PropList) bool {
        return switch (k) {
            .string => |s| switch (pl.value) {
                .string => |o| stringsEqual(s, o),
                else => false,
            },
            .data => |d| switch (pl.value) {
                .data => |o| std.mem.eql(u8, d, o),
                else => false,
            },
        };
    }
};

const char_is_signed = @typeInfo(c_char).int.signedness == .signed;

fn stringsEqual(a: []const u8, b: []const u8) bool {
    return if (case_sensitive) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

/// WMHashTable with the proplist callbacks.
pub const Dictionary = struct {
    table: []?*Item = &.{},
    count: usize = 0,

    const Item = struct {
        key: *PropList,
        value: *PropList,
        next: ?*Item,
    };

    pub const Entry = struct { key: *PropList, value: *PropList };

    pub const Iterator = struct {
        dict: *const Dictionary,
        index: usize = 0,
        item: ?*Item = null,
        started: bool = false,

        pub fn next(it: *Iterator) ?Entry {
            if (!it.started) {
                it.started = true;
                if (it.dict.table.len == 0) return null;
                it.item = it.dict.table[0];
            }
            if (it.item == null) {
                while (it.index + 1 < it.dict.table.len) {
                    it.index += 1;
                    if (it.dict.table[it.index]) |item| {
                        it.item = item;
                        break;
                    }
                }
            }
            const item = it.item orelse return null;
            it.item = item.next;
            return .{ .key = item.key, .value = item.value };
        }
    };

    fn init(gpa: Allocator) !Dictionary {
        const table = try gpa.alloc(?*Item, initial_capacity);
        @memset(table, null);
        return .{ .table = table };
    }

    fn bucket(d: *const Dictionary, k: Key) usize {
        return k.hash() % d.table.len;
    }

    fn find(d: *const Dictionary, k: Key) ?*Item {
        var item = d.table[d.bucket(k)];
        while (item) |it| : (item = it.next) {
            if (k.eql(it.key)) return it;
        }
        return null;
    }

    /// WMHashInsert. Takes ownership of one reference to `key` and `value`.
    /// When an equal key exists its item keeps its place and gets the new
    /// key and value; the old ones are returned for the caller to release.
    fn insert(d: *Dictionary, gpa: Allocator, key: *PropList, value: *PropList) !?Entry {
        const k = Key.of(key);
        if (d.find(k)) |it| {
            const old: Entry = .{ .key = it.key, .value = it.value };
            it.key = key;
            it.value = value;
            return old;
        }
        const h = d.bucket(k);
        const item = try gpa.create(Item);
        item.* = .{ .key = key, .value = value, .next = d.table[h] };
        d.table[h] = item;
        d.count += 1;
        if (d.count > d.table.len) try d.rebuild(gpa);
        return null;
    }

    fn rebuild(d: *Dictionary, gpa: Allocator) !void {
        const old = d.table;
        const table = try gpa.alloc(?*Item, old.len * 2);
        @memset(table, null);
        d.table = table;
        for (old) |head| {
            var item = head;
            while (item) |it| {
                item = it.next;
                const h = d.bucket(Key.of(it.key));
                it.next = d.table[h];
                d.table[h] = it;
            }
        }
        gpa.free(old);
    }

    /// WMHashRemove. Returns the removed entry, whose references now belong
    /// to the caller.
    fn remove(d: *Dictionary, gpa: Allocator, k: Key) ?Entry {
        var link = &d.table[d.bucket(k)];
        while (link.*) |it| : (link = &it.next) {
            if (k.eql(it.key)) {
                link.* = it.next;
                d.count -= 1;
                const e: Entry = .{ .key = it.key, .value = it.value };
                gpa.destroy(it);
                return e;
            }
        }
        return null;
    }

    pub fn iterator(d: *const Dictionary) Iterator {
        return .{ .dict = d };
    }
};

pub const PropList = struct {
    gpa: Allocator,
    refs: u32 = 1,
    value: Value,

    pub const Value = union(Kind) {
        string: []u8,
        data: []u8,
        array: std.ArrayList(*PropList),
        dictionary: Dictionary,
    };

    fn create(gpa: Allocator, value: Value) !*PropList {
        const pl = try gpa.create(PropList);
        pl.* = .{ .gpa = gpa, .value = value };
        return pl;
    }

    /// WMCreatePLString. Like a C string, the value ends at its first NUL.
    pub fn createString(gpa: Allocator, str: []const u8) !*PropList {
        const end = std.mem.indexOfScalar(u8, str, 0) orelse str.len;
        const s = try gpa.dupe(u8, str[0..end]);
        errdefer gpa.free(s);
        return create(gpa, .{ .string = s });
    }

    pub fn createData(gpa: Allocator, bytes: []const u8) !*PropList {
        const d = try gpa.dupe(u8, bytes);
        errdefer gpa.free(d);
        return create(gpa, .{ .data = d });
    }

    pub fn createArray(gpa: Allocator) !*PropList {
        return create(gpa, .{ .array = .empty });
    }

    pub fn createDictionary(gpa: Allocator) !*PropList {
        const d = try Dictionary.init(gpa);
        errdefer gpa.free(d.table);
        return create(gpa, .{ .dictionary = d });
    }

    pub fn retain(pl: *PropList) *PropList {
        pl.refs += 1;
        return pl;
    }

    pub fn release(pl: *PropList) void {
        pl.refs -= 1;
        if (pl.refs > 0) return;
        const gpa = pl.gpa;
        switch (pl.value) {
            .string, .data => |s| gpa.free(s),
            .array => |*a| {
                for (a.items) |item| item.release();
                a.deinit(gpa);
            },
            .dictionary => |*d| {
                for (d.table) |head| {
                    var item = head;
                    while (item) |it| {
                        item = it.next;
                        it.key.release();
                        it.value.release();
                        gpa.destroy(it);
                    }
                }
                gpa.free(d.table);
            },
        }
        gpa.destroy(pl);
    }

    pub fn kind(pl: *const PropList) Kind {
        return pl.value;
    }
    pub fn isString(pl: *const PropList) bool {
        return pl.value == .string;
    }
    pub fn isData(pl: *const PropList) bool {
        return pl.value == .data;
    }
    pub fn isArray(pl: *const PropList) bool {
        return pl.value == .array;
    }
    pub fn isDictionary(pl: *const PropList) bool {
        return pl.value == .dictionary;
    }

    pub fn getString(pl: *const PropList) ?[]const u8 {
        return switch (pl.value) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn getData(pl: *const PropList) ?[]const u8 {
        return switch (pl.value) {
            .data => |d| d,
            else => null,
        };
    }

    /// WMGetPropListItemCount: 0 for strings and data.
    pub fn count(pl: *const PropList) usize {
        return switch (pl.value) {
            .string, .data => 0,
            .array => |a| a.items.len,
            .dictionary => |d| d.count,
        };
    }

    /// WMIsPropListEqualTo. Strings follow `case_sensitive`.
    pub fn isEqual(a: *const PropList, b: *const PropList) bool {
        if (@as(Kind, a.value) != @as(Kind, b.value)) return false;
        switch (a.value) {
            .string => |s| return stringsEqual(s, b.value.string),
            .data => |d| return std.mem.eql(u8, d, b.value.data),
            .array => |x| {
                const y = b.value.array;
                if (x.items.len != y.items.len) return false;
                for (x.items, y.items) |i, j| if (!i.isEqual(j)) return false;
                return true;
            },
            .dictionary => |*x| {
                if (x.count != b.value.dictionary.count) return false;
                var it = x.iterator();
                while (it.next()) |e| {
                    const other = b.value.dictionary.find(Key.of(e.key)) orelse return false;
                    if (!e.value.isEqual(other.value)) return false;
                }
                return true;
            },
        }
    }

    // Arrays.

    pub fn at(pl: *const PropList, index: usize) ?*PropList {
        const a = pl.value.array.items;
        return if (index < a.len) a[index] else null;
    }

    pub fn items(pl: *const PropList) []const *PropList {
        return pl.value.array.items;
    }

    /// WMAddToPLArray
    pub fn append(pl: *PropList, item: *PropList) !void {
        try pl.value.array.append(pl.gpa, item);
        _ = item.retain();
    }

    /// WMInsertInPLArray
    pub fn insert(pl: *PropList, index: usize, item: *PropList) !void {
        const a = &pl.value.array;
        try a.insert(pl.gpa, @min(index, a.items.len), item);
        _ = item.retain();
    }

    /// WMDeleteFromPLArray
    pub fn delete(pl: *PropList, index: usize) void {
        const a = &pl.value.array;
        if (index >= a.items.len) return;
        a.orderedRemove(index).release();
    }

    // Dictionaries.

    /// WMGetFromPLDictionary
    pub fn get(pl: *const PropList, key: *const PropList) ?*PropList {
        const it = pl.value.dictionary.find(Key.of(key)) orelse return null;
        return it.value;
    }

    /// Looks up a string key without creating a PropList for it.
    pub fn getStr(pl: *const PropList, key: []const u8) ?*PropList {
        const it = pl.value.dictionary.find(.{ .string = key }) orelse return null;
        return it.value;
    }

    /// WMPutInPLDictionary: removes an equal key, then inserts at the head
    /// of the key's chain. When case sensitivity was turned off after two
    /// keys differing only in case went in, the second one is replaced in
    /// place, as in WINGs.
    pub fn put(pl: *PropList, key: *PropList, value: *PropList) !void {
        pl.remove(key);
        if (try pl.value.dictionary.insert(pl.gpa, key.retain(), value.retain())) |old| {
            old.key.release();
            old.value.release();
        }
    }

    pub fn putStr(pl: *PropList, key: []const u8, value: *PropList) !void {
        const k = try createString(pl.gpa, key);
        defer k.release();
        try pl.put(k, value);
    }

    /// WMRemoveFromPLDictionary
    pub fn remove(pl: *PropList, key: *const PropList) void {
        pl.removeKey(Key.of(key));
    }

    pub fn removeStr(pl: *PropList, key: []const u8) void {
        pl.removeKey(.{ .string = key });
    }

    fn removeKey(pl: *PropList, k: Key) void {
        if (pl.value.dictionary.remove(pl.gpa, k)) |e| {
            e.key.release();
            e.value.release();
        }
    }

    pub fn iterator(pl: *const PropList) Dictionary.Iterator {
        return pl.value.dictionary.iterator();
    }

    /// WMGetPLDictionaryKeys: an array of the keys in table order.
    pub fn keys(pl: *const PropList) !*PropList {
        const arr = try createArray(pl.gpa);
        errdefer arr.release();
        var it = pl.iterator();
        while (it.next()) |e| try arr.append(e.key);
        return arr;
    }

    /// WMMergePLDictionaries
    pub fn merge(dest: *PropList, source: *const PropList, recursive: bool) !void {
        if (dest == source) return;
        var it = source.iterator();
        while (it.next()) |e| {
            if (recursive and e.value.isDictionary()) {
                if (dest.get(e.key)) |dv| if (dv.isDictionary()) {
                    try dv.merge(e.value, true);
                    continue;
                };
            }
            try dest.put(e.key, e.value);
        }
    }

    /// WMSubtractPLDictionaries
    pub fn subtract(dest: *PropList, source: *const PropList, recursive: bool) !void {
        if (dest == source) {
            const ks = try dest.keys();
            defer ks.release();
            for (ks.items()) |k| dest.remove(k);
            return;
        }
        var it = source.iterator();
        while (it.next()) |e| {
            const dv = dest.get(e.key) orelse continue;
            if (e.value.isEqual(dv)) {
                dest.remove(e.key);
            } else if (recursive and e.value.isDictionary() and dv.isDictionary()) {
                try dv.subtract(e.value, true);
            }
        }
    }

    /// WMDeepCopyPropList. Inserts straight into the new table, so keys
    /// that compare equal under the current case mode collapse.
    pub fn deepCopy(pl: *const PropList, gpa: Allocator) !*PropList {
        switch (pl.value) {
            .string => |s| return createString(gpa, s),
            .data => |d| return createData(gpa, d),
            .array => |a| {
                const r = try createArray(gpa);
                errdefer r.release();
                for (a.items) |i| {
                    const c = try i.deepCopy(gpa);
                    defer c.release();
                    try r.append(c);
                }
                return r;
            },
            .dictionary => {
                const r = try createDictionary(gpa);
                errdefer r.release();
                var it = pl.iterator();
                while (it.next()) |e| {
                    const k = try e.key.deepCopy(gpa);
                    errdefer k.release();
                    const v = try e.value.deepCopy(gpa);
                    errdefer v.release();
                    if (try r.value.dictionary.insert(gpa, k, v)) |old| {
                        old.key.release();
                        old.value.release();
                    }
                }
                return r;
            },
        }
    }

    // Writing.

    /// WMGetPropListDescription into a writer.
    pub fn writeDescription(pl: *const PropList, w: *Io.Writer, indented: bool) Io.Writer.Error!void {
        if (indented) try writeIndented(pl, w, 0) else try writeCompact(pl, w);
    }

    /// WMGetPropListDescription
    pub fn description(pl: *const PropList, gpa: Allocator, indented: bool) ![]u8 {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        pl.writeDescription(&aw.writer, indented) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    pub const WriteFileError = Io.Dir.CreateFileAtomicError || Io.File.Writer.Error ||
        Io.Dir.RenameError || Allocator.Error;

    /// WMWritePropListToFile: the indented description and a newline,
    /// written to a temporary file in the same directory, synced and
    /// renamed over `sub_path`. Missing parent directories are created.
    pub fn writeToFile(pl: *const PropList, io: Io, dir: Io.Dir, sub_path: []const u8) WriteFileError!void {
        const text = try pl.description(pl.gpa, true);
        defer pl.gpa.free(text);
        var af = try dir.createFileAtomic(io, sub_path, .{ .make_path = true, .replace = true });
        defer af.deinit(io);
        try af.file.writeStreamingAll(io, text);
        try af.file.writeStreamingAll(io, "\n");
        // Best effort: WINGs does not sync at all, and some file systems
        // cannot.
        af.file.sync(io) catch {};
        try af.replace(io);
    }
};

// Character classes from proplist.c.

/// ISSTRINGABLE, plus '$': WINGs writes strings with '$' unquoted
/// (noquote) but cannot read them back, so a workspace named "x$y" made
/// the whole WMState file unreadable.
fn isStringable(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '/' or c == '+' or c == '$';
}
fn noQuote(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
}
fn charEsc(c: u8) bool {
    return (c >= 0x07 and c <= 0x0c) or c == '"' or c == '\\';
}
fn numEsc(c: u8) bool {
    return c <= 0x06 or (c >= 0x0d and c <= 0x1f) or c > 0x7e;
}
fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}
fn hexValue(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

fn writeString(s: []const u8, w: *Io.Writer) !void {
    if (s.len == 0) return w.writeAll("\"\"");
    const quote = for (s) |c| {
        if (!noQuote(c)) break true;
    } else false;
    if (quote) try w.writeByte('"');
    for (s) |c| {
        if (charEsc(c)) {
            const e: u8 = switch (c) {
                0x07 => 'a',
                0x08 => 'b',
                '\t' => 't',
                '\n' => 'n',
                0x0b => 'v',
                0x0c => 'f',
                else => c,
            };
            try w.writeAll(&.{ '\\', e });
        } else if (numEsc(c)) {
            try w.writeAll(&.{ '\\', '0' + (c >> 6), '0' + ((c >> 3) & 7), '0' + (c & 7) });
        } else {
            try w.writeByte(c);
        }
    }
    if (quote) try w.writeByte('"');
}

fn stringLen(s: []const u8) usize {
    if (s.len == 0) return 2;
    var len: usize = 0;
    var quote = false;
    for (s) |c| {
        len += 1;
        if (!noQuote(c)) {
            quote = true;
            if (charEsc(c)) len += 1 else if (numEsc(c)) len += 3;
        }
    }
    return if (quote) len + 2 else len;
}

fn writeData(d: []const u8, w: *Io.Writer) !void {
    try w.writeByte('<');
    for (d, 0..) |b, i| {
        try w.writeAll(&std.fmt.bytesToHex(&[1]u8{b}, .lower));
        if (i & 3 == 3 and i != d.len - 1) try w.writeByte(' ');
    }
    try w.writeByte('>');
}

fn dataLen(d: []const u8) usize {
    return 2 + 2 * d.len + (if (d.len == 0) 0 else (d.len - 1) / 4);
}

/// description(): the single-line form.
fn writeCompact(pl: *const PropList, w: *Io.Writer) Io.Writer.Error!void {
    switch (pl.value) {
        .string => |s| try writeString(s, w),
        .data => |d| try writeData(d, w),
        .array => |a| {
            try w.writeByte('(');
            for (a.items, 0..) |i, n| {
                if (n != 0) try w.writeAll(", ");
                try writeCompact(i, w);
            }
            try w.writeByte(')');
        },
        .dictionary => {
            try w.writeByte('{');
            var it = pl.iterator();
            while (it.next()) |e| {
                try writeCompact(e.key, w);
                try w.writeAll(" = ");
                try writeCompact(e.value, w);
                try w.writeByte(';');
            }
            try w.writeByte('}');
        },
    }
}

fn compactLen(pl: *const PropList) usize {
    switch (pl.value) {
        .string => |s| return stringLen(s),
        .data => |d| return dataLen(d),
        .array => |a| {
            var len: usize = 2;
            for (a.items, 0..) |i, n| len += compactLen(i) + @as(usize, if (n != 0) 2 else 0);
            return len;
        },
        .dictionary => {
            var len: usize = 2;
            var it = pl.iterator();
            while (it.next()) |e| len += compactLen(e.key) + compactLen(e.value) + 4;
            return len;
        },
    }
}

/// indentedDescription(): arrays stay on one line when that line fits in
/// 77 columns at their indentation; dictionaries always break.
fn writeIndented(pl: *const PropList, w: *Io.Writer, level: usize) Io.Writer.Error!void {
    switch (pl.value) {
        .string, .data => try writeCompact(pl, w),
        .array => |a| {
            if (2 * (level + 1) + compactLen(pl) <= 77) return writeCompact(pl, w);
            try w.writeAll("(\n");
            for (a.items, 0..) |i, n| {
                if (n != 0) try w.writeAll(",\n");
                try w.splatByteAll(' ', 2 * (level + 1));
                try writeIndented(i, w, level + 1);
            }
            try w.writeByte('\n');
            try w.splatByteAll(' ', 2 * level);
            try w.writeByte(')');
        },
        .dictionary => {
            try w.writeAll("{\n");
            var it = pl.iterator();
            while (it.next()) |e| {
                try w.splatByteAll(' ', 2 * (level + 1));
                try writeIndented(e.key, w, level + 1);
                try w.writeAll(" = ");
                try writeIndented(e.value, w, level + 1);
                try w.writeAll(";\n");
            }
            try w.splatByteAll(' ', 2 * level);
            try w.writeByte('}');
        },
    }
}

// Parsing.

/// What WINGs would have printed for a rejected property list: the first
/// syntax complaint and its line, counted as WINGs counts them.
pub const Diagnostic = struct {
    line: u32 = 0,
    message: []const u8 = "",
    /// Number of complaints WINGs prints, innermost first.
    complaints: u32 = 0,
    /// WINGs adds a note that comments are not allowed when an unexpected
    /// `#` or `/` starts a value.
    comment_hint: bool = false,
};

pub const ParseError = error{ InvalidPropList, OutOfMemory };

const Parser = struct {
    gpa: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    diag: ?*Diagnostic,
    /// Arrays and dictionaries open around the parser. Each level takes
    /// stack, so a file of nothing but '(' could overflow it.
    depth: u32 = 0,

    const max_depth = 512;

    fn complain(p: *Parser, msg: []const u8) void {
        const d = p.diag orelse return;
        if (d.complaints == 0) {
            d.line = p.line;
            d.message = msg;
        }
        d.complaints += 1;
    }

    fn getChar(p: *Parser) u8 {
        if (p.pos >= p.src.len) return 0;
        const c = p.src[p.pos];
        p.pos += 1;
        if (c == '\n') p.line += 1;
        return c;
    }

    fn getNonSpaceChar(p: *Parser) u8 {
        while (p.pos < p.src.len) {
            const c = p.src[p.pos];
            p.pos += 1;
            if (c == '\n') {
                p.line += 1;
            } else if (!isSpace(c)) {
                return c;
            }
        }
        return 0;
    }

    fn getString(p: *Parser) !*PropList {
        const start = p.pos;
        while (true) {
            const c = p.getChar();
            if (!isStringable(c)) {
                // WINGs steps back without undoing the line count, so a
                // newline right after an unquoted string counts twice.
                if (c != 0) p.pos -= 1;
                break;
            }
        }
        return PropList.createString(p.gpa, p.src[start..p.pos]);
    }

    fn getQString(p: *Parser) !?*PropList {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(p.gpa);
        var escaping = false;
        while (true) {
            const c = p.getChar();
            if (!escaping) {
                if (c == '\\') {
                    escaping = true;
                    continue;
                } else if (c == '"') break;
            } else {
                try buf.append(p.gpa, '\\');
                escaping = false;
            }
            if (c == 0) {
                p.complain("unterminated PropList string");
                return null;
            }
            try buf.append(p.gpa, c);
        }
        unescape(&buf);
        return try PropList.createString(p.gpa, buf.items);
    }

    fn getData(p: *Parser) !?*PropList {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(p.gpa);
        while (true) {
            const c1 = p.getNonSpaceChar();
            if (c1 == 0) {
                p.complain("unterminated PropList data");
                return null;
            } else if (c1 == '>') {
                break;
            } else if (hexValue(c1)) |h1| {
                const c2 = p.getNonSpaceChar();
                if (c2 == 0 or c2 == '>') {
                    p.complain("unterminated PropList data (missing hexdigit)");
                    return null;
                } else if (hexValue(c2)) |h2| {
                    try buf.append(p.gpa, h1 << 4 | h2);
                } else {
                    p.complain("non hexdigit character in PropList data");
                    return null;
                }
            } else {
                p.complain("non hexdigit character in PropList data");
                return null;
            }
        }
        return try PropList.createData(p.gpa, buf.items);
    }

    fn getArray(p: *Parser) !?*PropList {
        const array = try PropList.createArray(p.gpa);
        errdefer array.release();
        var first = true;
        while (true) {
            const c = p.getNonSpaceChar();
            if (c == 0) {
                p.complain("unterminated PropList array");
                break;
            } else if (c == ')') {
                return array;
            } else if (c == ',') {
                // continue normally
            } else if (!first) {
                p.complain("missing or unterminated PropList array");
                break;
            } else {
                p.pos -= 1;
            }
            first = false;
            const obj = try p.getPropList() orelse {
                p.complain("could not get PropList array element");
                break;
            };
            defer obj.release();
            try array.append(obj);
        }
        array.release();
        return null;
    }

    fn getDictionary(p: *Parser) !?*PropList {
        const dict = try PropList.createDictionary(p.gpa);
        errdefer dict.release();
        while (true) {
            var c = p.getNonSpaceChar();
            if (c == 0) {
                p.complain("unterminated PropList dictionary");
                break;
            } else if (c == '}') {
                return dict;
            }
            const key_opt = if (c == '<')
                try p.getData()
            else if (c == '"')
                try p.getQString()
            else if (isStringable(c)) blk: {
                p.pos -= 1;
                break :blk try p.getString();
            } else {
                p.complain(if (c == '=')
                    "missing PropList dictionary key"
                else
                    "missing PropList dictionary entry key or unterminated dictionary");
                break;
            };
            const key = key_opt orelse {
                p.complain("error parsing PropList dictionary key");
                break;
            };
            defer key.release();
            c = p.getNonSpaceChar();
            if (c != '=') {
                p.complain("missing = in PropList dictionary entry");
                break;
            }
            const value = try p.getPropList() orelse {
                p.complain("error parsing PropList dictionary entry value");
                break;
            };
            defer value.release();
            c = p.getNonSpaceChar();
            if (c != ';') {
                p.complain("missing ; in PropList dictionary entry");
                break;
            }
            try dict.put(key, value);
        }
        dict.release();
        return null;
    }

    fn getPropList(p: *Parser) ParseError!?*PropList {
        const c = p.getNonSpaceChar();
        switch (c) {
            0 => return null,
            '{', '(' => {
                if (p.depth == max_depth) {
                    p.complain("PropList nested too deeply");
                    return null;
                }
                p.depth += 1;
                defer p.depth -= 1;
                return if (c == '{') p.getDictionary() else p.getArray();
            },
            '<' => return p.getData(),
            '"' => return p.getQString(),
            else => {
                if (isStringable(c)) {
                    p.pos -= 1;
                    return try p.getString();
                }
                p.complain("was expecting a string, data, array or dictionary. If it's a string, try enclosing it with \".");
                if (c == '#' or c == '/') {
                    if (p.diag) |d| d.comment_hint = true;
                }
                return null;
            },
        }
    }
};

/// unescapestr(): C escapes and 1 to 3 octal digits truncated to a byte.
/// Any other escaped character stands for itself.
fn unescape(buf: *std.ArrayList(u8)) void {
    const s = buf.items;
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) : (o += 1) {
        var ch = s[i];
        i += 1;
        if (ch == '\\') {
            if (i >= s.len) {
                s[o] = '\\';
                o += 1;
                break;
            }
            ch = s[i];
            i += 1;
            if (ch >= '0' and ch <= '7') {
                var wch: u8 = ch & 7;
                var n: usize = 1;
                while (n < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                    wch = (wch << 3) | (s[i] & 7);
                    i += 1;
                }
                ch = wch;
            } else {
                ch = switch (ch) {
                    'a' => 0x07,
                    'b' => 0x08,
                    't' => '\t',
                    'r' => '\r',
                    'n' => '\n',
                    'v' => 0x0b,
                    'f' => 0x0c,
                    else => ch,
                };
            }
        }
        s[o] = ch;
    }
    buf.shrinkRetainingCapacity(o);
}

/// WMCreatePropListFromDescription. The text ends at its first NUL, as a
/// C string would. Any syntax error rejects the whole text; `diag`
/// receives what WINGs would have printed. Empty text is rejected
/// without a complaint.
pub fn parse(gpa: Allocator, text: []const u8, diag: ?*Diagnostic) ParseError!*PropList {
    const end = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
    var p: Parser = .{ .gpa = gpa, .src = text[0..end], .diag = diag };
    const pl = try p.getPropList() orelse return error.InvalidPropList;
    if (p.getNonSpaceChar() != 0) {
        p.complain("extra data after end of property list");
        pl.release();
        return error.InvalidPropList;
    }
    return pl;
}

pub const ReadFileError = ParseError || Io.Dir.ReadFileAllocError;

/// The largest file `parseFile` reads (error.StreamTooLong past it).
/// Defaults domains are a few kilobytes; this only stops a runaway file
/// from taking all memory.
pub const max_file_size = 16 << 20;

/// WMReadPropListFromFile
pub fn parseFile(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, diag: ?*Diagnostic) ReadFileError!*PropList {
    const text = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_file_size));
    defer gpa.free(text);
    return parse(gpa, text, diag);
}

// Tests. Expected texts and complaints are libWUtil 0.96.0's output for the
// same input (WMCreatePropListFromDescription, WMGetPropListDescription).

const testing = std.testing;

fn expectDescription(pl: *const PropList, indented: bool, expected: []const u8) !void {
    const out = try pl.description(testing.allocator, indented);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

fn expectRoundTrip(input: []const u8, indented: bool, expected: []const u8) !void {
    const pl = try parse(testing.allocator, input, null);
    defer pl.release();
    try expectDescription(pl, indented, expected);
}

test "strings: quoting and escapes, and $ is read back unquoted" {
    try expectRoundTrip(
        \\("", a.b_c, a/b, "a+b", "x y", "a$b", "\a\b\t\n\v\f\r\"\\", "\101\777\q", "\303\251")
    , false,
        \\("", a.b_c, "a/b", "a+b", "x y", a$b, "\a\b\t\n\v\f\015\"\\", "A\377q", "\303\251")
    );
    // What the writer leaves unquoted reads back as the same string.
    try expectRoundTrip("{$HOME = (a$b, x$);}", false, "{$HOME = (a$b, x$);}");
}

test "data" {
    try expectRoundTrip("(<>, <01>, <0a0B0c0d0e>, < 01 02\n03 04 05 06 07 08 >)", false, "(<>, <01>, <0a0b0c0d 0e>, <01020304 05060708>)");
}

test "parse errors match WINGs" {
    const expecting = "was expecting a string, data, array or dictionary. If it's a string, try enclosing it with \".";
    const cases = [_]struct { []const u8, u32, []const u8, u32, bool }{
        .{ "{a = b}", 1, "missing ; in PropList dictionary entry", 1, false },
        .{ "(a, b,)", 1, expecting, 2, false },
        // A newline right after an unquoted string counts twice.
        .{ "(a\n\n b)", 4, "missing or unterminated PropList array", 1, false },
        .{ "a // b", 1, "extra data after end of property list", 1, false },
        .{ "{\"a\n", 2, "unterminated PropList string", 2, false },
        .{ "<0g>", 1, "non hexdigit character in PropList data", 1, false },
        .{ "# c", 1, expecting, 1, true },
        .{ "", 0, "", 0, false },
    };
    for (cases) |c| {
        var d: Diagnostic = .{};
        try testing.expectError(error.InvalidPropList, parse(testing.allocator, c[0], &d));
        try testing.expectEqual(c[1], d.line);
        try testing.expectEqualStrings(c[2], d.message);
        try testing.expectEqual(c[3], d.complaints);
        try testing.expectEqual(c[4], d.comment_hint);
    }
    try expectRoundTrip("(, a)", false, "(a)");
}

test "nesting past the limit is an error, not a stack overflow" {
    const deep = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(deep);
    @memset(deep, '(');
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPropList, parse(testing.allocator, deep, &d));
    try testing.expectEqualStrings("PropList nested too deeply", d.message);
    // The limit itself still parses.
    var ok: [2 * Parser.max_depth]u8 = undefined;
    @memset(ok[0..Parser.max_depth], '(');
    @memset(ok[Parser.max_depth..], ')');
    const pl = try parse(testing.allocator, &ok, null);
    pl.release();
}

test "duplicate keys keep their first place and take the last value" {
    try expectRoundTrip("{a = 1; A = 2; b = 3; a = 4;}", false, "{a = 4;A = 2;b = 3;}");
}

test "dictionary order follows the WINGs hash table across a resize" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "{");
    for (0..30) |i| try text.print(gpa, "Key{d} = {d};", .{ i, i });
    try text.appendSlice(gpa, "}");
    const pl = try parse(gpa, text.items, null);
    defer pl.release();
    try expectDescription(pl, false, "{Key22 = 22;Key9 = 9;Key15 = 15;Key5 = 5;Key10 = 10;" ++
        "Key29 = 29;Key13 = 13;Key27 = 27;Key0 = 0;Key6 = 6;Key20 = 20;Key18 = 18;Key1 = 1;" ++
        "Key16 = 16;Key7 = 7;Key11 = 11;Key28 = 28;Key25 = 25;Key26 = 26;Key2 = 2;Key23 = 23;" ++
        "Key19 = 19;Key14 = 14;Key3 = 3;Key17 = 17;Key12 = 12;Key8 = 8;Key24 = 24;Key4 = 4;Key21 = 21;}");

    // Reading the written text back reorders keys that share a bucket.
    const written = try pl.description(gpa, false);
    defer gpa.free(written);
    const again = try parse(gpa, written, null);
    defer again.release();
    const keys = try again.keys();
    defer keys.release();
    try expectDescription(keys, false, "(Key22, Key9, Key15, Key5, Key10, Key29, Key13, Key27, " ++
        "Key0, Key6, Key20, Key18, Key1, Key16, Key7, Key11, Key28, Key25, Key26, Key2, Key23, " ++
        "Key19, Key14, Key17, Key3, Key12, Key8, Key24, Key21, Key4)");
}

test "indented layout wraps arrays past 77 columns" {
    try expectRoundTrip("{A = (aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb); B = (x, {c = d;}); C = {};}", true,
        \\{
        \\  A = (
        \\    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,
        \\    bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
        \\  );
        \\  B = (x, {c = d;});
        \\  C = {
        \\  };
        \\}
    );
}

test "case-insensitive lookup, merge and subtract" {
    const gpa = testing.allocator;
    const a = try parse(gpa, "{Foo = 1; Sub = {x = 1; y = 2;}; Keep = k;}", null);
    defer a.release();
    const b = try parse(gpa, "{foo = 2; Sub = {y = 3;}; New = n;}", null);
    defer b.release();

    try testing.expect(a.getStr("foo") == null);
    setCaseSensitive(false);
    defer setCaseSensitive(true);
    try testing.expectEqualStrings("1", a.getStr("FOO").?.getString().?);

    try a.merge(b, true);
    try expectDescription(a, false, "{Keep = k;foo = 2;New = n;Sub = {x = 1;y = 3;};}");
    try a.subtract(b, true);
    try expectDescription(a, false, "{Keep = k;Sub = {x = 1;};}");

    const copy = try a.deepCopy(gpa);
    defer copy.release();
    try testing.expect(copy.isEqual(a));
}

test "parseFile refuses a file larger than max_file_size" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, max_file_size + 1);
    defer gpa.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "Big", .data = big });
    try testing.expectError(error.StreamTooLong, parseFile(gpa, io, tmp.dir, "Big", null));
}

test "writeToFile writes the indented text and a newline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pl = try parse(gpa, "{A = (1, 2); B = \"x y\";}", null);
    defer pl.release();
    try pl.writeToFile(io, tmp.dir, "Defaults/Test");
    const text = try tmp.dir.readFileAlloc(io, "Defaults/Test", gpa, .unlimited);
    defer gpa.free(text);
    try testing.expectEqualStrings("{\n  A = (1, 2);\n  B = \"x y\";\n}\n", text);
}
