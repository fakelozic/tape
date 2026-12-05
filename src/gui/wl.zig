//! libwayland-client, loaded at run time. The protocol tables and typed requests come from
//! `wayland` (tools/wlgen.zig); this file gives them the two calls they need (`marshal`,
//! `version`) and a way to receive events as tagged unions.
//!
//! libwayland rather than speaking the wire ourselves (as lull and tomat do) because EGL needs a
//! real `wl_display` and `wl_surface` to draw into, and mpv's video goes through EGL.

const std = @import("std");
const load = @import("load.zig");
const why = @import("../why.zig");
pub const p = @import("wayland");

pub const Proxy = p.Proxy;
pub const Argument = p.Argument;
pub const Interface = p.Interface;
pub const Message = p.Message;

const Dispatcher = *const fn (impl: ?*const anyopaque, target: ?*anyopaque, opcode: u32, msg: *const Message, args: [*]Argument) callconv(.c) c_int;

const Api = struct {
    wl_display_connect: *const fn (name: ?[*:0]const u8) callconv(.c) ?*Proxy,
    wl_display_disconnect: *const fn (display: *Proxy) callconv(.c) void,
    wl_display_get_fd: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_dispatch_pending: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_flush: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_prepare_read: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_read_events: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_cancel_read: *const fn (display: *Proxy) callconv(.c) void,
    wl_display_roundtrip: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_display_get_error: *const fn (display: *Proxy) callconv(.c) c_int,
    wl_proxy_marshal_array_flags: *const fn (proxy: *Proxy, opcode: u32, interface: ?*const Interface, version: u32, flags: u32, args: [*]Argument) callconv(.c) ?*Proxy,
    wl_proxy_add_dispatcher: *const fn (proxy: *Proxy, dispatcher: Dispatcher, impl: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int,
    wl_proxy_get_version: *const fn (proxy: *Proxy) callconv(.c) u32,
    wl_proxy_destroy: *const fn (proxy: *Proxy) callconv(.c) void,
};

const Lib = load.Library(Api, "libwayland-client.so.0");

/// What the generated requests are called with.
pub const Client = struct {
    api: *const Api,

    pub fn get() why.Error!Client {
        return .{ .api = try Lib.get() };
    }

    pub fn marshal(c: Client, proxy: *Proxy, opcode: u32, interface: ?*const Interface, ver: u32, flags: u32, args: []Argument) ?*Proxy {
        return c.api.wl_proxy_marshal_array_flags(proxy, opcode, interface, ver, flags, args.ptr);
    }

    pub fn version(c: Client, proxy: *Proxy) u32 {
        return c.api.wl_proxy_get_version(proxy);
    }

    pub fn destroy(c: Client, proxy: *Proxy) void {
        c.api.wl_proxy_destroy(proxy);
    }

    /// Sends `proxy`'s events to `handler(ctx, proxy, event)`, decoded as `Iface.Event`.
    /// One handler per proxy, set once, before the first event can arrive.
    pub fn listen(c: Client, proxy: *Proxy, comptime Iface: type, ctx: anytype, comptime handler: fn (@TypeOf(ctx), *Proxy, Iface.Event) void) void {
        const Ctx = @TypeOf(ctx);
        const Thunk = struct {
            fn dispatch(impl: ?*const anyopaque, target: ?*anyopaque, opcode: u32, msg: *const Message, args: [*]Argument) callconv(.c) c_int {
                _ = msg;
                const me: Ctx = @ptrCast(@alignCast(@constCast(impl.?)));
                const event = Iface.event(opcode, args) orelse return 0;
                handler(me, @ptrCast(target.?), event);
                return 0;
            }
        };
        _ = c.api.wl_proxy_add_dispatcher(proxy, Thunk.dispatch, @ptrCast(ctx), null);
    }
};
