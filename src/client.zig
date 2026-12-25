//! Wayland windows for WayStep's client programs: the connection and its
//! globals, the seat's pointer and keyboard, the clipboard, drag and drop,
//! and the event loop. A `Surface` is one window (an xdg toplevel with
//! WayStep's own frame), one pop-up menu (an xdg popup) or one overlay (a
//! layer surface), for a prompt that needs an answer at once.
//!
//! Contents are painted in logical pixels and shown at the output's scale
//! the way WayStep shows its own panels: each logical pixel becomes the
//! device pixels it covers, then text, lines and images are drawn again at
//! device pixels. A layout may also be zoomed on screen, for a font larger
//! than it was laid out for (see `Display.setZoom`).
//!
//! A surface whose handler names its `ui.Context` shows the pointer shape
//! the context asks for after each pass, so text fields show an I-beam and
//! a table's column edges a resize arrow without the program's help.
//!
//! Drags between windows use the data device when the compositor takes
//! them. WayStep does not yet, and keeps no implicit grab, so while a
//! button is held the pointer's events go to whichever surface it is over:
//! a drag the compositor ignores is followed across the program's own
//! windows from those events instead.
//!
//! `Display.run` is the program's event loop. It also polls file
//! descriptors a program watches, and can run another event loop inside
//! it, such as GLib's for a library built on it (see `Hook`).
//!
//! The program's "c" module must include wstk-client.h, which has the
//! client headers of xdg-shell, xdg-decoration, viewporter,
//! fractional-scale, cursor-shape, xdg-activation and
//! keyboard-shortcuts-inhibit; wstk links their
//! glue code. With linux-dmabuf-v1's header too, the toolkit also shows
//! buffers the GPU made (see `Dmabuf`), with xdg-foreign-unstable-v2's it
//! names a window to other programs (see `Surface.exportHandle`), and with
//! wlr-layer-shell-unstable-v1's it opens overlays (see
//! `Display.overlay`).

const std = @import("std");
const c = @import("c");
const ui = @import("ui/public.zig");
const raster = @import("render/raster.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.display);

pub const Mods = ui.Mods;

pub const Input = union(enum) {
    motion: struct { x: i32, y: i32 },
    leave,
    /// `mods`: the modifier keys held as it was pressed.
    press: struct { x: i32, y: i32, button: u32, time: u32, mods: Mods = .{} },
    release: struct { x: i32, y: i32, button: u32 },
    /// Wheel notches, positive downwards (or rightwards for `horizontal`).
    scroll: struct { x: i32, y: i32, steps: i32, horizontal: bool = false },
    /// A key pressed, or repeating while held. `code` is its evdev code
    /// (the XKB keycode less 8), the same whatever the layout.
    key: struct { sym: u32, mods: Mods, utf8: []const u8, code: u32 = 0, repeat: bool = false },
    /// The surface gained or lost the keyboard.
    focus: bool,
};

/// Input in more detail than `Input` gives, for a surface whose handler
/// asks for it (`Handler.precise`), such as a web view: pages see key
/// releases, and scroll by the pixel. `Input` still comes as well.
pub const Precise = union(enum) {
    key_release: struct { sym: u32, mods: Mods, code: u32 },
    /// One pointer frame's scrolling.
    axis: Axis,

    pub const AxisSource = enum { unknown, wheel, finger, continuous, wheel_tilt };

    pub const Axis = struct {
        x: i32,
        y: i32,
        /// How far to scroll, in the layout's pixels, positive downwards
        /// and rightwards.
        dx: f64 = 0,
        dy: f64 = 0,
        /// Wheel notches, when a wheel turned.
        notches_x: i32 = 0,
        notches_y: i32 = 0,
        source: AxisSource = .unknown,
        /// The fingers left the touchpad on that axis: a page may glide on.
        stop_x: bool = false,
        stop_y: bool = false,
    };
};

/// The `ui` event for `ev`, with `u.pointer` moved to where it happened
/// (off the surface when the pointer left it); null for a change of
/// focus, which `ui` has no event for.
pub fn uiEvent(u: *ui.Context, ev: Input) ?ui.Event {
    switch (ev) {
        .motion => |m| u.pointer = .{ .x = m.x, .y = m.y },
        .leave => u.pointer = .{ .x = -1, .y = -1 },
        .press => |p| u.pointer = .{ .x = p.x, .y = p.y },
        .release => |r| u.pointer = .{ .x = r.x, .y = r.y },
        .scroll, .key, .focus => {},
    }
    return switch (ev) {
        .motion, .leave => .motion,
        .press => |p| .{ .press = .{ .button = p.button, .time = p.time, .mods = p.mods } },
        .release => |r| .{ .release = r.button },
        .scroll => |s| .{ .scroll = s.steps },
        .key => |k| .{ .key = .{ .key = .fromKeysym(k.sym, k.utf8), .mods = k.mods } },
        .focus => null,
    };
}

pub const Action = enum { none, copy, move, link };

/// A drag over a surface, from the data device or followed by hand.
pub const Dnd = union(enum) {
    enter: struct { x: i32, y: i32 },
    motion: struct { x: i32, y: i32 },
    leave,
    /// Dropped: `uris` is a text/uri-list (null when the drag is the file
    /// manager's own, whose files the drag source knows).
    drop: struct { x: i32, y: i32, uris: ?[]const u8, action: Action },
};

/// What a surface answers to a drag position: the action a drop would
/// take there, `none` to refuse it.
pub const DndReply = Action;

pub const Handler = struct {
    ctx: *anyopaque,
    /// Called twice for most frames: to find what changed, then to paint
    /// that. Paint the whole surface into `paint`, `paint.width` x
    /// `paint.height` logical pixels. Returns null, or the rectangle of
    /// something painted over the rest, such as a dialog over the window,
    /// which stays over embedded surfaces.
    paint: *const fn (ctx: *anyopaque, paint: *ui.Paint) ?ui.Rect,
    /// Paint what lies over everything, such as an open pop-up menu, and
    /// return its rectangle, or null when there is nothing.
    overlay: ?*const fn (ctx: *anyopaque, paint: *ui.Paint) ?ui.Rect = null,
    /// The toolkit context the surface's widgets run in: its pointer shape
    /// is shown after each pass.
    ui: ?*ui.Context = null,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// Key releases and exact scrolling, as well as `input`.
    precise: ?*const fn (ctx: *anyopaque, ev: Precise) void = null,
    /// The window was closed (its close button) or the pop-up dismissed.
    close: *const fn (ctx: *anyopaque) void,
    /// The compositor gave the window a new size.
    resized: ?*const fn (ctx: *anyopaque, w: i32, h: i32) void = null,
    /// The window began or stopped covering the screen, whoever asked:
    /// the program (`Surface.setFullscreen`) or the user.
    fullscreened: ?*const fn (ctx: *anyopaque, on: bool) void = null,
    dnd: ?*const fn (ctx: *anyopaque, ev: Dnd) DndReply = null,
};

/// Images scaled for the windows' pictures, kept from frame to frame. A
/// program may set its `scaler`. Main thread only.
pub var image_cache: ui.Paint.ImageCache = .{ .gpa = gpa };

/// Reads the 8-byte count of a timerfd or eventfd that `watch` found
/// readable, so it is not readable again until it next fires.
pub fn drain(fd: i32) void {
    var count: u64 = 0;
    _ = c.read(fd, &count, 8);
}

/// A file descriptor polled with the connection: `ready(ctx)` runs when it
/// is readable (or closed).
pub const Watch = struct { fd: i32, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void, events: i16 = c.POLLIN, dead: bool = false };

/// Another event loop run inside this one, such as a GLib main context:
/// its descriptors are polled with the connection, and the poll waits no
/// longer than its next timer.
pub const Hook = struct {
    ctx: *anyopaque,
    /// Before each poll: the descriptors to poll, which stay the hook's
    /// and must last until `dispatch`, and in `timeout` how many
    /// milliseconds the poll may wait (it starts at -1, for no limit).
    prepare: *const fn (ctx: *anyopaque, timeout: *i32) []const c.struct_pollfd,
    /// After each poll, even one that timed out or was interrupted: the
    /// descriptors `prepare` gave, with their `revents` filled in.
    dispatch: *const fn (ctx: *anyopaque, fds: []const c.struct_pollfd) void,
};

/// The program's "c" module has linux-dmabuf-v1's client header.
const has_dmabuf = @hasDecl(c, "zwp_linux_dmabuf_v1_interface");

/// Whether the program's "c" module has xdg-foreign-unstable-v2's header.
const has_foreign = @hasDecl(c, "zxdg_exporter_v2_interface");

/// Whether the program's "c" module has wlr-layer-shell-unstable-v1's
/// header.
const has_layer_shell = @hasDecl(c, "zwlr_layer_shell_v1_interface");
const LayerSurface = if (has_layer_shell) c.struct_zwlr_layer_surface_v1 else opaque {};

/// Buffers the GPU made, shown by the compositor without a copy
/// (zwp_linux_dmabuf_v1, version 4 or later): what it accepts, and
/// `Display.dmabufBuffer` to wrap one in a wl_buffer.
pub const Dmabuf = struct {
    pub const Format = struct { fourcc: u32, modifier: u64 };

    pub const Tranche = struct {
        /// The device to allocate buffers in these formats on (a dev_t).
        device: u64,
        /// The compositor can put such a buffer straight on the screen.
        scanout: bool,
        formats: []const Format,
    };

    /// What the compositor accepts, its preferred tranches first.
    pub const Feedback = struct {
        /// The device the compositor composites with (a dev_t).
        main_device: u64 = 0,
        tranches: []const Tranche = &.{},
    };

    pub const Plane = struct { fd: i32, offset: u32, stride: u32 };
};

/// One zwp_linux_dmabuf_feedback_v1, its batches of events gathered into
/// `current`.
const FeedbackReader = struct {
    proxy: *anyopaque,
    current: Dmabuf.Feedback = .{},
    /// Told when `current` changes.
    changed: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, fb: *const Dmabuf.Feedback) void } = null,
    /// The format table, mapped, kept from batch to batch.
    table: []align(std.heap.page_size_min) const u8 = &.{},
    // The batch being read.
    main_device: u64 = 0,
    tranches: std.ArrayList(Dmabuf.Tranche) = .empty,
    device: u64 = 0,
    scanout: bool = false,
    formats: std.ArrayList(Dmabuf.Format) = .empty,

    fn create(proxy: *anyopaque) ?*FeedbackReader {
        const r = gpa.create(FeedbackReader) catch return null;
        r.* = .{ .proxy = proxy };
        _ = c.zwp_linux_dmabuf_feedback_v1_add_listener(@ptrCast(proxy), &listener, r);
        return r;
    }

    fn destroy(r: *FeedbackReader) void {
        c.zwp_linux_dmabuf_feedback_v1_destroy(@ptrCast(r.proxy));
        freeTranches(r.current.tranches);
        freeTranches(r.tranches.items);
        r.tranches.deinit(gpa);
        r.formats.deinit(gpa);
        if (r.table.len > 0) _ = c.munmap(@constCast(r.table.ptr), r.table.len);
        gpa.destroy(r);
    }

    fn freeTranches(ts: []const Dmabuf.Tranche) void {
        for (ts) |t| gpa.free(t.formats);
        if (ts.len > 0) gpa.free(ts);
    }

    fn dev(a: ?*c.struct_wl_array) u64 {
        const arr = a orelse return 0;
        if (arr.size < 8) return 0;
        return std.mem.readInt(u64, @as([*]const u8, @ptrCast(arr.data))[0..8], .little);
    }

    const listener: c.struct_zwp_linux_dmabuf_feedback_v1_listener = .{
        .done = onDone,
        .format_table = onFormatTable,
        .main_device = onMainDevice,
        .tranche_done = onTrancheDone,
        .tranche_target_device = onTargetDevice,
        .tranche_formats = onFormats,
        .tranche_flags = onFlags,
    };

    fn onFormatTable(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, fd: i32, size: u32) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (r.table.len > 0) _ = c.munmap(@constCast(r.table.ptr), r.table.len);
        r.table = &.{};
        const p = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (p == c.MAP_FAILED) return;
        r.table = @as([*]align(std.heap.page_size_min) const u8, @ptrCast(@alignCast(p)))[0..size];
    }

    fn onMainDevice(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, a: ?*c.struct_wl_array) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        r.main_device = dev(a);
    }

    fn onTargetDevice(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, a: ?*c.struct_wl_array) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        r.device = dev(a);
    }

    fn onFlags(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, flags: u32) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        r.scanout = flags & c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT != 0;
    }

    /// Indices into the format table, 16 bytes an entry: the fourcc, 4
    /// bytes of padding and the modifier.
    fn onFormats(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, a: ?*c.struct_wl_array) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        const arr = a orelse return;
        const idx = @as([*]const u16, @ptrCast(@alignCast(arr.data)))[0 .. arr.size / 2];
        for (idx) |i| {
            const off = @as(usize, i) * 16;
            if (off + 16 > r.table.len) continue;
            r.formats.append(gpa, .{
                .fourcc = std.mem.readInt(u32, r.table[off..][0..4], .little),
                .modifier = std.mem.readInt(u64, r.table[off + 8 ..][0..8], .little),
            }) catch return;
        }
    }

    fn onTrancheDone(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        const formats = r.formats.toOwnedSlice(gpa) catch return;
        r.tranches.append(gpa, .{ .device = r.device, .scanout = r.scanout, .formats = formats }) catch gpa.free(formats);
        r.scanout = false;
    }

    fn onDone(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1) callconv(.c) void {
        const r: *FeedbackReader = @ptrCast(@alignCast(data));
        const tranches = r.tranches.toOwnedSlice(gpa) catch return;
        freeTranches(r.current.tranches);
        r.current = .{ .main_device = r.main_device, .tranches = tranches };
        if (r.changed) |ch| ch.f(ch.ctx, &r.current);
    }
};

/// A data offer: the clipboard's contents or a drag's, with its types.
const Offer = struct {
    proxy: *c.struct_wl_data_offer,
    mimes: std.ArrayList([]u8) = .empty,
    source_actions: u32 = 0,
    action: u32 = 0,

    fn has(o: *const Offer, mime: []const u8) bool {
        for (o.mimes.items) |m| if (std.mem.eql(u8, m, mime)) return true;
        return false;
    }

    fn destroy(o: *Offer) void {
        for (o.mimes.items) |m| gpa.free(m);
        o.mimes.deinit(gpa);
        c.wl_data_offer_destroy(o.proxy);
        gpa.destroy(o);
    }
};

/// Data read from an offer through a pipe, as it arrives.
const Receive = struct {
    disp: *Display,
    fd: i32,
    data: std.ArrayList(u8) = .empty,
    done: *const fn (ctx: ?*anyopaque, data: []const u8) void,
    ctx: ?*anyopaque,
};

/// What the program offers on the clipboard or in a drag: the bytes
/// of each type.
pub const PayloadItem = struct { mime: [:0]const u8, data: []const u8 };
pub const Payload = struct { items: []const PayloadItem };

const Source = struct {
    proxy: *c.struct_wl_data_source,
    disp: *Display,
    mimes: std.ArrayList([:0]u8) = .empty,
    datas: std.ArrayList([]u8) = .empty,
    drag: bool,

    fn create(disp: *Display, p: Payload, drag: bool) !*Source {
        const proxy = c.wl_data_device_manager_create_data_source(disp.ddm.?) orelse return error.NoSource;
        const s = try gpa.create(Source);
        s.* = .{ .proxy = proxy, .disp = disp, .drag = drag };
        for (p.items) |it| {
            try s.mimes.append(gpa, try gpa.dupeSentinel(u8, it.mime, 0));
            try s.datas.append(gpa, try gpa.dupe(u8, it.data));
            c.wl_data_source_offer(proxy, it.mime.ptr);
        }
        _ = c.wl_data_source_add_listener(proxy, &source_listener, s);
        return s;
    }

    fn destroy(s: *Source) void {
        if (s.disp.selection_source == s) s.disp.selection_source = null;
        if (s.disp.drag_source == s) s.disp.drag_source = null;
        for (s.mimes.items) |m| gpa.free(m);
        for (s.datas.items) |d| gpa.free(d);
        s.mimes.deinit(gpa);
        s.datas.deinit(gpa);
        c.wl_data_source_destroy(s.proxy);
        gpa.destroy(s);
    }

    const source_listener: c.struct_wl_data_source_listener = .{
        .target = onTarget,
        .send = onSend,
        .cancelled = onCancelled,
        .dnd_drop_performed = onDropPerformed,
        .dnd_finished = onFinished,
        .action = onAction,
    };

    fn onTarget(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: [*c]const u8) callconv(.c) void {}

    fn onSend(data: ?*anyopaque, _: ?*c.struct_wl_data_source, mime: [*c]const u8, fd: i32) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        const m = std.mem.span(mime);
        for (s.mimes.items, s.datas.items) |have, d| if (std.mem.eql(u8, have, m)) {
            var off: usize = 0;
            while (off < d.len) {
                const n = c.write(fd, d.ptr + off, d.len - off);
                if (n <= 0) break;
                off += @intCast(n);
            }
            return;
        };
    }

    fn onCancelled(data: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        const disp = s.disp;
        const was_drag = s.drag;
        s.destroy();
        if (was_drag) disp.dragEnded();
    }

    fn onDropPerformed(_: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {}

    fn onFinished(data: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {
        const s: *Source = @ptrCast(@alignCast(data));
        const disp = s.disp;
        s.destroy();
        disp.dragEnded();
    }

    fn onAction(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: u32) callconv(.c) void {}
};

/// Content another program part draws into buffers of its own, such as a
/// web page, shown in a rectangle of a window: a subsurface below the
/// window, which leaves the rectangle transparent so it shows through.
/// Whatever the window paints after `flush` over the rectangle, such as
/// a pop-up menu, stays on top. It takes no input: the window's handler
/// gets the pointer over it, and passes on what it likes.
pub const Embedded = struct {
    parent: *Surface,
    wl: *c.struct_wl_surface,
    sub: *c.struct_wl_subsurface,
    viewport: ?*c.struct_wp_viewport = null,
    /// Where it is in the window, laid out; empty hides it.
    rect: ui.Rect = .{},
    /// Told when the compositor is ready for the next buffer after one
    /// `attach` showed, with the frame callback's time.
    frame: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, time: u32) void } = null,
    /// The frame callback asked for by the last `attach`, until it is done.
    frame_cb: ?*c.struct_wl_callback = null,

    /// Moves it to `r` of the window, laid out, from the window's next
    /// frame. Buffers for it are `deviceSize` pixels.
    pub fn place(e: *Embedded, r: ui.Rect) void {
        if (std.meta.eql(r, e.rect)) return;
        e.rect = r;
        e.parent.dirty = true;
        if (r.w <= 0 or r.h <= 0) e.attach(null);
    }

    /// The size its buffers should be, in device pixels, for the window's
    /// scale: its hole in the window, exactly.
    pub fn deviceSize(e: *const Embedded) [2]i32 {
        const k = e.parent.hole(e.rect);
        return .{ k.x1 - k.x0, k.y1 - k.y0 };
    }

    /// Shows `buffer`, or nothing when null, damaged whole. A wl_buffer's
    /// release says when the compositor is done with it.
    pub fn attach(e: *Embedded, buffer: ?*c.struct_wl_buffer) void {
        const s = e.parent;
        c.wl_surface_attach(e.wl, buffer, 0, 0);
        if (buffer != null) {
            if (e.viewport) |v| {
                c.wp_viewport_set_destination(v, @max(1, s.onScreen(e.rect.w)), @max(1, s.onScreen(e.rect.h)));
            } else c.wl_surface_set_buffer_scale(e.wl, @intFromFloat(s.scale()));
            c.wl_surface_damage_buffer(e.wl, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
            // Only the newest frame callback is kept: it comes no earlier
            // than an older one would.
            if (e.frame_cb) |old| c.wl_callback_destroy(old);
            e.frame_cb = c.wl_surface_frame(e.wl);
            _ = c.wl_callback_add_listener(e.frame_cb, &frame_listener, e);
        }
        c.wl_surface_commit(e.wl);
    }

    pub fn destroy(e: *Embedded) void {
        const s = e.parent;
        for (s.embeds.items, 0..) |x, i| if (x == e) {
            _ = s.embeds.swapRemove(i);
            break;
        };
        s.dirty = true;
        // A callback still pending would be told of a frame after `e` is gone.
        if (e.frame_cb) |cb| c.wl_callback_destroy(cb);
        if (e.viewport) |v| c.wp_viewport_destroy(v);
        c.wl_subsurface_destroy(e.sub);
        c.wl_surface_destroy(e.wl);
        gpa.destroy(e);
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrameDone };

    fn onFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, time: u32) callconv(.c) void {
        const e: *Embedded = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        e.frame_cb = null;
        if (e.frame) |f| f.f(f.ctx, time);
    }
};

pub const Surface = struct {
    disp: *Display,
    handler: Handler,
    wl: *c.struct_wl_surface,
    /// A window's or a pop-up's; an overlay has `layer` instead.
    xdg_surface: ?*c.struct_xdg_surface = null,
    toplevel: ?*c.struct_xdg_toplevel = null,
    popup: ?*c.struct_xdg_popup = null,
    layer: ?*LayerSurface = null,
    parent: ?*Surface = null,
    decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,

    /// The size laid out, before the zoom.
    width: i32,
    height: i32,
    /// The smallest size, laid out, the window may be resized to.
    min_w: i32 = 0,
    min_h: i32 = 0,
    /// The window keeps its size: the compositor may not resize it.
    fixed: bool = false,
    /// A size the compositor asked for, on screen, taken when it
    /// configures the surface.
    pending: ?[2]i32 = null,
    /// The window covers the screen, and whether it will once the
    /// compositor configures the surface.
    fullscreen: bool = false,
    pending_fullscreen: bool = false,
    /// Its size, laid out, before it covered the screen, taken again
    /// after when the compositor leaves the size to it.
    windowed: ?[2]i32 = null,
    /// The largest size on screen that fits the compositor's screen, from
    /// configure_bounds.
    bounds: ?[2]i32 = null,
    scale120: u32 = 120,
    configured: bool = false,
    dirty: bool = true,
    /// The pixels each frame is painted into, kept for the next, when it
    /// cannot be painted straight into a buffer (see `present`).
    paint_pixels: std.ArrayList(u8) = .empty,
    /// Finds what each frame changes, for windows painted straight into
    /// their buffers, and the hashes of the frame last shown.
    tiles: ui.Paint.Tiles = .{ .gpa = gpa },
    shown_tiles: std.ArrayList(u64) = .empty,
    /// A frame has been committed, so pop-ups on it can be placed.
    shown: bool = false,
    /// A pop-up opened before its parent showed a frame: where it goes,
    /// asked for once the parent shows one (see `Display.popup`).
    waiting: ?struct { place: Display.Placement, grab: bool } = null,
    /// The frame callback for the buffer last shown, until it is done.
    frame_cb: ?*c.struct_wl_callback = null,
    buffers: [2]Buffer = .{ .{}, .{} },
    /// The window is active (has the keyboard).
    focused: bool = false,
    /// Its name for other programs, once it has one, and the
    /// zxdg_exported_v2 that keeps it (see `exportHandle`).
    handle: ?[:0]u8 = null,
    exported: ?*anyopaque = null,
    /// See `inhibitShortcuts`.
    shortcuts_inhibitor: ?*c.struct_zwp_keyboard_shortcuts_inhibitor_v1 = null,
    /// See `embed`.
    embeds: std.ArrayList(*Embedded) = .empty,

    const Buffer = struct {
        wl: ?*c.struct_wl_buffer = null,
        data: []u8 = &.{},
        width: i32 = 0,
        height: i32 = 0,
        /// A wl_shm format.
        format: u32 = 0,
        busy: bool = false,
        /// The hashes of the tiles it holds; empty when they are not
        /// known.
        tiles: std.ArrayList(u64) = .empty,
    };

    /// The scale the layout is drawn at: the output's, times the zoom.
    pub fn scale(s: *const Surface) f32 {
        // Without a viewport only whole scales can be shown.
        if (s.viewport == null) return @floatFromInt(@max(1, (s.scale120 + 119) / 120));
        return @as(f32, @floatFromInt(s.scale120)) / 120 * s.zoom();
    }

    /// How much the layout is enlarged on screen: the display's zoom for
    /// windows; menus, drawn in WayStep's menu fonts as WayStep's own
    /// are, are not zoomed.
    pub fn zoom(s: *const Surface) f32 {
        if (s.viewport == null or s.popup != null) return 1;
        return s.disp.zoom;
    }

    /// A length laid out, on screen.
    fn onScreen(s: *const Surface, v: i32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s.zoom()));
    }

    /// A length on screen, laid out.
    fn laidOut(s: *const Surface, v: i32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(v)) / s.zoom()));
    }

    pub fn redraw(s: *Surface) void {
        s.dirty = true;
    }

    /// After a `ui` pass for `e`: redraws when the pass changed something
    /// or `e` was more than the pointer moving, and clears `u.changed`.
    pub fn redrawAfter(s: *Surface, u: *ui.Context, e: ui.Event) void {
        if (u.changed or e != .motion) s.redraw();
        u.changed = false;
    }

    pub fn setTitle(s: *Surface, title: []const u8) void {
        const t = s.toplevel orelse return;
        const z = gpa.dupeSentinel(u8, title, 0) catch return;
        defer gpa.free(z);
        c.xdg_toplevel_set_title(t, z.ptr);
    }

    /// Makes this window a child of `parent`, such as a program's settings
    /// window of its main one, so the compositor can keep it over it.
    pub fn setParent(s: *Surface, parent: *Surface) void {
        const t = s.toplevel orelse return;
        c.xdg_toplevel_set_parent(t, parent.toplevel);
    }

    /// Asks for a new size (the compositor is not told; the next frame has
    /// it, as a client-chosen size). A fixed window keeps it as its only
    /// size.
    pub fn resize(s: *Surface, w: i32, h: i32) void {
        if (w == s.width and h == s.height) return;
        s.width = w;
        s.height = h;
        s.dirty = true;
        if (s.fixed) s.sizeHints();
    }

    /// Sets the smallest size the window may be, as its contents need for
    /// the font: grows it to that size if it is smaller, and cuts one
    /// larger than the screen to fit, if that size allows.
    pub fn setMinSize(s: *Surface, w: i32, h: i32) void {
        s.min_w = w;
        s.min_h = h;
        s.sizeHints();
        const fit = s.fitted();
        if (fit[0] != s.width or fit[1] != s.height) {
            s.width = fit[0];
            s.height = fit[1];
            s.dirty = true;
        }
    }

    /// The largest size, laid out, that fits the screen the window is on,
    /// or a pop-up's window; null when the compositor does not say.
    pub fn room(s: *const Surface) ?[2]i32 {
        var top = s;
        while (top.parent) |p| top = p;
        const b = top.bounds orelse return null;
        return .{ s.laidOut(b[0]), s.laidOut(b[1]) };
    }

    /// The window's size cut to the compositor's bounds, but no smaller
    /// than it may be.
    fn fitted(s: *const Surface) [2]i32 {
        var fit: [2]i32 = .{ s.width, s.height };
        if (s.bounds) |b| fit = .{ @min(fit[0], s.laidOut(b[0])), @min(fit[1], s.laidOut(b[1])) };
        return .{ @max(fit[0], s.min_w), @max(fit[1], s.min_h) };
    }

    /// Keeps the window at its size, which only `resize` changes.
    pub fn setFixed(s: *Surface) void {
        s.fixed = true;
        s.sizeHints();
    }

    /// Tells the compositor the sizes the window may be, on screen.
    fn sizeHints(s: *Surface) void {
        if (comptime has_layer_shell) if (s.layer) |l|
            c.zwlr_layer_surface_v1_set_size(l, @intCast(s.onScreen(s.width)), @intCast(s.onScreen(s.height)));
        const t = s.toplevel orelse return;
        if (s.fixed) {
            c.xdg_toplevel_set_min_size(t, s.onScreen(s.width), s.onScreen(s.height));
            c.xdg_toplevel_set_max_size(t, s.onScreen(s.width), s.onScreen(s.height));
        } else c.xdg_toplevel_set_min_size(t, s.onScreen(s.min_w), s.onScreen(s.min_h));
    }

    /// The zoom up to `z`, in quarter steps and at least 1, at which the
    /// window still fits the compositor's bounds; 1 without a viewport, as
    /// no zoom can be shown.
    pub fn fitZoom(s: *const Surface, z: f32) f32 {
        if (s.viewport == null) return 1;
        var fit = z;
        if (s.bounds) |b| for ([2]i32{ s.width, s.height }, b) |size, bound| if (bound > 0) {
            fit = @min(fit, @floor(@as(f32, @floatFromInt(bound)) / @as(f32, @floatFromInt(size)) * 4) / 4);
        };
        return @max(1, fit);
    }

    /// The pointer shape the surface's toolkit context asks for, unless a
    /// drag shows its own.
    fn showCursor(s: *Surface) void {
        const u = s.handler.ui orelse return;
        if (s.disp.dragging) return;
        s.setCursor(u.cursor);
    }

    /// Sets the pointer's look while it is over this surface.
    pub fn setCursor(s: *Surface, shape: ui.Context.Cursor) void {
        const d = s.disp;
        if (d.pointer_focus != s or shape == d.cursor_shape) return;
        if (shape == .none) {
            c.wl_pointer_set_cursor(d.pointer orelse return, d.enter_serial, null, 0, 0);
        } else c.wp_cursor_shape_device_v1_set_shape(d.cursor_device orelse return, d.enter_serial, @backingInt(shape));
        d.cursor_shape = shape;
    }

    /// Asks the compositor to show the window over the whole screen,
    /// without its frame, or as it was. `fullscreen` changes, and
    /// `Handler.fullscreened` is told, once it has.
    pub fn setFullscreen(s: *Surface, on: bool) void {
        const t = s.toplevel orelse return;
        if (on) c.xdg_toplevel_set_fullscreen(t, null) else c.xdg_toplevel_unset_fullscreen(t);
    }

    /// Asks the compositor for a name other programs can call the window
    /// by, so that a dialog they open for it, such as a desktop portal's
    /// file chooser, stays over it. `handle` has it once it comes, for the
    /// window's life. Nothing happens when the compositor has no
    /// xdg-foreign, or the program left out its header.
    pub fn exportHandle(s: *Surface) void {
        if (comptime !has_foreign) return;
        if (s.exported != null) return;
        const d = s.disp;
        const g = d.global("zxdg_exporter_v2") orelse return;
        const e: *c.struct_zxdg_exporter_v2 = @ptrCast(Display.bind(d.registry, g.name, &c.zxdg_exporter_v2_interface, 1) orelse return);
        defer c.zxdg_exporter_v2_destroy(e);
        const x = c.zxdg_exporter_v2_export_toplevel(e, s.wl) orelse return;
        s.exported = x;
        const Listener = struct {
            const listener: c.struct_zxdg_exported_v2_listener = .{ .handle = onHandle };
            fn onHandle(data: ?*anyopaque, _: ?*c.struct_zxdg_exported_v2, name: [*c]const u8) callconv(.c) void {
                const t: *Surface = @ptrCast(@alignCast(data));
                if (t.handle) |old| gpa.free(old);
                t.handle = gpa.dupeSentinel(u8, std.mem.span(name), 0) catch null;
            }
        };
        _ = c.zxdg_exported_v2_add_listener(x, &Listener.listener, s);
    }

    /// While `on`, asks the compositor to send the window every key while
    /// it has the keyboard, its own shortcuts too, so that a program can
    /// record a shortcut the compositor already uses. Nothing happens
    /// when the compositor has no keyboard-shortcuts-inhibit.
    pub fn inhibitShortcuts(s: *Surface, on: bool) void {
        if (!on) {
            if (s.shortcuts_inhibitor) |x| c.zwp_keyboard_shortcuts_inhibitor_v1_destroy(x);
            s.shortcuts_inhibitor = null;
            return;
        }
        if (s.shortcuts_inhibitor != null) return;
        const m = s.disp.shortcuts_inhibit_manager orelse return;
        const seat = s.disp.seat orelse return;
        s.shortcuts_inhibitor = c.zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(m, s.wl, seat);
    }

    /// A new embedded surface in the window, hidden until `place`d.
    pub fn embed(s: *Surface) !*Embedded {
        const d = s.disp;
        const sc = d.subcompositor orelse return error.NoSubcompositor;
        const wls = c.wl_compositor_create_surface(d.compositor.?) orelse return error.NoSurface;
        errdefer c.wl_surface_destroy(wls);
        const sub = c.wl_subcompositor_get_subsurface(sc, wls, s.wl) orelse return error.NoSurface;
        c.wl_subsurface_place_below(sub, s.wl);
        // It shows its own buffers as they come, not with the window's.
        c.wl_subsurface_set_desync(sub);
        // An empty input region: the pointer goes through to the window.
        const region = c.wl_compositor_create_region(d.compositor.?);
        c.wl_surface_set_input_region(wls, region);
        c.wl_region_destroy(region);
        const e = try gpa.create(Embedded);
        errdefer gpa.destroy(e);
        e.* = .{ .parent = s, .wl = wls, .sub = sub };
        if (s.viewport != null) if (d.viewporter) |vp| {
            e.viewport = c.wp_viewporter_get_viewport(vp, wls);
        };
        try s.embeds.append(gpa, e);
        return e;
    }

    /// `r` of the window, laid out, in the device pixels of its buffer, as
    /// `flush` rounds it.
    fn hole(s: *const Surface, r: ui.Rect) ui.Canvas.Clip {
        const dcv: ui.Canvas = .{ .width = 0, .height = 0, .pixels = &.{}, .scale = s.scale() };
        return .{ .x0 = dcv.dev(r.x), .y0 = dcv.dev(r.y), .x1 = dcv.dev(r.x + r.w), .y1 = dcv.dev(r.y + r.h) };
    }

    pub fn destroy(s: *Surface) void {
        const d = s.disp;
        while (s.embeds.items.len > 0) s.embeds.items[0].destroy();
        s.embeds.deinit(gpa);
        s.paint_pixels.deinit(gpa);
        s.tiles.deinit();
        s.shown_tiles.deinit(gpa);
        if (d.pointer_focus == s) d.pointer_focus = null;
        if (d.keyboard_focus == s) d.keyboard_focus = null;
        if (d.dnd_focus == s) d.dnd_focus = null;
        for (d.surfaces.items, 0..) |x, i| if (x == s) {
            _ = d.surfaces.swapRemove(i);
            break;
        };
        // Children first: a pop-up's own pop-ups.
        var i: usize = 0;
        while (i < d.surfaces.items.len) {
            const x = d.surfaces.items[i];
            if (x.parent == s) {
                x.destroy();
                i = 0;
            } else i += 1;
        }
        for (&s.buffers) |*b| if (b.wl) |w| {
            c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
            b.tiles.deinit(gpa);
        };
        // A callback still pending would be told of a frame after `s` is gone.
        if (s.frame_cb) |cb| c.wl_callback_destroy(cb);
        if (comptime has_foreign) if (s.exported) |x| c.zxdg_exported_v2_destroy(@ptrCast(x));
        if (s.handle) |h| gpa.free(h);
        if (s.shortcuts_inhibitor) |x| c.zwp_keyboard_shortcuts_inhibitor_v1_destroy(x);
        if (s.fractional) |f| c.wp_fractional_scale_v1_destroy(f);
        if (s.viewport) |v| c.wp_viewport_destroy(v);
        if (s.decoration) |dd| c.zxdg_toplevel_decoration_v1_destroy(dd);
        if (s.popup) |p| c.xdg_popup_destroy(p);
        if (s.toplevel) |t| c.xdg_toplevel_destroy(t);
        if (comptime has_layer_shell) if (s.layer) |l| c.zwlr_layer_surface_v1_destroy(l);
        if (s.xdg_surface) |x| c.xdg_surface_destroy(x);
        c.wl_surface_destroy(s.wl);
        gpa.destroy(s);
    }

    fn present(s: *Surface) void {
        s.dirty = false;
        defer image_cache.sweep();
        const sc = s.scale();
        const lw: u32 = @intCast(@max(s.width, 1));
        const lh: u32 = @intCast(@max(s.height, 1));
        const dw: i32 = @intCast(ui.Paint.devSize(lw, sc));
        const dh: i32 = @intCast(ui.Paint.devSize(lh, sc));
        // Painted straight into the buffer when the compositor takes the
        // canvas's pixels as they are. Embedded surfaces' holes need
        // alpha, and WayStep's source says wlroots' Vulkan renderer draws
        // nothing for ABGR8888 on the Asahi driver, so a window with them
        // is converted to ARGB8888.
        const direct = s.disp.shm_xbgr and s.embeds.items.len == 0;
        // While the compositor holds both buffers the frame waits, still
        // dirty, for the release that frees one: painted now, it would be
        // lost, and the window would show an older frame until something
        // else changed.
        const buf = s.buffer(dw, dh, if (direct) c.WL_SHM_FORMAT_XBGR8888 else c.WL_SHM_FORMAT_ARGB8888) orelse {
            s.dirty = true;
            return;
        };
        if (direct) {
            const changed = s.paintChanges(buf, lw, lh, sc) catch return;
            s.showCursor();
            // Nothing to show, but a configure may wait for a commit, and
            // a redraw the program asked for while painting for a frame.
            if (!changed) return s.commit();
            return s.show(buf, lw, lh);
        }
        s.shown_tiles.clearRetainingCapacity();
        var paint = ui.Paint.initIn(gpa, &s.paint_pixels, lw, lh, sc, &image_cache) catch return;
        defer paint.deinit();
        // What is painted over the rest lies over embedded surfaces'
        // holes.
        var over: [2]ui.Rect = undefined;
        var n_over: usize = 0;
        const top = s.handler.paint(s.handler.ctx, &paint);
        if (top) |r| {
            over[n_over] = r;
            n_over += 1;
        }
        if (s.handler.overlay) |f| if (f(s.handler.ctx, &paint)) |r| {
            over[n_over] = r;
            n_over += 1;
        };
        s.showCursor();
        paint.output(buf.data);
        if (s.embeds.items.len > 0) {
            // The holes are transparent, and the rest of the window
            // opaque, so the compositor need not blend it.
            const opaque_region = c.wl_compositor_create_region(s.disp.compositor.?);
            defer c.wl_region_destroy(opaque_region);
            c.wl_region_add(opaque_region, 0, 0, s.onScreen(@intCast(lw)), s.onScreen(@intCast(lh)));
            for (s.embeds.items) |e| {
                const r = e.rect;
                c.wl_subsurface_set_position(e.sub, s.onScreen(r.x), s.onScreen(r.y));
                if (r.w <= 0 or r.h <= 0) continue;
                paint.punch(buf.data, s.hole(r), over[0..n_over]);
                c.wl_region_subtract(opaque_region, s.onScreen(r.x), s.onScreen(r.y), s.onScreen(r.w), s.onScreen(r.h));
            }
            c.wl_surface_set_opaque_region(s.wl, opaque_region);
        }
        c.wl_surface_damage_buffer(s.wl, 0, 0, dw, dh);
        s.show(buf, lw, lh);
    }

    /// Paints into `buf` what differs in it from the window as it is now,
    /// and damages what differs from the frame shown; false when nothing
    /// does. The program paints twice: see Tiles.zig. A surface it first
    /// embeds here gets its hole in the next frame, which `Embedded.place`
    /// asked for.
    fn paintChanges(s: *Surface, buf: *Buffer, lw: u32, lh: u32, sc: f32) !bool {
        const t = &s.tiles;
        defer t.releaseImages();
        try t.record(buf.width, buf.height, .{ lw, lh, sc, s.zoom() });
        s.paintTiles(&.{}, lw, lh, sc);
        try t.compare(buf.tiles.items);
        try buf.tiles.resize(gpa, t.drawn.items.len);
        if (t.parts.items.len > 0) {
            s.paintTiles(buf.data, lw, lh, sc);
            t.finish(buf.tiles.items);
        }
        try t.changes(s.shown_tiles.items, buf.tiles.items, &t.parts);
        if (t.parts.items.len == 0) return false;
        for (t.parts.items) |p| c.wl_surface_damage_buffer(s.wl, p.x0, p.y0, p.x1 - p.x0, p.y1 - p.y0);
        s.shown_tiles.clearRetainingCapacity();
        try s.shown_tiles.appendSlice(gpa, buf.tiles.items);
        return true;
    }

    fn paintTiles(s: *Surface, pixels: []u8, lw: u32, lh: u32, sc: f32) void {
        var paint = ui.Paint.initTiles(gpa, pixels, &s.tiles, lw, lh, sc, &image_cache);
        defer paint.deinit();
        _ = s.handler.paint(s.handler.ctx, &paint);
        if (s.handler.overlay) |f| _ = f(s.handler.ctx, &paint);
    }

    /// Shows `buf`, which holds the window at `lw` x `lh`, where it is
    /// damaged.
    fn show(s: *Surface, buf: *Buffer, lw: u32, lh: u32) void {
        c.wl_surface_attach(s.wl, buf.wl, 0, 0);
        if (s.viewport) |v| {
            c.wp_viewport_set_destination(v, s.onScreen(@intCast(lw)), s.onScreen(@intCast(lh)));
        } else {
            c.wl_surface_set_buffer_scale(s.wl, @intFromFloat(s.scale()));
        }
        buf.busy = true;
        s.commit();
        if (!s.shown) {
            s.shown = true;
            for (s.disp.surfaces.items) |x| if (x.parent == s) if (x.waiting) |w| {
                x.waiting = null;
                x.placePopup(w.place, w.grab) catch {};
            };
        }
    }

    /// Commits, and paints again no sooner than the compositor's next
    /// frame.
    fn commit(s: *Surface) void {
        s.frame_cb = c.wl_surface_frame(s.wl);
        _ = c.wl_callback_add_listener(s.frame_cb, &frame_listener, s);
        c.wl_surface_commit(s.wl);
    }

    /// Makes `s` a pop-up over its parent, at `place`.
    fn placePopup(s: *Surface, place: Display.Placement, grab: bool) !void {
        const d = s.disp;
        const parent = s.parent.?;
        const parent_xdg = parent.xdg_surface orelse return error.NoPopupsOnOverlays;
        const pos = c.xdg_wm_base_create_positioner(d.wm_base.?) orelse return error.NoPositioner;
        defer c.xdg_positioner_destroy(pos);
        c.xdg_positioner_set_size(pos, s.width, s.height);
        // The anchor is in the parent's layout, which may be zoomed.
        var a = place.anchor;
        for (&a) |*v| v.* = parent.onScreen(v.*);
        c.xdg_positioner_set_anchor_rect(pos, a[0], a[1], @max(a[2], 1), @max(a[3], 1));
        if (place.beside) {
            c.xdg_positioner_set_anchor(pos, if (place.end) c.XDG_POSITIONER_ANCHOR_TOP_LEFT else c.XDG_POSITIONER_ANCHOR_TOP_RIGHT);
            c.xdg_positioner_set_gravity(pos, if (place.end) c.XDG_POSITIONER_GRAVITY_BOTTOM_LEFT else c.XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
        } else if (place.end) {
            c.xdg_positioner_set_anchor(pos, c.XDG_POSITIONER_ANCHOR_TOP_RIGHT);
            c.xdg_positioner_set_gravity(pos, c.XDG_POSITIONER_GRAVITY_BOTTOM_LEFT);
        } else {
            c.xdg_positioner_set_anchor(pos, c.XDG_POSITIONER_ANCHOR_TOP_LEFT);
            c.xdg_positioner_set_gravity(pos, c.XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
        }
        c.xdg_positioner_set_constraint_adjustment(pos, c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X | c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y);
        s.popup = c.xdg_surface_get_popup(s.xdg_surface, parent_xdg, pos);
        _ = c.xdg_popup_add_listener(s.popup.?, &popup_listener, s);
        if (grab) if (d.seat) |seat| c.xdg_popup_grab(s.popup.?, seat, d.input_serial);
        c.wl_surface_commit(s.wl);
    }

    /// A free buffer of the size and format, made when needed.
    fn buffer(s: *Surface, width: i32, height: i32, format: u32) ?*Buffer {
        for (&s.buffers) |*b| {
            if (b.busy) continue;
            if (b.wl != null and (b.width != width or b.height != height or b.format != format)) {
                c.wl_buffer_destroy(b.wl);
                _ = c.munmap(b.data.ptr, b.data.len);
                b.tiles.deinit(gpa);
                b.* = .{};
            }
            if (b.wl == null) {
                b.* = makeBuffer(s.disp, width, height, format) orelse return null;
            }
            return b;
        }
        return null;
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrameDone };

    fn onFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        s.frame_cb = null;
    }

    const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = onSurfaceConfigure };

    fn onSurfaceConfigure(data: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        c.xdg_surface_ack_configure(xs, serial);
        const switched = s.pending_fullscreen != s.fullscreen;
        s.fullscreen = s.pending_fullscreen;
        if (switched and s.fullscreen) s.windowed = .{ s.width, s.height };
        const size: ?[2]i32 = if (s.pending) |sz|
            .{ @max(s.laidOut(sz[0]), s.min_w), @max(s.laidOut(sz[1]), s.min_h) }
        else if (switched and !s.fullscreen) s.windowed
            // The bounds come with the first configure, often after the
            // program set its smallest size.
        else if (!s.configured and s.toplevel != null) s.fitted() else null;
        s.pending = null;
        if (size) |sz| {
            const lw, const lh = sz;
            if (!s.fixed and (lw != s.width or lh != s.height)) {
                s.width = lw;
                s.height = lh;
                if (s.handler.resized) |f| f(s.handler.ctx, lw, lh);
            }
        }
        // `run` paints: the first configure may come before the program
        // is ready to paint.
        s.configured = true;
        s.dirty = true;
        if (switched) if (s.handler.fullscreened) |f| f(s.handler.ctx, s.fullscreen);
    }

    const toplevel_listener: c.struct_xdg_toplevel_listener = .{
        .configure = onToplevelConfigure,
        .close = onClose,
        .configure_bounds = onConfigureBounds,
        .wm_capabilities = null,
    };

    /// The compositor's size for the window, taken with the surface's
    /// configure; zero leaves the size to the window.
    fn onToplevelConfigure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, states: ?*c.struct_wl_array) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (w > 0 and h > 0) s.pending = .{ w, h };
        s.pending_fullscreen = false;
        const a = states orelse return;
        if (a.size == 0) return;
        for (@as([*]const u32, @ptrCast(@alignCast(a.data)))[0 .. a.size / 4]) |st| {
            if (st == c.XDG_TOPLEVEL_STATE_FULLSCREEN) s.pending_fullscreen = true;
        }
    }

    /// The largest size the window should be, such as the screen's area
    /// less its panels.
    fn onConfigureBounds(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.bounds = if (w > 0 and h > 0) .{ w, h } else null;
    }

    fn onClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.disp.later(s, .close);
    }

    const popup_listener: c.struct_xdg_popup_listener = .{
        .configure = onPopupConfigure,
        .popup_done = onPopupDone,
        .repositioned = null,
    };

    fn onPopupConfigure(_: ?*anyopaque, _: ?*c.struct_xdg_popup, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}

    fn onPopupDone(data: ?*anyopaque, _: ?*c.struct_xdg_popup) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.disp.later(s, .close);
    }

    /// An overlay keeps the size it asked for, so a configure only says
    /// that it may be shown.
    fn onLayerConfigure(data: ?*anyopaque, l: ?*LayerSurface, serial: u32, _: u32, _: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        c.zwlr_layer_surface_v1_ack_configure(l, serial);
        if (s.configured) return;
        s.configured = true;
        s.dirty = true;
    }

    /// The compositor took the overlay away, as when its screen went.
    fn onLayerClosed(data: ?*anyopaque, _: ?*LayerSurface) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        s.disp.later(s, .close);
    }

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = onPreferredTransform,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    /// Buffers are drawn untransformed; the compositor rotates them.
    fn onPreferredTransform(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: u32) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (s.fractional != null) return;
        s.scale120 = @intCast(@max(1, factor) * 120);
        s.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, sv: u32) callconv(.c) void {
        const s: *Surface = @ptrCast(@alignCast(data));
        if (sv == s.scale120) return;
        s.scale120 = sv;
        s.dirty = true;
    }
};

fn makeBuffer(d: *Display, width: i32, height: i32, format: u32) ?Surface.Buffer {
    const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
    const fd = c.memfd_create("waystep-client", c.MFD_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    if (c.ftruncate(fd, @intCast(size)) != 0) return null;
    const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (p == c.MAP_FAILED) return null;
    const pool = c.wl_shm_create_pool(d.shm.?, fd, @intCast(size));
    defer c.wl_shm_pool_destroy(pool);
    var b: Surface.Buffer = .{
        .wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, format),
        .data = @as([*]u8, @ptrCast(p))[0..size],
        .width = width,
        .height = height,
        .format = format,
    };
    _ = c.wl_buffer_add_listener(b.wl, &buffer_listener, null);
    _ = &b;
    return b;
}

const buffer_listener: c.struct_wl_buffer_listener = .{ .release = onBufferRelease };

/// Buffers are found again by their wl_buffer: the listener data cannot
/// point into a Surface's array, which moves with nothing.
fn onBufferRelease(_: ?*anyopaque, wb: ?*c.struct_wl_buffer) callconv(.c) void {
    const d = the_display orelse return;
    for (d.surfaces.items) |s| for (&s.buffers) |*b| if (b.wl == wb) {
        b.busy = false;
        return;
    };
}

var the_display: ?*Display = null;

/// A global the compositor offers: its name and version for binding.
pub const Global = struct { name: u32, version: u32, interface: []const u8 };

pub const Display = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    /// The compositor takes XBGR8888 buffers, the canvas's own format.
    shm_xbgr: bool = false,
    seat: ?*c.struct_wl_seat = null,
    wm_base: ?*c.struct_xdg_wm_base = null,
    deco_manager: ?*c.struct_zxdg_decoration_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    ddm: ?*c.struct_wl_data_device_manager = null,
    activation: ?*c.struct_xdg_activation_v1 = null,
    shortcuts_inhibit_manager: ?*c.struct_zwp_keyboard_shortcuts_inhibit_manager_v1 = null,
    subcompositor: ?*c.struct_wl_subcompositor = null,
    /// zwp_linux_dmabuf_v1 and its default feedback, when the program
    /// includes the protocol and the compositor offers version 4.
    dmabuf: ?*anyopaque = null,
    dmabuf_feedback: ?*FeedbackReader = null,
    data_device: ?*c.struct_wl_data_device = null,
    /// Every global the compositor offers, for those the program binds
    /// itself (see `global`).
    globals: std.ArrayList(Global) = .empty,

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    /// The pointer's look set since it entered the surface, if any.
    cursor_shape: ?ui.Context.Cursor = null,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    /// Dead keys and Compose sequences, by the locale's table; null when
    /// it has none. Compiled at the first key press: the table has
    /// thousands of sequences, and compiling it took about a millisecond
    /// before a window could show.
    compose: ?*c.struct_xkb_compose_state = null,
    compose_loaded: bool = false,
    mods: Mods = .{},
    /// How much windows' layouts are enlarged on screen, for a font larger
    /// than they were laid out for (see `setZoom`).
    zoom: f32 = 1,
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    scroll_acc: f64 = 0,
    hscroll_acc: f64 = 0,
    /// The pointer frame's scrolling so far, for `Handler.precise`.
    axis: Precise.Axis = .{ .x = 0, .y = 0 },
    axis_changed: bool = false,
    pointer_focus: ?*Surface = null,
    keyboard_focus: ?*Surface = null,
    /// The serial of the last pointer enter (for the cursor), and of the
    /// last press or key (for pop-up grabs, drags and the clipboard).
    enter_serial: u32 = 0,
    input_serial: u32 = 0,
    buttons_held: u32 = 0,

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: i32 = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    surfaces: std.ArrayList(*Surface) = .empty,
    watches: std.ArrayList(Watch) = .empty,
    /// See `setHook`.
    hook: ?Hook = null,
    /// Closes asked for from inside listeners, run between dispatches, so a
    /// handler may destroy its surface.
    pending: std.ArrayList(struct { s: *Surface, what: enum { close } }) = .empty,

    // ---- clipboard and drag and drop ----
    selection: ?*Offer = null,
    /// Told when the clipboard changed: another program's data, or this
    /// one's once the compositor has it. The compositor tells only the
    /// program with the keyboard, so for others' data it comes with it.
    selection_changed: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,
    /// Offers announced and not yet claimed by a selection or a drag.
    new_offers: std.ArrayList(*Offer) = .empty,
    selection_source: ?*Source = null,
    drag_source: ?*Source = null,
    /// The drag over one of the surfaces, from the data device.
    dnd_offer: ?*Offer = null,
    dnd_focus: ?*Surface = null,
    dnd_serial: u32 = 0,
    dnd_x: i32 = 0,
    dnd_y: i32 = 0,
    /// A drag the program started and the compositor ignored,
    /// followed by hand (see the top of the file).
    manual_drag: bool = false,
    /// The program's own drag is under way, either way.
    dragging: bool = false,
    /// The compositor showed it took the drag: the pointer left for it,
    /// or a surface was told of it.
    compositor_drag: bool = false,
    /// Told when the program's own drag ends, dropped or not.
    drag_done: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,
    drag_icon: ?*c.struct_wl_surface = null,
    drag_icon_buffer: ?Surface.Buffer = null,
    drag_viewport: ?*c.struct_wp_viewport = null,
    running: bool = true,

    pub fn connect() !*Display {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const d = try gpa.create(Display);
        d.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
        };
        the_display = d;
        _ = c.wl_registry_add_listener(d.registry, &registry_listener, d);
        _ = c.wl_display_roundtrip(display);
        if (d.compositor == null or d.shm == null or d.wm_base == null) return error.MissingGlobals;
        d.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        d.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        if (d.ddm != null and d.seat != null) {
            d.data_device = c.wl_data_device_manager_get_data_device(d.ddm.?, d.seat.?);
            _ = c.wl_data_device_add_listener(d.data_device.?, &data_device_listener, d);
        }
        if (comptime has_dmabuf) if (d.dmabuf) |m| {
            if (c.zwp_linux_dmabuf_v1_get_default_feedback(@ptrCast(m))) |fb| d.dmabuf_feedback = FeedbackReader.create(fb);
        };
        _ = c.wl_display_roundtrip(display);
        return d;
    }

    // ---- buffers the GPU made ----

    /// The formats the compositor takes as dmabufs, or null when it takes
    /// none (or the program left out linux-dmabuf-v1): a headless
    /// compositor drawing on the CPU, for one.
    pub fn dmabufFeedback(d: *const Display) ?*const Dmabuf.Feedback {
        const r = d.dmabuf_feedback orelse return null;
        if (r.current.tranches.len == 0) return null;
        return &r.current;
    }

    /// Tells `f` each time the compositor's formats change, as when a
    /// window moves to a screen another GPU drives.
    pub fn onDmabufFeedback(d: *Display, ctx: *anyopaque, f: *const fn (ctx: *anyopaque, fb: *const Dmabuf.Feedback) void) void {
        const r = d.dmabuf_feedback orelse return;
        r.changed = .{ .ctx = ctx, .f = f };
    }

    /// A wl_buffer for a dmabuf of `planes`, which stay the caller's to
    /// close. Null when the compositor takes no dmabufs. The compositor
    /// ends the connection if it cannot import the buffer, so pick a
    /// format and modifier from `dmabufFeedback`.
    pub fn dmabufBuffer(d: *Display, width: i32, height: i32, fourcc: u32, modifier: u64, planes: []const Dmabuf.Plane) ?*c.struct_wl_buffer {
        if (comptime !has_dmabuf) return null;
        const m = d.dmabuf orelse return null;
        const params = c.zwp_linux_dmabuf_v1_create_params(@ptrCast(m)) orelse return null;
        defer c.zwp_linux_buffer_params_v1_destroy(params);
        for (planes, 0..) |p, i| c.zwp_linux_buffer_params_v1_add(params, p.fd, @intCast(i), p.offset, p.stride, @truncate(modifier >> 32), @truncate(modifier));
        return c.zwp_linux_buffer_params_v1_create_immed(params, width, height, fourcc, 0);
    }

    /// The global offering `interface`, such as
    /// "zwlr_foreign_toplevel_manager_v1", for the program to bind.
    pub fn global(d: *const Display, interface: []const u8) ?Global {
        for (d.globals.items) |g| if (std.mem.eql(u8, g.interface, interface)) return g;
        return null;
    }

    /// A new window, `width` x `height`, with WayStep's frame.
    pub fn window(d: *Display, handler: Handler, title: []const u8, app_id: [:0]const u8, width: i32, height: i32) !*Surface {
        const s = try d.newXdgSurface(handler, width, height);
        s.toplevel = c.xdg_surface_get_toplevel(s.xdg_surface);
        _ = c.xdg_toplevel_add_listener(s.toplevel.?, &Surface.toplevel_listener, s);
        s.setTitle(title);
        c.xdg_toplevel_set_app_id(s.toplevel.?, app_id.ptr);
        if (d.deco_manager) |m| {
            s.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(m, s.toplevel.?);
            c.zxdg_toplevel_decoration_v1_set_mode(s.decoration.?, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        c.wl_surface_commit(s.wl);
        return s;
    }

    /// An overlay, `width` x `height`, for a prompt that needs an answer
    /// at once, such as for a password: in the middle of the screen the
    /// pointer is on, above every window, with the keyboard to itself. It
    /// has no frame, cannot be moved, takes no pop-ups (`Display.popup`)
    /// and keeps its size but for `Surface.resize`. `namespace` tells the
    /// compositor what it is for. The handler's `close` is called if its
    /// screen goes away. Fails with NoLayerShell when the compositor has
    /// no layer shell, or the program left out its header.
    pub fn overlay(d: *Display, handler: Handler, namespace: [:0]const u8, width: i32, height: i32) !*Surface {
        if (comptime !has_layer_shell) return error.NoLayerShell;
        const g = d.global("zwlr_layer_shell_v1") orelse return error.NoLayerShell;
        const version = @min(g.version, 3);
        const shell: *c.struct_zwlr_layer_shell_v1 = @ptrCast(bind(d.registry, g.name, &c.zwlr_layer_shell_v1_interface, version) orelse return error.NoLayerShell);
        // The destroy request came with version 3.
        defer if (version >= 3) c.zwlr_layer_shell_v1_destroy(shell) else c.wl_proxy_destroy(@ptrCast(shell));
        const s = try d.newSurface(handler, width, height);
        errdefer s.destroy();
        const l = c.zwlr_layer_shell_v1_get_layer_surface(shell, s.wl, null, c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, namespace.ptr) orelse return error.NoSurface;
        s.layer = l;
        const Listener = struct {
            const listener: c.struct_zwlr_layer_surface_v1_listener = .{ .configure = Surface.onLayerConfigure, .closed = Surface.onLayerClosed };
        };
        _ = c.zwlr_layer_surface_v1_add_listener(l, &Listener.listener, s);
        // The middle of the whole screen, whatever room panels take.
        c.zwlr_layer_surface_v1_set_exclusive_zone(l, -1);
        c.zwlr_layer_surface_v1_set_keyboard_interactivity(l, c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE);
        s.setFixed();
        c.wl_surface_commit(s.wl);
        return s;
    }

    pub const Placement = struct {
        /// The rectangle on the parent the pop-up opens beside, in its
        /// logical pixels.
        anchor: [4]i32,
        /// true: to the right of the anchor, top edges level (a
        /// submenu); false: below the anchor's top left corner (a menu at
        /// the pointer).
        beside: bool = false,
        /// Growing to the left: below the anchor with right edges level,
        /// as a menu under a button at the end of a toolbar opens, or
        /// with `beside`, to the anchor's left, as its submenus open.
        end: bool = false,
    };

    /// A pop-up over `parent`, `width` x `height`. With `grab`, it takes
    /// the pointer and keyboard until dismissed, as menus do.
    pub fn popup(d: *Display, parent: *Surface, handler: Handler, width: i32, height: i32, place: Placement, grab: bool) !*Surface {
        const s = try d.newXdgSurface(handler, width, height);
        s.parent = parent;
        // The compositor keeps a pop-up on screen by where its parent is,
        // which it knows once the parent has shown a frame: a submenu
        // opened with its menu would go by a menu not yet placed.
        if (parent.shown) try s.placePopup(place, grab) else s.waiting = .{ .place = place, .grab = grab };
        return s;
    }

    fn newXdgSurface(d: *Display, handler: Handler, width: i32, height: i32) !*Surface {
        const s = try d.newSurface(handler, width, height);
        errdefer s.destroy();
        s.xdg_surface = c.xdg_wm_base_get_xdg_surface(d.wm_base.?, s.wl) orelse return error.NoSurface;
        _ = c.xdg_surface_add_listener(s.xdg_surface, &Surface.xdg_surface_listener, s);
        return s;
    }

    /// A surface with no role yet.
    fn newSurface(d: *Display, handler: Handler, width: i32, height: i32) !*Surface {
        const wls = c.wl_compositor_create_surface(d.compositor.?) orelse return error.NoSurface;
        const s = try gpa.create(Surface);
        s.* = .{
            .disp = d,
            .handler = handler,
            .wl = wls,
            .width = width,
            .height = height,
        };
        _ = c.wl_surface_add_listener(wls, &Surface.surface_listener, s);
        if (d.viewporter) |v| s.viewport = c.wp_viewporter_get_viewport(v, wls);
        if (d.fractional_manager) |m| if (s.viewport != null) {
            s.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, wls);
            _ = c.wp_fractional_scale_v1_add_listener(s.fractional.?, &Surface.fractional_listener, s);
        };
        try d.surfaces.append(gpa, s);
        // Its toolkit context's text fields copy and paste through the
        // display's clipboard.
        if (handler.ui) |u| u.clipboard = .{ .ctx = d, .set = clipboardSet, .request = clipboardRequest };
        return s;
    }

    /// Enlarges every window's layout by `z` on screen, as a larger font
    /// needs; the windows grow to keep their layouts. Menus open close,
    /// as they were placed for the old zoom.
    pub fn setZoom(d: *Display, z: f32) void {
        if (d.viewporter == null or z == d.zoom) return;
        d.zoom = z;
        for (d.surfaces.items) |s| {
            if (s.popup != null) {
                d.later(s, .close);
                continue;
            }
            s.sizeHints();
            s.dirty = true;
        }
    }

    /// Redraws every surface, as for a new font.
    pub fn redrawAll(d: *Display) void {
        for (d.surfaces.items) |s| s.dirty = true;
    }

    fn later(d: *Display, s: *Surface, what: @TypeOf(d.pending.items[0].what)) void {
        d.pending.append(gpa, .{ .s = s, .what = what }) catch {};
    }

    /// Runs `s`'s close handler once the event being handled is done, so
    /// a button in a window may close it.
    pub fn closeLater(d: *Display, s: *Surface) void {
        d.later(s, .close);
    }

    fn surfaceOf(d: *Display, wl: ?*c.struct_wl_surface) ?*Surface {
        const w = wl orelse return null;
        for (d.surfaces.items) |s| if (s.wl == w) return s;
        return null;
    }

    pub fn alive(d: *Display, s: *const Surface) bool {
        for (d.surfaces.items) |x| if (x == s) return true;
        return false;
    }

    // ---- the event loop ----

    /// Polls `fd` with the connection until `unwatch`.
    pub fn watch(d: *Display, fd: i32, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void) void {
        d.watches.append(gpa, .{ .fd = fd, .ctx = ctx, .ready = ready }) catch {};
    }

    /// Polls `fd` for `events`, such as POLLPRI for the mount table.
    pub fn watchEvents(d: *Display, fd: i32, events: i16, ctx: *anyopaque, ready: *const fn (ctx: *anyopaque, fd: i32) void) void {
        d.watches.append(gpa, .{ .fd = fd, .ctx = ctx, .ready = ready, .events = events }) catch {};
    }

    pub fn unwatch(d: *Display, fd: i32) void {
        for (d.watches.items) |*w| if (w.fd == fd) {
            w.dead = true;
        };
    }

    /// Runs `hook`'s event loop inside this one from the next poll, or
    /// stops running it when null.
    pub fn setHook(d: *Display, hook: ?Hook) void {
        d.hook = hook;
    }

    /// The keysym key `code` (an evdev code, as `Input.key` gives it)
    /// types with no modifiers in the first layout, such as `1` where
    /// Shift makes it `!`; 0 when there is none.
    pub fn baseKeysym(d: *const Display, code: u32) u32 {
        const k = d.keymap orelse return 0;
        var syms: [*c]const c.xkb_keysym_t = null;
        if (c.xkb_keymap_key_get_syms_by_level(k, code + 8, 0, 0, &syms) < 1) return 0;
        return syms[0];
    }

    pub fn quit(d: *Display) void {
        d.running = false;
    }

    /// Runs until `quit`.
    pub fn run(d: *Display) void {
        var fds: std.ArrayList(c.struct_pollfd) = .empty;
        defer fds.deinit(gpa);
        while (d.running) {
            d.runPending();
            if (!d.running) break;
            for (d.surfaces.items) |s| if (s.dirty and s.configured and s.frame_cb == null) s.present();
            while (c.wl_display_prepare_read(d.display) != 0) _ = c.wl_display_dispatch_pending(d.display);
            _ = c.wl_display_flush(d.display);
            // Drop the watches removed since the last poll.
            var i: usize = 0;
            while (i < d.watches.items.len) {
                if (d.watches.items[i].dead) _ = d.watches.orderedRemove(i) else i += 1;
            }
            fds.clearRetainingCapacity();
            fds.append(gpa, .{ .fd = c.wl_display_get_fd(d.display), .events = c.POLLIN, .revents = 0 }) catch {};
            fds.append(gpa, .{ .fd = d.repeat_fd, .events = c.POLLIN, .revents = 0 }) catch {};
            const n_watches = d.watches.items.len;
            for (d.watches.items) |w| fds.append(gpa, .{ .fd = w.fd, .events = w.events, .revents = 0 }) catch {};
            // The hook prepared is the one dispatched, even if it is
            // replaced meanwhile.
            const hook = d.hook;
            var timeout: i32 = -1;
            const hook_start = fds.items.len;
            if (hook) |h| {
                for (h.prepare(h.ctx, &timeout)) |p| fds.append(gpa, .{ .fd = p.fd, .events = p.events, .revents = 0 }) catch {};
            }
            const n = c.poll(fds.items.ptr, @intCast(fds.items.len), timeout);
            if (n < 0) {
                c.wl_display_cancel_read(d.display);
                if (std.c._errno().* != @backingInt(std.c.E.INTR)) return;
                if (hook) |h| h.dispatch(h.ctx, fds.items[hook_start..]);
                continue;
            }
            const items = fds.items;
            if (items[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(d.display) != 0) return;
            } else c.wl_display_cancel_read(d.display);
            if (items[0].revents & (c.POLLERR | c.POLLHUP) != 0) return;
            if (c.wl_display_dispatch_pending(d.display) < 0) return;
            if (items[1].revents & c.POLLIN != 0) d.repeatFired();
            // Watches added while handling these start next time round.
            for (0..n_watches) |k| {
                if (items[2 + k].revents == 0) continue;
                if (k >= d.watches.items.len) break;
                const w = d.watches.items[k];
                if (w.dead or w.fd != items[2 + k].fd) continue;
                w.ready(w.ctx, w.fd);
            }
            // Last, with no Wayland read prepared, so the hook's handlers
            // may use the connection as they like.
            if (hook) |h| h.dispatch(h.ctx, items[hook_start..]);
        }
    }

    fn runPending(d: *Display) void {
        while (d.pending.items.len > 0) {
            const p = d.pending.orderedRemove(0);
            if (!d.alive(p.s)) continue;
            switch (p.what) {
                .close => p.s.handler.close(p.s.handler.ctx),
            }
        }
    }

    // ---- activation ----

    /// Asks the compositor to bring `s` forward and give it the keyboard,
    /// as for a window opened again: an xdg-activation token for the last
    /// input, then activation with it.
    pub fn activate(d: *Display, s: *Surface) void {
        const act = d.activation orelse return;
        const tok = c.xdg_activation_v1_get_activation_token(act) orelse return;
        if (d.seat) |seat| c.xdg_activation_token_v1_set_serial(tok, d.input_serial, seat);
        if (d.keyboard_focus) |f| c.xdg_activation_token_v1_set_surface(tok, f.wl);
        const ctx = gpa.create(ActivateCtx) catch return;
        ctx.* = .{ .disp = d, .surface = s };
        _ = c.xdg_activation_token_v1_add_listener(tok, &token_listener, ctx);
        c.xdg_activation_token_v1_commit(tok);
    }

    /// Brings `s` forward with `token`, an activation token another
    /// program passed on, such as the one that opens a link in this one.
    pub fn activateWith(d: *Display, s: *Surface, token: [:0]const u8) void {
        if (d.activation) |act| c.xdg_activation_v1_activate(act, token.ptr, s.wl);
    }

    const ActivateCtx = struct { disp: *Display, surface: *Surface };
    const token_listener: c.struct_xdg_activation_token_v1_listener = .{ .done = onTokenDone };

    fn onTokenDone(data: ?*anyopaque, tok: ?*c.struct_xdg_activation_token_v1, token: [*c]const u8) callconv(.c) void {
        const ctx: *ActivateCtx = @ptrCast(@alignCast(data));
        defer gpa.destroy(ctx);
        defer c.xdg_activation_token_v1_destroy(tok);
        if (!ctx.disp.alive(ctx.surface)) return;
        c.xdg_activation_v1_activate(ctx.disp.activation.?, token, ctx.surface.wl);
    }

    // ---- the clipboard ----

    /// Puts `p` on the clipboard.
    pub fn setSelection(d: *Display, p: Payload) void {
        const dev = d.data_device orelse return;
        const s = Source.create(d, p, false) catch return;
        if (d.selection_source) |old| old.destroy();
        d.selection_source = s;
        c.wl_data_device_set_selection(dev, s.proxy, d.input_serial);
    }

    /// The clipboard holds the program's own data.
    pub fn ownsSelection(d: *const Display) bool {
        return d.selection_source != null;
    }

    /// The types on the clipboard.
    pub fn selectionHas(d: *const Display, mime: []const u8) bool {
        const o = d.selection orelse return false;
        return o.has(mime);
    }

    /// The clipboard's data of type `mime`, read as it arrives: `done(ctx,
    /// data)` gets all of it, or nothing when there is none. The data of
    /// the program's own clipboard is given at once.
    pub fn readSelection(d: *Display, mime: [:0]const u8, ctx: ?*anyopaque, done: *const fn (ctx: ?*anyopaque, data: []const u8) void) void {
        if (d.selection_source) |s| {
            for (s.mimes.items, s.datas.items) |m, data| if (std.mem.eql(u8, m, mime)) return done(ctx, data);
            return done(ctx, "");
        }
        const o = d.selection orelse return done(ctx, "");
        if (!o.has(mime)) return done(ctx, "");
        d.receive(o, mime, ctx, done);
    }

    /// The clipboard's data of type `mime`, waiting at most `timeout_ms`
    /// for another program to send it all, for code that must answer at
    /// once; null when there is none or it did not come. The caller frees
    /// it with the C allocator.
    pub fn readSelectionNow(d: *Display, mime: [:0]const u8, timeout_ms: i64) ?[]u8 {
        if (d.selection_source) |s| {
            for (s.mimes.items, s.datas.items) |m, data| if (std.mem.eql(u8, m, mime)) return gpa.dupe(u8, data) catch null;
            return null;
        }
        const o = d.selection orelse return null;
        if (!o.has(mime)) return null;
        var p: [2]i32 = undefined;
        if (c.pipe2(&p, c.O_CLOEXEC) != 0) return null;
        defer _ = c.close(p[0]);
        c.wl_data_offer_receive(o.proxy, mime.ptr, p[1]);
        _ = c.close(p[1]);
        _ = c.wl_display_flush(d.display);
        var out: std.ArrayList(u8) = .empty;
        const end = milliseconds() + timeout_ms;
        while (true) {
            var fd: c.struct_pollfd = .{ .fd = p[0], .events = c.POLLIN, .revents = 0 };
            const left = end - milliseconds();
            const ready = if (left > 0) c.poll(&fd, 1, @intCast(left)) else 0;
            if (ready < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            var buf: [16384]u8 = undefined;
            const n = if (ready > 0) c.read(p[0], &buf, buf.len) else -1;
            if (n == 0) return out.toOwnedSlice(gpa) catch null;
            if (n > 0) if (out.appendSlice(gpa, buf[0..@intCast(n)])) continue else |_| {};
            out.deinit(gpa);
            return null;
        }
    }

    fn milliseconds() i64 {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
    }

    /// The types on the clipboard, good until it changes.
    pub fn selectionTypes(d: *const Display) []const []const u8 {
        if (d.selection_source) |s| return @ptrCast(s.mimes.items);
        const o = d.selection orelse return &.{};
        return @ptrCast(o.mimes.items);
    }

    /// A toolkit context's clipboard (`ui.Context.Clipboard`).
    fn clipboardSet(ctx: *anyopaque, data: []const u8) void {
        const d: *Display = @ptrCast(@alignCast(ctx));
        d.setSelection(.{ .items = &.{
            .{ .mime = "text/plain;charset=utf-8", .data = data },
            .{ .mime = "text/plain", .data = data },
            .{ .mime = "UTF8_STRING", .data = data },
        } });
    }

    const ClipboardRequest = struct { disp: *Display, ui: *ui.Context };

    fn clipboardRequest(ctx: *anyopaque, u: *ui.Context) void {
        const d: *Display = @ptrCast(@alignCast(ctx));
        const r = gpa.create(ClipboardRequest) catch return;
        r.* = .{ .disp = d, .ui = u };
        const utf8 = "text/plain;charset=utf-8";
        d.readSelection(if (d.selectionHas(utf8)) utf8 else "text/plain", r, onClipboardText);
    }

    /// Gives the text to the context that asked, and draws its windows
    /// again, unless they have all closed meanwhile, which may have
    /// freed it.
    fn onClipboardText(ctx: ?*anyopaque, data: []const u8) void {
        const r: *ClipboardRequest = @ptrCast(@alignCast(ctx.?));
        defer gpa.destroy(r);
        var live = false;
        for (r.disp.surfaces.items) |s| if (s.handler.ui == r.ui) {
            live = true;
            s.redraw();
        };
        if (live) r.ui.received(data);
    }

    fn receive(d: *Display, o: *Offer, mime: [:0]const u8, ctx: ?*anyopaque, done: *const fn (ctx: ?*anyopaque, data: []const u8) void) void {
        var p: [2]i32 = undefined;
        if (c.pipe2(&p, c.O_CLOEXEC) != 0) return done(ctx, "");
        c.wl_data_offer_receive(o.proxy, mime.ptr, p[1]);
        _ = c.close(p[1]);
        _ = c.wl_display_flush(d.display);
        const r = gpa.create(Receive) catch {
            _ = c.close(p[0]);
            return done(ctx, "");
        };
        r.* = .{ .disp = d, .fd = p[0], .done = done, .ctx = ctx };
        d.watch(p[0], r, onReceive);
    }

    fn onReceive(ctx: *anyopaque, fd: i32) void {
        const r: *Receive = @ptrCast(@alignCast(ctx));
        var buf: [16384]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n > 0) {
            r.data.appendSlice(gpa, buf[0..@intCast(n)]) catch {};
            return;
        }
        if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) return;
        r.disp.unwatch(fd);
        _ = c.close(fd);
        r.done(r.ctx, r.data.items);
        r.data.deinit(gpa);
        gpa.destroy(r);
    }

    // ---- dragging out ----

    /// Starts dragging `p` out of `origin` with the button pressed now,
    /// showing `icon` under the pointer, `size` logical pixels (by
    /// default its own size) with its hot spot at logical (hx, hy). It is
    /// drawn at the device pixels of `origin`'s output, so an icon bigger
    /// than `size` stays sharp. `done` is told when the drag ends.
    pub fn startDrag(d: *Display, origin: *Surface, p: Payload, icon: ?*raster.Image, size: ?[2]u32, hx: i32, hy: i32, done: @TypeOf(d.drag_done)) void {
        d.dragging = true;
        d.manual_drag = false;
        d.drag_done = done;
        const dev = d.data_device orelse {
            d.manual_drag = true;
            return;
        };
        const s = Source.create(d, p, true) catch {
            d.manual_drag = true;
            return;
        };
        if (d.drag_source) |old| old.destroy();
        d.drag_source = s;
        c.wl_data_source_set_actions(s.proxy, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE);
        if (icon) |img| d.makeDragIcon(img, size orelse .{ img.width, img.height }, origin.scale(), hx, hy);
        c.wl_data_device_start_drag(dev, s.proxy, origin.wl, d.drag_icon, d.input_serial);
        // The compositor answers start_drag before this sync: when it has
        // not taken the drag by then, it ignored it.
        d.compositor_drag = false;
        const cb = c.wl_display_sync(d.display);
        _ = c.wl_callback_add_listener(cb, &drag_sync_listener, d);
    }

    const drag_sync_listener: c.struct_wl_callback_listener = .{ .done = onDragSync };

    fn onDragSync(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        if (d.dragging and !d.compositor_drag) d.manualDrag();
    }

    fn makeDragIcon(d: *Display, icon: *raster.Image, size: [2]u32, scale: f32, hx: i32, hy: i32) void {
        // Without a viewport only whole scales can be shown.
        const sc: f32 = if (d.viewporter == null) @max(1, @ceil(scale)) else scale;
        const lw: i32 = @intCast(@max(size[0], 1));
        const lh: i32 = @intCast(@max(size[1], 1));
        const w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(lw)) * sc))));
        const h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(lh)) * sc))));
        const img = if (icon.width == w and icon.height == h) icon.retain() else raster.smoothScaleImage(icon, @intCast(w), @intCast(h), .mitchell) catch return;
        defer img.release();
        const surf = c.wl_compositor_create_surface(d.compositor.?) orelse return;
        var b = makeBuffer(d, w, h, c.WL_SHM_FORMAT_ARGB8888) orelse {
            c.wl_surface_destroy(surf);
            return;
        };
        // Premultiplied ARGB, half transparent, as a drag shows the files.
        const ch = img.channels();
        const px = img.pixels();
        for (0..@as(usize, @intCast(w * h))) |i| {
            const a: u32 = (if (ch == 4) @as(u32, px[i * ch + 3]) else 255) * 180 / 255;
            const r: u32 = px[i * ch] * a / 255;
            const g: u32 = px[i * ch + 1] * a / 255;
            const bl: u32 = px[i * ch + 2] * a / 255;
            std.mem.writeInt(u32, b.data[i * 4 ..][0..4], (a << 24) | (r << 16) | (g << 8) | bl, .little);
        }
        if (d.viewporter) |vp| {
            d.drag_viewport = c.wp_viewporter_get_viewport(vp, surf);
            if (d.drag_viewport) |v| c.wp_viewport_set_destination(v, lw, lh);
        } else c.wl_surface_set_buffer_scale(surf, @intFromFloat(sc));
        // Since version 5 the hot spot is set apart from attaching.
        if (c.wl_proxy_get_version(@ptrCast(surf)) >= 5) {
            c.wl_surface_attach(surf, b.wl, 0, 0);
            c.wl_surface_offset(surf, -hx, -hy);
        } else c.wl_surface_attach(surf, b.wl, -hx, -hy);
        c.wl_surface_damage_buffer(surf, 0, 0, w, h);
        c.wl_surface_commit(surf);
        b.busy = true;
        d.drag_icon = surf;
        d.drag_icon_buffer = b;
    }

    fn dragEnded(d: *Display) void {
        if (!d.dragging) return;
        d.dragging = false;
        d.manual_drag = false;
        if (d.drag_viewport) |v| c.wp_viewport_destroy(v);
        d.drag_viewport = null;
        if (d.drag_icon) |s| c.wl_surface_destroy(s);
        d.drag_icon = null;
        if (d.drag_icon_buffer) |b| {
            if (b.wl) |w| c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
        }
        d.drag_icon_buffer = null;
        if (d.drag_done) |done| done.f(done.ctx);
        d.drag_done = null;
    }

    /// The compositor did not take the drag: follow it by hand.
    fn manualDrag(d: *Display) void {
        if (d.manual_drag or !d.dragging) return;
        d.manual_drag = true;
        if (d.drag_source) |s| s.destroy();
        if (d.drag_viewport) |v| c.wp_viewport_destroy(v);
        d.drag_viewport = null;
        if (d.drag_icon) |s| c.wl_surface_destroy(s);
        d.drag_icon = null;
        if (d.pointer_focus) |s| d.dndTo(s, .{ .enter = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    /// Sends a drag event to `s` and shows its answer with the cursor.
    fn dndTo(d: *Display, s: *Surface, ev: Dnd) void {
        const f = s.handler.dnd orelse return;
        // The program's own drags take their action from the keys.
        const reply = d.keysAction(f(s.handler.ctx, ev));
        // A drop may close the surface, such as a menu dropped on.
        if (!d.alive(s)) return;
        if (d.manual_drag) s.setCursor(switch (reply) {
            .none => .no_drop,
            .copy => .copy,
            .move => .move,
            .link => .alias,
        });
        if (d.dnd_offer) |o| if (d.dnd_focus == s) {
            const mime: ?[*:0]const u8 = if (reply != .none) "text/uri-list" else null;
            c.wl_data_offer_accept(o.proxy, d.dnd_serial, mime);
            const act = toWlAction(reply);
            c.wl_data_offer_set_actions(o.proxy, if (reply == .none) 0 else o.source_actions & (c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE), act);
        };
    }

    /// Cancels the program's own drag (Escape, or a press that shows
    /// the button was let go outside its windows).
    pub fn cancelDrag(d: *Display) void {
        if (!d.dragging) return;
        if (d.manual_drag) {
            if (d.pointer_focus) |s| {
                d.dndTo(s, .leave);
                s.setCursor(.default);
            }
        }
        if (d.drag_source) |s| s.destroy();
        d.dragEnded();
    }

    // ---- input ----

    fn send(d: *Display, s: ?*Surface, ev: Input) void {
        const t = s orelse return;
        t.handler.input(t.handler.ctx, ev);
        // The handler may have destroyed its surface.
        if (d.alive(t)) t.showCursor();
    }

    /// The state of the Compose table for the user's locale, as setlocale
    /// would name it.
    fn newCompose(xkb: ?*c.struct_xkb_context) ?*c.struct_xkb_compose_state {
        const locale: [*c]const u8 = for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
            const v = c.getenv(name);
            if (v != null and v[0] != 0) break v;
        } else "C";
        const table = c.xkb_compose_table_new_from_locale(xkb, locale, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return null;
        // The state holds it.
        defer c.xkb_compose_table_unref(table);
        return c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS);
    }

    /// Sends a key pressed or, with `repeat`, held. Returns whether it may
    /// repeat: a key of a Compose sequence, such as a dead key, does not.
    fn keyEvent(d: *Display, key: u32, repeat: bool) bool {
        const st = d.xkb_state orelse return false;
        const code = key + 8;
        var sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [64]u8 = undefined;
        var n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        if (sym == c.XKB_KEY_Escape and d.dragging) {
            d.cancelDrag();
            return false;
        }
        var composed = false;
        if (!d.compose_loaded) {
            d.compose_loaded = true;
            d.compose = newCompose(d.xkb);
        }
        if (d.compose) |cs| if (!repeat and c.xkb_compose_state_feed(cs, sym) == c.XKB_COMPOSE_FEED_ACCEPTED) {
            switch (c.xkb_compose_state_get_status(cs)) {
                // Part of a sequence, or the key that broke one off, which
                // is dropped with it, as in GTK.
                c.XKB_COMPOSE_COMPOSING => return false,
                c.XKB_COMPOSE_CANCELLED => {
                    c.xkb_compose_state_reset(cs);
                    return false;
                },
                c.XKB_COMPOSE_COMPOSED => {
                    sym = c.xkb_compose_state_get_one_sym(cs);
                    n = c.xkb_compose_state_get_utf8(cs, &utf8, utf8.len);
                    c.xkb_compose_state_reset(cs);
                    composed = true;
                },
                else => {},
            }
        };
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        d.send(d.keyboard_focus, .{ .key = .{ .sym = sym, .mods = d.mods, .utf8 = utf8[0..len], .code = key, .repeat = repeat } });
        return !composed;
    }

    fn sendPrecise(s: ?*Surface, ev: Precise) void {
        const t = s orelse return;
        const f = t.handler.precise orelse return;
        f(t.handler.ctx, ev);
    }

    fn repeatFired(d: *Display) void {
        var expirations: u64 = 0;
        if (c.read(d.repeat_fd, &expirations, 8) != 8) return;
        if (d.repeat_key == 0) return;
        _ = d.keyEvent(d.repeat_key, true);
    }

    fn setRepeat(d: *Display, key: u32) void {
        d.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and d.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(d.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(d.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, d.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(d.repeat_fd, 0, &spec, null);
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (gpa.dupe(u8, iface)) |copy| {
            d.globals.append(gpa, .{ .name = name, .version = version, .interface = copy }) catch gpa.free(copy);
        } else |_| {}
        if (comptime has_dmabuf) if (eql(u8, iface, "zwp_linux_dmabuf_v1") and version >= 4) {
            d.dmabuf = bind(reg, name, &c.zwp_linux_dmabuf_v1_interface, 4);
        };
        if (eql(u8, iface, "wl_compositor")) {
            d.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_subcompositor")) {
            d.subcompositor = @ptrCast(bind(reg, name, &c.wl_subcompositor_interface, 1));
        } else if (eql(u8, iface, "wl_shm")) {
            d.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
            _ = c.wl_shm_add_listener(d.shm.?, &shm_listener, d);
        } else if (eql(u8, iface, "wl_seat") and d.seat == null) {
            d.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(d.seat.?, &seat_listener, d);
        } else if (eql(u8, iface, "xdg_wm_base")) {
            d.wm_base = @ptrCast(bind(reg, name, &c.xdg_wm_base_interface, @min(version, 4)));
            _ = c.xdg_wm_base_add_listener(d.wm_base.?, &wm_base_listener, d);
        } else if (eql(u8, iface, "zxdg_decoration_manager_v1")) {
            d.deco_manager = @ptrCast(bind(reg, name, &c.zxdg_decoration_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            d.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            d.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            d.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "xdg_activation_v1")) {
            d.activation = @ptrCast(bind(reg, name, &c.xdg_activation_v1_interface, 1));
        } else if (eql(u8, iface, "zwp_keyboard_shortcuts_inhibit_manager_v1")) {
            d.shortcuts_inhibit_manager = @ptrCast(bind(reg, name, &c.zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wl_data_device_manager")) {
            d.ddm = @ptrCast(bind(reg, name, &c.wl_data_device_manager_interface, @min(version, 3)));
        }
    }

    fn onGlobalRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}

    const shm_listener: c.struct_wl_shm_listener = .{ .format = onShmFormat };

    fn onShmFormat(data: ?*anyopaque, _: ?*c.struct_wl_shm, format: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (format == c.WL_SHM_FORMAT_XBGR8888) d.shm_xbgr = true;
    }

    const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = onPing };

    fn onPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
        c.xdg_wm_base_pong(base, serial);
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and d.pointer == null) {
            d.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(d.pointer.?, &pointer_listener, d);
            if (d.cursor_shape_manager) |m| d.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, d.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and d.keyboard == null) {
            d.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(d.keyboard.?, &keyboard_listener, d);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A coordinate on surface `s`, in its layout before the zoom.
    fn fixed(s: ?*const Surface, v: c.wl_fixed_t) i32 {
        const z: f64 = if (s) |x| x.zoom() else 1;
        return @intFromFloat(@floor(c.wl_fixed_to_double(v) / z));
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, wls: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.enter_serial = serial;
        d.cursor_shape = null;
        d.pointer_focus = d.surfaceOf(wls);
        d.pointer_x = fixed(d.pointer_focus, x);
        d.pointer_y = fixed(d.pointer_focus, y);
        const s = d.pointer_focus orelse return;
        s.setCursor(.default);
        if (d.manual_drag) return d.dndTo(s, .{ .enter = .{ .x = d.pointer_x, .y = d.pointer_y } });
        d.send(s, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const s = d.pointer_focus;
        d.pointer_focus = null;
        if (d.dragging and !d.manual_drag) d.compositor_drag = true;
        if (d.manual_drag) {
            if (s) |t| d.dndTo(t, .leave);
            return;
        }
        d.send(s, .leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.pointer_x = fixed(d.pointer_focus, x);
        d.pointer_y = fixed(d.pointer_focus, y);
        if (d.manual_drag) {
            if (d.pointer_focus) |s| d.dndTo(s, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
            return;
        }
        d.send(d.pointer_focus, .{ .motion = .{ .x = d.pointer_x, .y = d.pointer_y } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
        if (pressed) d.input_serial = serial;
        if (d.dragging) {
            d.manualDrag();
            if (pressed) {
                // The button that dragged was let go outside the windows.
                d.cancelDrag();
            } else {
                if (d.pointer_focus) |s| {
                    d.dndTo(s, .{ .drop = .{ .x = d.pointer_x, .y = d.pointer_y, .uris = null, .action = d.dropAction() } });
                    if (d.alive(s)) s.setCursor(.default);
                }
                d.dragEnded();
                return;
            }
        }
        if (pressed) {
            // The compositor dismisses grabbing pop-ups on presses outside
            // this client; a press on one of its other surfaces is ours to
            // dismiss them on, before the press acts (and may open another).
            const on_popup = if (d.pointer_focus) |s| s.popup != null else false;
            if (!on_popup) for (d.surfaces.items) |s| if (s.popup != null) {
                s.handler.close(s.handler.ctx);
                break;
            };
            d.send(d.pointer_focus, .{ .press = .{ .x = d.pointer_x, .y = d.pointer_y, .button = button, .time = time, .mods = d.mods } });
        } else {
            d.send(d.pointer_focus, .{ .release = .{ .x = d.pointer_x, .y = d.pointer_y, .button = button } });
        }
    }

    /// What the modifiers make of `a`, a drop the target takes, during the
    /// program's own drag.
    fn keysAction(d: *const Display, a: Action) Action {
        if (a == .none or !d.dragging) return a;
        if (d.mods.alt or (d.mods.ctrl and d.mods.shift)) return .link;
        if (d.mods.ctrl) return .copy;
        return a;
    }

    /// The action a manual drop takes from the modifiers: Ctrl copies,
    /// Alt (or Ctrl+Shift) links, else the target decides (`move`).
    fn dropAction(d: *const Display) Action {
        if (d.mods.alt or (d.mods.ctrl and d.mods.shift)) return .link;
        if (d.mods.ctrl) return .copy;
        return .move;
    }

    fn onPointerAxis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const v = c.wl_fixed_to_double(value);
        // A wheel notch is 10 units by convention.
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) {
            d.scroll_acc += v / 10;
        } else d.hscroll_acc += v / 10;
        // In the surface's pixels, which the zoom enlarged.
        const z: f64 = if (d.pointer_focus) |s| s.zoom() else 1;
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) d.axis.dy += v / z else d.axis.dx += v / z;
        d.axis_changed = true;
    }

    fn onPointerFrame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.axis_changed) {
            var a = d.axis;
            a.x = d.pointer_x;
            a.y = d.pointer_y;
            d.axis = .{ .x = 0, .y = 0 };
            d.axis_changed = false;
            sendPrecise(d.pointer_focus, .{ .axis = a });
        }
        inline for (.{ .{ "scroll_acc", false }, .{ "hscroll_acc", true } }) |a| {
            const steps: i32 = @intFromFloat(std.math.trunc(@field(d, a[0])));
            if (steps != 0) {
                @field(d, a[0]) -= @floatFromInt(steps);
                d.send(d.pointer_focus, .{ .scroll = .{ .x = d.pointer_x, .y = d.pointer_y, .steps = steps, .horizontal = a[1] } });
            }
        }
    }

    fn onAxisSource(data: ?*anyopaque, _: ?*c.struct_wl_pointer, source: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.axis.source = switch (source) {
            c.WL_POINTER_AXIS_SOURCE_WHEEL => .wheel,
            c.WL_POINTER_AXIS_SOURCE_FINGER => .finger,
            c.WL_POINTER_AXIS_SOURCE_CONTINUOUS => .continuous,
            c.WL_POINTER_AXIS_SOURCE_WHEEL_TILT => .wheel_tilt,
            else => .unknown,
        };
        d.axis_changed = true;
    }
    fn onAxisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.scroll_acc = 0;
        d.hscroll_acc = 0;
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) d.axis.stop_y = true else d.axis.stop_x = true;
        d.axis_changed = true;
    }
    fn onAxisDiscrete(data: ?*anyopaque, _: ?*c.struct_wl_pointer, axis: u32, notches: i32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) d.axis.notches_y += notches else d.axis.notches_x += notches;
        d.axis_changed = true;
    }

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(d.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (d.xkb_state) |s| c.xkb_state_unref(s);
        if (d.keymap) |k| c.xkb_keymap_unref(k);
        d.keymap = keymap;
        d.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, wls: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.input_serial = serial;
        d.keyboard_focus = d.surfaceOf(wls);
        if (d.keyboard_focus) |s| {
            s.focused = true;
            d.send(s, .{ .focus = true });
        }
    }

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.setRepeat(0);
        if (d.compose) |cs| c.xkb_compose_state_reset(cs);
        if (d.keyboard_focus) |s| {
            s.focused = false;
            d.send(s, .{ .focus = false });
        }
        d.keyboard_focus = null;
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            d.input_serial = serial;
            const repeats = d.keyEvent(key, false) and
                if (d.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            d.setRepeat(if (repeats) key else 0);
        } else {
            if (key == d.repeat_key) d.setRepeat(0);
            const sym = if (d.xkb_state) |st| c.xkb_state_key_get_one_sym(st, key + 8) else 0;
            sendPrecise(d.keyboard_focus, .{ .key_release = .{ .sym = sym, .mods = d.mods, .code = key } });
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const st = d.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        d.mods = .{
            .shift = active(st, c.XKB_MOD_NAME_SHIFT),
            .ctrl = active(st, c.XKB_MOD_NAME_CTRL),
            .alt = active(st, c.XKB_MOD_NAME_ALT),
            .super = active(st, c.XKB_MOD_NAME_LOGO),
        };
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.repeat_rate = rate;
        d.repeat_delay = delay;
    }

    // ---- the data device ----

    const data_device_listener: c.struct_wl_data_device_listener = .{
        .data_offer = onDataOffer,
        .enter = onDndEnter,
        .leave = onDndLeave,
        .motion = onDndMotion,
        .drop = onDndDrop,
        .selection = onSelection,
    };

    const offer_listener: c.struct_wl_data_offer_listener = .{
        .offer = onOfferMime,
        .source_actions = onOfferSourceActions,
        .action = onOfferAction,
    };

    fn onDataOffer(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const o = gpa.create(Offer) catch return;
        o.* = .{ .proxy = proxy.? };
        _ = c.wl_data_offer_add_listener(proxy, &offer_listener, o);
        d.new_offers.append(gpa, o) catch {};
    }

    /// The announced offer for `proxy`, taken off the new list.
    fn claim(d: *Display, proxy: ?*c.struct_wl_data_offer) ?*Offer {
        const p = proxy orelse return null;
        for (d.new_offers.items, 0..) |o, i| if (o.proxy == p) {
            _ = d.new_offers.swapRemove(i);
            return o;
        };
        return null;
    }

    fn onOfferMime(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, mime: [*c]const u8) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.mimes.append(gpa, gpa.dupe(u8, std.mem.span(mime)) catch return) catch {};
    }

    fn onOfferSourceActions(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, actions: u32) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.source_actions = actions;
    }

    fn onOfferAction(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, action: u32) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        o.action = action;
    }

    fn onDndEnter(data: ?*anyopaque, _: ?*c.struct_wl_data_device, serial: u32, wls: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.dragging and !d.manual_drag) d.compositor_drag = true;
        if (d.dnd_offer) |o| o.destroy();
        d.dnd_offer = d.claim(proxy);
        d.dnd_serial = serial;
        d.dnd_focus = d.surfaceOf(wls);
        d.dnd_x = fixed(d.dnd_focus, x);
        d.dnd_y = fixed(d.dnd_focus, y);
        const s = d.dnd_focus orelse return;
        if (d.dnd_offer) |o| if (!o.has("text/uri-list")) {
            c.wl_data_offer_accept(o.proxy, serial, null);
            return;
        };
        d.dndTo(s, .{ .enter = .{ .x = d.dnd_x, .y = d.dnd_y } });
    }

    fn onDndLeave(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.dnd_focus) |s| d.dndTo(s, .leave);
        d.dnd_focus = null;
        if (d.dnd_offer) |o| o.destroy();
        d.dnd_offer = null;
    }

    fn onDndMotion(data: ?*anyopaque, _: ?*c.struct_wl_data_device, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        d.dnd_x = fixed(d.dnd_focus, x);
        d.dnd_y = fixed(d.dnd_focus, y);
        const s = d.dnd_focus orelse return;
        const o = d.dnd_offer orelse return;
        if (!o.has("text/uri-list")) return;
        d.dndTo(s, .{ .motion = .{ .x = d.dnd_x, .y = d.dnd_y } });
    }

    const DropCtx = struct { disp: *Display, surface: *Surface, offer: *Offer, x: i32, y: i32, action: Action };

    fn onDndDrop(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        const s = d.dnd_focus orelse return;
        const o = d.dnd_offer orelse return;
        d.dnd_offer = null;
        d.dnd_focus = null;
        const action = fromWlAction(o.action);
        if (action == .none or !o.has("text/uri-list")) {
            d.dndTo(s, .leave);
            o.destroy();
            return;
        }
        if (d.drag_source != null) {
            // The program's own drag: its source knows the files.
            // Reading them through the pipe would wait on this very loop.
            if (s.handler.dnd) |f| _ = f(s.handler.ctx, .{ .drop = .{ .x = d.dnd_x, .y = d.dnd_y, .uris = null, .action = d.keysAction(action) } });
            c.wl_data_offer_finish(o.proxy);
            o.destroy();
            return;
        }
        const ctx = gpa.create(DropCtx) catch return;
        ctx.* = .{ .disp = d, .surface = s, .offer = o, .x = d.dnd_x, .y = d.dnd_y, .action = action };
        d.receive(o, "text/uri-list", ctx, onDropData);
    }

    fn onDropData(ctx_: ?*anyopaque, bytes: []const u8) void {
        const ctx: *DropCtx = @ptrCast(@alignCast(ctx_));
        defer gpa.destroy(ctx);
        const d = ctx.disp;
        if (d.alive(ctx.surface)) if (ctx.surface.handler.dnd) |f| {
            _ = f(ctx.surface.handler.ctx, .{ .drop = .{ .x = ctx.x, .y = ctx.y, .uris = bytes, .action = ctx.action } });
        };
        c.wl_data_offer_finish(ctx.offer.proxy);
        ctx.offer.destroy();
    }

    fn onSelection(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
        const d: *Display = @ptrCast(@alignCast(data));
        if (d.selection) |o| o.destroy();
        d.selection = d.claim(proxy);
        if (d.selection_changed) |ch| ch.f(ch.ctx);
    }
};

fn toWlAction(a: Action) u32 {
    return switch (a) {
        .none => 0,
        .copy => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
        .move => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE,
        // Wayland has no link action: a link is offered as a copy.
        .link => c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
    };
}

fn fromWlAction(a: u32) Action {
    if (a & c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE != 0) return .move;
    if (a & c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY != 0) return .copy;
    return .none;
}
