//! The sound server's outputs, inputs and playing programs, through
//! libpulse, as GNOME and KDE reach PipeWire (through pipewire-pulse) or
//! PulseAudio, for the control centre's Sound page; waystep-volume uses
//! `level` and `withLevel`.
//! libpulse runs its own thread; callers hold `lock` while they read the
//! lists or change something, and the thread writes `wake_fd` (an
//! eventfd) when the lists change.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub const Device = struct {
    index: u32,
    name: [:0]u8,
    description: []u8,
    volume: c.pa_cvolume,
    map: c.pa_channel_map,
    mute: bool,

    fn deinit(d: *Device) void {
        gpa.free(d.name);
        gpa.free(d.description);
    }
};

/// A program playing sound (a sink input).
pub const Stream = struct {
    index: u32,
    sink: u32,
    /// The program's name, and what it plays.
    app: []u8,
    media: []u8,
    volume: c.pa_cvolume,
    mute: bool,

    fn deinit(s: *Stream) void {
        gpa.free(s.app);
        gpa.free(s.media);
    }
};

pub const State = enum { connecting, ready, failed };

pub const Mixer = struct {
    ml: ?*c.pa_threaded_mainloop = null,
    ctx: ?*c.pa_context = null,
    wake_fd: i32 = -1,
    state: State = .connecting,
    sinks: std.ArrayList(Device) = .empty,
    sources: std.ArrayList(Device) = .empty,
    streams: std.ArrayList(Stream) = .empty,
    default_sink: ?[:0]u8 = null,
    default_source: ?[:0]u8 = null,
    /// Lists being received; each replaces its list at its end.
    new_sinks: std.ArrayList(Device) = .empty,
    new_sources: std.ArrayList(Device) = .empty,
    new_streams: std.ArrayList(Stream) = .empty,

    /// Starts the thread and connects; `m` must not move.
    pub fn start(m: *Mixer, wake_fd: i32) void {
        m.wake_fd = wake_fd;
        if (m.ml == null) {
            m.ml = c.pa_threaded_mainloop_new() orelse return m.fail();
            if (c.pa_threaded_mainloop_start(m.ml) < 0) return m.fail();
        }
        m.lock();
        defer m.unlock();
        m.connect();
    }

    /// Connects again after the server went away.
    pub fn retry(m: *Mixer) void {
        if (m.ml == null) return m.start(m.wake_fd);
        m.lock();
        defer m.unlock();
        m.connect();
    }

    fn connect(m: *Mixer) void {
        if (m.ctx) |ctx| {
            c.pa_context_set_state_callback(ctx, null, null);
            c.pa_context_disconnect(ctx);
            c.pa_context_unref(ctx);
            m.ctx = null;
        }
        m.state = .connecting;
        const ctx = c.pa_context_new(c.pa_threaded_mainloop_get_api(m.ml), "WayStep Control Centre") orelse return m.fail();
        m.ctx = ctx;
        c.pa_context_set_state_callback(ctx, onState, m);
        c.pa_context_set_subscribe_callback(ctx, onEvent, m);
        if (c.pa_context_connect(ctx, null, c.PA_CONTEXT_NOAUTOSPAWN, null) < 0) m.fail();
    }

    fn fail(m: *Mixer) void {
        m.state = .failed;
        m.wake();
    }

    pub fn lock(m: *Mixer) void {
        if (m.ml) |ml| c.pa_threaded_mainloop_lock(ml);
    }

    pub fn unlock(m: *Mixer) void {
        if (m.ml) |ml| c.pa_threaded_mainloop_unlock(ml);
    }

    fn wake(m: *Mixer) void {
        const one: u64 = 1;
        _ = c.write(m.wake_fd, &one, 8);
    }

    pub fn defaultSink(m: *const Mixer) ?usize {
        for (m.sinks.items, 0..) |d, i| if (std.mem.eql(u8, d.name, m.default_sink orelse "")) return i;
        return null;
    }

    pub fn defaultSource(m: *const Mixer) ?usize {
        for (m.sources.items, 0..) |d, i| if (std.mem.eql(u8, d.name, m.default_source orelse "")) return i;
        return null;
    }

    pub fn sinkAt(m: *const Mixer, index: u32) ?usize {
        for (m.sinks.items, 0..) |d, i| if (d.index == index) return i;
        return null;
    }

    // ---- changes; hold the lock ----

    fn done(op: ?*c.pa_operation) void {
        if (op) |o| c.pa_operation_unref(o);
    }

    pub fn setVolume(m: *Mixer, kind: enum { sink, source, stream }, index: u32, v: *const c.pa_cvolume) void {
        const ctx = m.ctx orelse return;
        done(switch (kind) {
            .sink => c.pa_context_set_sink_volume_by_index(ctx, index, v, null, null),
            .source => c.pa_context_set_source_volume_by_index(ctx, index, v, null, null),
            .stream => c.pa_context_set_sink_input_volume(ctx, index, v, null, null),
        });
    }

    pub fn setMute(m: *Mixer, kind: enum { sink, source, stream }, index: u32, mute: bool) void {
        const ctx = m.ctx orelse return;
        const on: c_int = @intFromBool(mute);
        done(switch (kind) {
            .sink => c.pa_context_set_sink_mute_by_index(ctx, index, on, null, null),
            .source => c.pa_context_set_source_mute_by_index(ctx, index, on, null, null),
            .stream => c.pa_context_set_sink_input_mute(ctx, index, on, null, null),
        });
    }

    pub fn setDefault(m: *Mixer, kind: enum { sink, source }, name: [:0]const u8) void {
        const ctx = m.ctx orelse return;
        done(switch (kind) {
            .sink => c.pa_context_set_default_sink(ctx, name.ptr, null, null),
            .source => c.pa_context_set_default_source(ctx, name.ptr, null, null),
        });
    }

    pub fn moveStream(m: *Mixer, stream: u32, sink: u32) void {
        const ctx = m.ctx orelse return;
        done(c.pa_context_move_sink_input_by_index(ctx, stream, sink, null, null));
    }

    // ---- libpulse's thread ----

    fn onState(ctx: ?*c.pa_context, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        switch (c.pa_context_get_state(ctx)) {
            c.PA_CONTEXT_READY => {
                m.state = .ready;
                done(c.pa_context_subscribe(ctx, c.PA_SUBSCRIPTION_MASK_SINK | c.PA_SUBSCRIPTION_MASK_SOURCE |
                    c.PA_SUBSCRIPTION_MASK_SINK_INPUT | c.PA_SUBSCRIPTION_MASK_SERVER, null, null));
                inline for (.{ .sink, .source, .stream, .server }) |k| m.refresh(k);
            },
            c.PA_CONTEXT_FAILED, c.PA_CONTEXT_TERMINATED => {
                m.state = .failed;
                inline for (.{ &m.sinks, &m.sources }) |l| {
                    for (l.items) |*d| d.deinit();
                    l.clearRetainingCapacity();
                }
                for (m.streams.items) |*s| s.deinit();
                m.streams.clearRetainingCapacity();
                m.wake();
            },
            else => {},
        }
    }

    fn refresh(m: *Mixer, comptime what: enum { sink, source, stream, server }) void {
        const ctx = m.ctx;
        done(switch (what) {
            .sink => c.pa_context_get_sink_info_list(ctx, onSink, m),
            .source => c.pa_context_get_source_info_list(ctx, onSource, m),
            .stream => c.pa_context_get_sink_input_info_list(ctx, onStream, m),
            .server => c.pa_context_get_server_info(ctx, onServer, m),
        });
    }

    /// Lists are read again whole when anything in them changes; they
    /// are short.
    fn onEvent(_: ?*c.pa_context, t: c.pa_subscription_event_type_t, _: u32, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        switch (t & c.PA_SUBSCRIPTION_EVENT_FACILITY_MASK) {
            c.PA_SUBSCRIPTION_EVENT_SINK => m.refresh(.sink),
            c.PA_SUBSCRIPTION_EVENT_SOURCE => m.refresh(.source),
            c.PA_SUBSCRIPTION_EVENT_SINK_INPUT => m.refresh(.stream),
            c.PA_SUBSCRIPTION_EVENT_SERVER => m.refresh(.server),
            else => {},
        }
    }

    fn device(info: anytype) ?Device {
        const name = gpa.dupeSentinel(u8, std.mem.span(info.name), 0) catch return null;
        const desc = gpa.dupe(u8, if (info.description) |d| std.mem.span(d) else name) catch {
            gpa.free(name);
            return null;
        };
        return .{ .index = info.index, .name = name, .description = desc, .volume = info.volume, .map = info.channel_map, .mute = info.mute != 0 };
    }

    /// Ends a list: it replaces the one shown.
    fn swap(m: *Mixer, comptime T: type, list: *std.ArrayList(T), new: *std.ArrayList(T)) void {
        for (list.items) |*d| d.deinit();
        list.deinit(gpa);
        list.* = new.*;
        new.* = .empty;
        m.wake();
    }

    fn onSink(_: ?*c.pa_context, info: [*c]const c.pa_sink_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.swap(Device, &m.sinks, &m.new_sinks);
        if (device(info.*)) |d| m.new_sinks.append(gpa, d) catch {};
    }

    fn onSource(_: ?*c.pa_context, info: [*c]const c.pa_source_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.swap(Device, &m.sources, &m.new_sources);
        // A sink's monitor is not a microphone.
        if (info.*.monitor_of_sink != c.PA_INVALID_INDEX) return;
        if (device(info.*)) |d| m.new_sources.append(gpa, d) catch {};
    }

    fn onStream(_: ?*c.pa_context, info: [*c]const c.pa_sink_input_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.swap(Stream, &m.streams, &m.new_streams);
        const i = info.*;
        // Filter chains' own streams (such as speaker protection) are
        // part of an output, not a program.
        if (prop(i.proplist, "node.virtual")) |v| if (std.mem.eql(u8, v, "true")) return;
        const media: []const u8 = prop(i.proplist, "media.name") orelse if (i.name) |n| std.mem.span(n) else "";
        const app = prop(i.proplist, "application.name") orelse media;
        const s: Stream = .{
            .index = i.index,
            .sink = i.sink,
            .app = gpa.dupe(u8, app) catch return,
            .media = gpa.dupe(u8, if (std.mem.eql(u8, media, app)) "" else media) catch "",
            .volume = i.volume,
            .mute = i.mute != 0,
        };
        m.new_streams.append(gpa, s) catch {};
    }

    fn onServer(_: ?*c.pa_context, info: [*c]const c.pa_server_info, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (info == null) return;
        inline for (.{ .{ &m.default_sink, info.*.default_sink_name }, .{ &m.default_source, info.*.default_source_name } }) |p| {
            if (p[0].*) |old| gpa.free(old);
            p[0].* = if (p[1]) |n| gpa.dupeSentinel(u8, std.mem.span(n), 0) catch null else null;
        }
        m.wake();
    }
};

fn prop(pl: ?*c.pa_proplist, key: [*:0]const u8) ?[]const u8 {
    const v = c.pa_proplist_gets(pl, key) orelse return null;
    return std.mem.span(v);
}

/// A volume as a fraction of 100%, the loudest channel's.
pub fn level(v: *const c.pa_cvolume) f32 {
    return @as(f32, @floatFromInt(c.pa_cvolume_max(v))) / c.PA_VOLUME_NORM;
}

/// `v` set to `fraction` of 100%, keeping the balance between channels.
pub fn withLevel(v: c.pa_cvolume, fraction: f32) c.pa_cvolume {
    var out = v;
    const n: f32 = @round(std.math.clamp(fraction, 0, 1.5) * c.PA_VOLUME_NORM);
    _ = c.pa_cvolume_scale(&out, @intFromFloat(n));
    return out;
}

test "a volume keeps its balance when it is scaled" {
    var v: c.pa_cvolume = undefined;
    _ = c.pa_cvolume_init(&v);
    v.channels = 2;
    v.values[0] = c.PA_VOLUME_NORM;
    v.values[1] = c.PA_VOLUME_NORM / 2;
    const half = withLevel(v, 0.5);
    try std.testing.expectEqual(@as(c_uint, c.PA_VOLUME_NORM / 2), half.values[0]);
    try std.testing.expectEqual(@as(c_uint, c.PA_VOLUME_NORM / 4), half.values[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), level(&half), 0.001);
    // A silent volume comes back level on every channel.
    var zero = v;
    _ = c.pa_cvolume_set(&zero, 2, c.PA_VOLUME_MUTED);
    const up = withLevel(zero, 0.25);
    try std.testing.expectEqual(up.values[0], up.values[1]);
    try std.testing.expectEqual(@as(c_uint, c.PA_VOLUME_NORM / 4), up.values[0]);
}
