//! C libraries loaded at run time, through zui's loader, so building needs no -devel packages.
//! This only gives a library that won't load tape's words (`why.zig`).

const zui = @import("zui");
const why = @import("../why.zig");

/// `Api` (a struct of `*const fn` fields named like the C symbols) from `soname`.
pub fn Library(comptime Api: type, comptime soname: [:0]const u8) type {
    const Base = zui.os.Library(Api, soname);
    return struct {
        /// The library's functions, loading it on first use.
        pub fn get() why.Error!*const Api {
            return Base.get() catch {
                var buf: [256]u8 = undefined;
                return why.fail(.library, "{s}", .{Base.failure(&buf)});
            };
        }

        /// Lets it go: every pointer `get` gave is gone then (see `zui.os.Library.unload`).
        pub const unload = Base.unload;
    };
}
