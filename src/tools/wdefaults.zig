//! waystep-wdwrite and waystep-wdread (util/wdwrite.c and util/wdread.c):
//! write and read one key of a defaults domain in waystep's XDG
//! directories (WMState in the state directory, the others in the
//! configuration directory).

const std = @import("std");
const common = @import("common.zig");
const Ctx = common.Ctx;
const PropList = common.PropList;

fn usage(ctx: *Ctx, operands: []const u8, what: []const u8, full: bool, code: u8) u8 {
    ctx.print("Usage: {s} [OPTIONS] {s}\n", .{ ctx.prog, operands });
    if (full) ctx.print("{s}\n\n  -h, --help        display this help message\n  -v, --version     output version information and exit\n", .{what});
    return code;
}

const longs: []const common.LongOption = &.{
    .{ .name = "version", .code = 'v' },
    .{ .name = "help", .code = 'h' },
};

const write_operands = "<domain> <key> <value>";
const write_usage = "Write <value> for <key> in <domain>'s database";

/// Sets `key` to `value` (property list text) in `domain`'s user file,
/// making the file when there is none. waystep-setbg uses it too.
pub fn writeKey(ctx: *Ctx, domain: []const u8, key_text: []const u8, value_text: []const u8) !u8 {
    const saved = common.setCaseSensitive(true);
    defer _ = common.setCaseSensitive(saved);
    const gpa = ctx.gpa;
    const key = try PropList.createString(gpa, key_text);
    defer key.release();
    const value = common.proplist.parse(gpa, value_text, null) catch |e| switch (e) {
        error.InvalidPropList => {
            ctx.print("{s}: syntax error in value \"{s}\"", .{ ctx.prog, value_text });
            return 1;
        },
        else => return e,
    };
    defer value.release();
    const path = try ctx.userPath(domain);
    defer gpa.free(path);
    const dict = ctx.read(path) orelse try PropList.createDictionary(gpa);
    defer dict.release();
    // WMPutInPLDictionary ignores a file that is not a dictionary, which
    // is then written back as it was.
    if (dict.isDictionary()) try dict.put(key, value);
    return if (ctx.write(dict, path)) 0 else 1;
}

pub fn wdwrite(ctx: *Ctx, args: []const []const u8) !u8 {
    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "hv", .longs = longs };
    defer g.deinit();
    while (try g.next()) |ch| switch (ch) {
        'v' => return ctx.printVersion(),
        'h' => return usage(ctx, write_operands, write_usage, true, 0),
        else => return usage(ctx, write_operands, write_usage, false, 1),
    };
    const op = g.operands.items;
    if (op.len != 3) return usage(ctx, write_operands, write_usage, false, 1);
    return writeKey(ctx, op[0], op[1], op[2]);
}

const read_operands = "<domain> <key>";
const read_usage = "Read <key> from <domain>'s database";

/// Exits 1 when the domain cannot be read and 2 when it has no such key.
pub fn wdread(ctx: *Ctx, args: []const []const u8) !u8 {
    const saved = common.setCaseSensitive(true);
    defer _ = common.setCaseSensitive(saved);
    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "hv", .longs = longs };
    defer g.deinit();
    while (try g.next()) |ch| switch (ch) {
        'v' => return ctx.printVersion(),
        'h' => {
            ctx.print("Usage: {s} [OPTIONS] {s}\n{s}\n\n  -h, --help              display this help message\n  -v, --version           output version information and exit\n", .{ ctx.prog, read_operands, read_usage });
            return 0;
        },
        else => return usage(ctx, read_operands, read_usage, false, 1),
    };
    const op = g.operands.items;
    if (op.len != 2) return usage(ctx, read_operands, read_usage, false, 1);
    const path = try ctx.userPath(op[0]);
    defer ctx.gpa.free(path);
    const dict = ctx.read(path) orelse return 1;
    defer dict.release();
    if (!dict.isDictionary()) return 2;
    const value = dict.getStr(op[1]) orelse return 2;
    value.writeDescription(ctx.out, true) catch {};
    ctx.print("\n", .{});
    return 0;
}

// ---- tests ----

const testing = std.testing;

test "wdwrite makes and updates a domain; wdread reads it back" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectEqual(1, try wdread(&t.ctx, &.{ "WindowMaker", "IconSize" }));
    try testing.expectEqual(0, try wdwrite(&t.ctx, &.{ "WindowMaker", "WorkspaceBack", "(solid, \"#505075\")" }));
    try testing.expectEqual(0, try wdwrite(&t.ctx, &.{ "WindowMaker", "IconSize", "64" }));
    try t.expectFile(".config/waystep/WindowMaker",
        \\{
        \\  IconSize = 64;
        \\  WorkspaceBack = (solid, "#505075");
        \\}
        \\
    );
    // WMState is state, not configuration.
    try testing.expectEqual(0, try wdwrite(&t.ctx, &.{ "WMState", "Workspace", "1" }));
    try t.expectFile(".local/state/waystep/WMState", "{\n  Workspace = 1;\n}\n");

    try testing.expectEqual(0, try wdread(&t.ctx, &.{ "WindowMaker", "WorkspaceBack" }));
    try testing.expectEqualStrings("(solid, \"#505075\")\n", t.out.written());
    try testing.expectEqual(2, try wdread(&t.ctx, &.{ "WindowMaker", "iconsize" }));

    try testing.expectEqual(1, try wdwrite(&t.ctx, &.{ "WindowMaker", "Bad", "(a," }));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), "tool: syntax error in value \"(a,\""));
    try testing.expectEqual(1, try wdwrite(&t.ctx, &.{"WindowMaker"}));
}
