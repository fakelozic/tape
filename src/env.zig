//! tape's environment, as the kernel gave it to this process: set once in `main`. zui reads no
//! global environment (its functions take an `Environ`); tape keeps its one copy here, since the
//! commands, the window's workers and the helpers they start all need it.

const zui = @import("zui");

/// The process's environment. Set by `main` before anything reads it.
pub var environ: zui.os.Environ = .empty;

/// An environment variable, or null.
pub fn get(name: []const u8) ?[]const u8 {
    return environ.get(name);
}
