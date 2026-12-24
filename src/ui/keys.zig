//! The keys the widgets act on, so callers need not know xkbcommon's
//! keysyms. A program's event loop maps each keysym once, with
//! `Key.fromKeysym`.

const std = @import("std");
const c = @import("c");

/// The modifiers held with a key.
pub const Mods = struct { shift: bool = false, ctrl: bool = false, alt: bool = false, super: bool = false };

pub const Key = union(enum) {
    left,
    right,
    up,
    down,
    home,
    end,
    backspace,
    delete,
    insert,
    /// Return or the keypad's Enter.
    enter,
    escape,
    /// Tab, or Shift-Tab as some layouts send it (ISO_Left_Tab).
    tab,
    /// The character a key types, such as 'a' for Control-A too.
    /// Never a control character.
    char: u21,
    /// Any other key, by its keysym.
    other: u32,

    /// The key for keysym `sym`, which typed `utf8` (from
    /// xkb_state_key_get_utf8, or a text input method's text with
    /// `sym` 0). The keypad's keys act as the main ones do.
    pub fn fromKeysym(sym: u32, utf8: []const u8) Key {
        return switch (sym) {
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left => .left,
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right => .right,
            c.XKB_KEY_Up, c.XKB_KEY_KP_Up => .up,
            c.XKB_KEY_Down, c.XKB_KEY_KP_Down => .down,
            c.XKB_KEY_Home, c.XKB_KEY_KP_Home => .home,
            c.XKB_KEY_End, c.XKB_KEY_KP_End => .end,
            c.XKB_KEY_BackSpace => .backspace,
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => .delete,
            c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => .insert,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
            c.XKB_KEY_Escape => .escape,
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
            else => {
                // The text typed comes first, as it follows Caps Lock
                // and compose; with Control it is a control character,
                // so the keysym's own character is the key.
                if (onlyChar(utf8)) |cp| if (printable(cp)) return .{ .char = cp };
                const cp = c.xkb_keysym_to_utf32(sym);
                if (cp <= std.math.maxInt(u21) and printable(@intCast(cp))) return .{ .char = @intCast(cp) };
                return .{ .other = sym };
            },
        };
    }
};

/// The character `s` holds, when it holds just one.
fn onlyChar(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n != s.len) return null;
    return std.unicode.utf8Decode(s) catch null;
}

fn printable(cp: u21) bool {
    return cp >= 0x20 and cp != 0x7f and !(cp >= 0x80 and cp < 0xa0);
}

test "keysyms map to keys, and a control character to its key's own" {
    try std.testing.expectEqual(Key.enter, Key.fromKeysym(c.XKB_KEY_KP_Enter, "\r"));
    try std.testing.expectEqual(Key.tab, Key.fromKeysym(c.XKB_KEY_ISO_Left_Tab, ""));
    try std.testing.expectEqual(Key{ .char = 'a' }, Key.fromKeysym(c.XKB_KEY_a, "\x01"));
    // Caps Lock: the text, not the keysym, says which case.
    try std.testing.expectEqual(Key{ .char = 'A' }, Key.fromKeysym(c.XKB_KEY_a, "A"));
    try std.testing.expectEqual(Key{ .char = 0xe9 }, Key.fromKeysym(0, "\xc3\xa9"));
    try std.testing.expectEqual(Key{ .other = c.XKB_KEY_F1 }, Key.fromKeysym(c.XKB_KEY_F1, ""));
}
