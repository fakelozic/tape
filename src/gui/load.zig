//! Loads a system C library at run time and fills a struct of function pointers by field name,
//! so building needs no -devel packages. Taken from lull.

const std = @import("std");
const why = @import("../why.zig");
const sync = @import("../sync.zig");

/// Loads `soname` once into an `Api` (a struct of `*const fn` fields named like the C symbols).
/// Every thread sees the same result; a failure is remembered and repeated. `unload` gives it
/// back, for a library used now and then.
pub fn Library(comptime Api: type, comptime soname: [:0]const u8) type {
    return struct {
        var mutex: sync.Mutex = .{};
        var tried = false;
        var api: Api = undefined;
        var failure: why.Why = .{};
        var handle: ?*anyopaque = null;

        pub fn get() why.Error!*const Api {
            mutex.lock();
            defer mutex.unlock();
            if (!tried) {
                tried = true;
                load() catch {
                    failure = why.last;
                };
            }
            if (failure.len > 0) {
                why.last = failure;
                return failure.err();
            }
            return &api;
        }

        /// Unloads it: every pointer `get` gave is gone then, and the next `get` loads it again.
        /// (glibc keeps what can't go: a library with threads or thread-local destructors.)
        pub fn unload() void {
            mutex.lock();
            defer mutex.unlock();
            if (handle) |h| _ = std.c.dlclose(h);
            handle = null;
            tried = false;
            failure = .{};
        }

        fn load() why.Error!void {
            const h = std.c.dlopen(soname, .{ .NOW = true }) orelse {
                const text = if (std.c.dlerror()) |e| std.mem.span(e) else "not found";
                return why.fail(.library, "{s} ({s})", .{ soname, text });
            };
            handle = h;
            const info = @typeInfo(Api).@"struct";
            inline for (info.field_names, info.field_types) |name, Field| {
                const symbol = @call(.never_tail, std.c.dlsym, .{ h, name }) orelse
                    return why.fail(.library, "{s} ({s} is missing)", .{ soname, name });
                @field(api, name) = @ptrCast(@alignCast(symbol));
                _ = Field;
            }
        }
    };
}
