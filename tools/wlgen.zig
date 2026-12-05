//! Build-time tool: reads Wayland protocol XML files and writes one Zig file with the C tables
//! libwayland-client works from (`wl_interface`, `wl_message`), plus typed helpers.
//!
//!     wlgen OUT.zig A.xml B.xml ...
//!
//! What comes out, per interface `x`:
//! - `x.interface`: the `wl_interface` table, and `x.version`
//! - one function per request: `x.attach(lib, proxy, buffer, 1, 2)`. `lib` is `anytype` with
//!   `marshal(proxy, opcode, interface, version, flags, args) ?*Proxy` and `version(proxy) u32`,
//!   so this file needs nothing from the client. A request that makes an object returns it.
//! - `x.Event`, a tagged union in opcode order, and `x.event(opcode, args)` to read one
//! - each enum as a CamelCase namespace of `u32` constants: `x.Anchor.top`
//!
//! The XML reader is lull's (tools/scanner.zig there): tags, quoted attributes, comments.

const std = @import("std");

const Arg = struct {
    name: []const u8,
    kind: []const u8,
    interface: ?[]const u8,
    nullable: bool,
};

const Message = struct {
    name: []const u8,
    destructor: bool,
    since: []const u8 = "",
    args: std.ArrayList(Arg) = .empty,
};

const Entry = struct { name: []const u8, value: []const u8 };

const Enum = struct {
    name: []const u8,
    entries: std.ArrayList(Entry) = .empty,
};

const Interface = struct {
    name: []const u8,
    version: []const u8,
    requests: std.ArrayList(Message) = .empty,
    events: std.ArrayList(Message) = .empty,
    enums: std.ArrayList(Enum) = .empty,
};

const Tag = struct {
    name: []const u8,
    attributes: []const u8,
    closing: bool,
    empty: bool,

    fn attribute(tag: Tag, wanted: []const u8) ?[]const u8 {
        var rest = tag.attributes;
        while (std.mem.findScalar(u8, rest, '=')) |equals| {
            const key = std.mem.trim(u8, rest[0..equals], " \t\r\n");
            const open = std.mem.findScalarPos(u8, rest, equals, '"') orelse return null;
            const close = std.mem.findScalarPos(u8, rest, open + 1, '"') orelse return null;
            if (std.mem.eql(u8, key, wanted)) return rest[open + 1 .. close];
            rest = rest[close + 1 ..];
        }
        return null;
    }
};

/// Walks the tags of an XML text, skipping comments, declarations and text.
const Tags = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Tags) error{BadXml}!?Tag {
        while (true) {
            const open = std.mem.findScalarPos(u8, self.text, self.at, '<') orelse return null;
            if (std.mem.startsWith(u8, self.text[open..], "<!--")) {
                const end = std.mem.findPos(u8, self.text, open, "-->") orelse return error.BadXml;
                self.at = end + 3;
                continue;
            }
            const close = std.mem.findScalarPos(u8, self.text, open, '>') orelse return error.BadXml;
            self.at = close + 1;
            var inside = self.text[open + 1 .. close];
            if (inside.len == 0 or inside[0] == '?' or inside[0] == '!') continue;
            const closing = inside[0] == '/';
            if (closing) inside = inside[1..];
            const empty = inside.len > 0 and inside[inside.len - 1] == '/';
            if (empty) inside = inside[0 .. inside.len - 1];
            const space = std.mem.findAny(u8, inside, " \t\r\n") orelse inside.len;
            return .{ .name = inside[0..space], .attributes = inside[space..], .closing = closing, .empty = empty };
        }
    }
};

fn need(tag: Tag, key: []const u8) error{BadXml}![]const u8 {
    return tag.attribute(key) orelse {
        std.debug.print("scanner: <{s}> has no {s}\n", .{ tag.name, key });
        return error.BadXml;
    };
}

fn parse(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Interface)) !void {
    var tags: Tags = .{ .text = text };
    var interface: ?*Interface = null;
    var message: ?*Message = null;
    var enumeration: ?*Enum = null;
    while (try tags.next()) |tag| {
        const is = struct {
            fn is(t: Tag, name: []const u8) bool {
                return std.mem.eql(u8, t.name, name);
            }
        }.is;
        if (tag.closing) {
            if (is(tag, "interface")) interface = null;
            if (is(tag, "request") or is(tag, "event")) message = null;
            if (is(tag, "enum")) enumeration = null;
            continue;
        }
        if (is(tag, "interface")) {
            try out.append(gpa, .{ .name = try need(tag, "name"), .version = try need(tag, "version") });
            interface = &out.items[out.items.len - 1];
        } else if (is(tag, "request") or is(tag, "event")) {
            const owner = interface orelse return error.BadXml;
            const list = if (is(tag, "request")) &owner.requests else &owner.events;
            const kind = tag.attribute("type") orelse "";
            try list.append(gpa, .{ .name = try need(tag, "name"), .destructor = std.mem.eql(u8, kind, "destructor"), .since = tag.attribute("since") orelse "" });
            message = if (tag.empty) null else &list.items[list.items.len - 1];
        } else if (is(tag, "arg")) {
            const owner = message orelse return error.BadXml;
            const nullable = tag.attribute("allow-null") orelse "false";
            try owner.args.append(gpa, .{
                .name = try need(tag, "name"),
                .kind = try need(tag, "type"),
                .interface = tag.attribute("interface"),
                .nullable = std.mem.eql(u8, nullable, "true"),
            });
        } else if (is(tag, "enum")) {
            const owner = interface orelse return error.BadXml;
            try owner.enums.append(gpa, .{ .name = try need(tag, "name") });
            enumeration = &owner.enums.items[owner.enums.items.len - 1];
        } else if (is(tag, "entry")) {
            const owner = enumeration orelse return error.BadXml;
            try owner.entries.append(gpa, .{ .name = try need(tag, "name"), .value = try need(tag, "value") });
        }
    }
}

fn camel(w: *std.Io.Writer, name: []const u8) !void {
    var up = true;
    for (name) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try w.writeByte(if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
}

fn known(interfaces: []const Interface, name: []const u8) bool {
    for (interfaces) |i| if (std.mem.eql(u8, i.name, name)) return true;
    return false;
}

/// libwayland's signature letter for an argument type.
fn letter(kind: []const u8) u8 {
    const pairs = [_]struct { []const u8, u8 }{
        .{ "int", 'i' },    .{ "uint", 'u' },   .{ "fixed", 'f' }, .{ "string", 's' },
        .{ "object", 'o' }, .{ "new_id", 'n' }, .{ "array", 'a' }, .{ "fd", 'h' },
    };
    for (pairs) |pair| if (std.mem.eql(u8, kind, pair[0])) return pair[1];
    return '?';
}

fn signature(w: *std.Io.Writer, m: Message) !void {
    try w.writeAll(m.since);
    for (m.args.items) |a| {
        if (a.nullable) try w.writeByte('?');
        // A new_id with no interface (wl_registry.bind) is sent as interface name, version, id.
        if (std.mem.eql(u8, a.kind, "new_id") and a.interface == null) try w.writeAll("su");
        try w.writeByte(letter(a.kind));
    }
}

fn typesName(w: *std.Io.Writer, owner: []const u8, side: []const u8, m: Message) !void {
    try w.print("{s}_{s}_{s}_types", .{ owner, side, m.name });
}

fn messages(w: *std.Io.Writer, interfaces: []const Interface, i: Interface, side: []const u8, list: []const Message) !void {
    for (list) |m| {
        try w.writeAll("var ");
        try typesName(w, i.name, side, m);
        try w.writeAll(" = [_]?*const Interface{ ");
        var count: usize = 0;
        for (m.args.items) |a| {
            if (std.mem.eql(u8, a.kind, "new_id") and a.interface == null) {
                try w.writeAll("null, null, ");
                count += 2;
            }
            if (a.interface) |name| {
                if (known(interfaces, name)) try w.print("&{s}_interface, ", .{name}) else try w.writeAll("null, ");
            } else try w.writeAll("null, ");
            count += 1;
        }
        if (count == 0) try w.writeAll("null ");
        try w.writeAll("};\n");
    }
    try w.print("var {s}_{s} = [_]Message{{\n", .{ i.name, side });
    for (list) |m| {
        try w.print("    .{{ .name = \"{s}\", .signature = \"", .{m.name});
        try signature(w, m);
        try w.writeAll("\", .types = &");
        try typesName(w, i.name, side, m);
        try w.writeAll(" },\n");
    }
    if (list.len == 0) try w.writeAll("    .{ .name = \"\", .signature = \"\", .types = &no_types },\n");
    try w.writeAll("};\n");
}

/// A Zig type for an argument: requests take these, events give them.
fn zigType(a: Arg, for_event: bool) []const u8 {
    const k = a.kind;
    if (std.mem.eql(u8, k, "int") or std.mem.eql(u8, k, "fd")) return "i32";
    if (std.mem.eql(u8, k, "uint")) return "u32";
    if (std.mem.eql(u8, k, "fixed")) return "f64";
    if (std.mem.eql(u8, k, "string")) return if (a.nullable) "?[*:0]const u8" else "[*:0]const u8";
    if (std.mem.eql(u8, k, "object")) return if (a.nullable or for_event) "?*Proxy" else "*Proxy";
    if (std.mem.eql(u8, k, "new_id")) return "*Proxy";
    if (std.mem.eql(u8, k, "array")) return "*Array";
    return "void";
}

fn generate(w: *std.Io.Writer, interfaces: []const Interface) !void {
    try w.writeAll(
        \\// Generated by tools/wlgen.zig from the protocol XML. Do not edit.
        \\
        \\pub const Proxy = opaque {};
        \\pub const Array = extern struct { size: usize, alloc: usize, data: ?*anyopaque };
        \\/// `union wl_argument`.
        \\pub const Argument = extern union { i: i32, u: u32, f: i32, s: ?[*:0]const u8, o: ?*Proxy, n: u32, a: ?*Array, h: i32 };
        \\/// `struct wl_message`.
        \\pub const Message = extern struct { name: [*:0]const u8, signature: [*:0]const u8, types: [*]const ?*const Interface };
        \\/// `struct wl_interface`.
        \\pub const Interface = extern struct {
        \\    name: [*:0]const u8,
        \\    version: c_int,
        \\    method_count: c_int,
        \\    methods: [*]const Message,
        \\    event_count: c_int,
        \\    events: [*]const Message,
        \\};
        \\pub const destroy_flag: u32 = 1;
        \\var no_types = [_]?*const Interface{null};
        \\
        \\fn fixed(v: f64) i32 {
        \\    return @intFromFloat(@round(v * 256.0));
        \\}
        \\
        \\
    );
    for (interfaces) |i| {
        try messages(w, interfaces, i, "requests", i.requests.items);
        try messages(w, interfaces, i, "events", i.events.items);
        try w.print(
            \\pub var {s}_interface: Interface = .{{
            \\    .name = "{s}",
            \\    .version = {s},
            \\    .method_count = {d},
            \\    .methods = &{s}_requests,
            \\    .event_count = {d},
            \\    .events = &{s}_events,
            \\}};
            \\
            \\
        , .{ i.name, i.name, i.version, i.requests.items.len, i.name, i.events.items.len, i.name });
    }
    for (interfaces) |i| {
        try w.print("pub const {s} = struct {{\n", .{i.name});
        try w.print("    pub const interface = &{s}_interface;\n    pub const version: u32 = {s};\n", .{ i.name, i.version });
        for (i.enums.items) |e| {
            // CamelCase, so `resize` the enum and `resize` the request can both exist.
            try w.writeAll("    pub const ");
            try camel(w, e.name);
            try w.writeAll(" = struct {\n");
            for (e.entries.items) |entry| try w.print("        pub const @\"{s}\": u32 = {s};\n", .{ entry.name, entry.value });
            try w.writeAll("    };\n");
        }
        // Requests.
        for (i.requests.items, 0..) |m, opcode| {
            var creates: ?Arg = null;
            for (m.args.items) |a| if (std.mem.eql(u8, a.kind, "new_id")) {
                creates = a;
            };
            try w.print("    pub fn @\"{s}\"(lib: anytype, self: *Proxy", .{m.name});
            for (m.args.items) |a| {
                if (std.mem.eql(u8, a.kind, "new_id")) {
                    if (a.interface == null) try w.writeAll(", into: *const Interface, a_version: u32");
                    continue;
                }
                try w.print(", a_{s}: {s}", .{ a.name, zigType(a, false) });
            }
            try w.writeAll(if (creates != null) ") !*Proxy {\n" else ") void {\n");
            try w.writeAll("        var args = [_]Argument{");
            for (m.args.items) |a| {
                const k = a.kind;
                if (std.mem.eql(u8, k, "new_id")) {
                    if (a.interface == null) try w.writeAll(" .{ .s = into.name }, .{ .u = a_version },");
                    try w.writeAll(" .{ .o = null },");
                } else if (std.mem.eql(u8, k, "int") or std.mem.eql(u8, k, "fd")) {
                    try w.print(" .{{ .{c} = a_{s} }},", .{ letter(k), a.name });
                } else if (std.mem.eql(u8, k, "uint")) {
                    try w.print(" .{{ .u = a_{s} }},", .{a.name});
                } else if (std.mem.eql(u8, k, "fixed")) {
                    try w.print(" .{{ .f = fixed(a_{s}) }},", .{a.name});
                } else if (std.mem.eql(u8, k, "string")) {
                    try w.print(" .{{ .s = a_{s} }},", .{a.name});
                } else if (std.mem.eql(u8, k, "object")) {
                    try w.print(" .{{ .o = a_{s} }},", .{a.name});
                } else if (std.mem.eql(u8, k, "array")) {
                    try w.print(" .{{ .a = a_{s} }},", .{a.name});
                }
            }
            if (m.args.items.len == 0) try w.writeAll(" .{ .u = 0 }");
            try w.writeAll(" };\n");
            const flags = if (m.destructor) "destroy_flag" else "0";
            if (creates) |a| {
                if (a.interface == null) {
                    try w.print("        return lib.marshal(self, {d}, into, a_version, {s}, &args) orelse error.OutOfMemory;\n", .{ opcode, flags });
                } else if (known(interfaces, a.interface.?)) {
                    try w.print("        return lib.marshal(self, {d}, &{s}_interface, lib.version(self), {s}, &args) orelse error.OutOfMemory;\n", .{ opcode, a.interface.?, flags });
                } else unreachable;
            } else {
                try w.print("        _ = lib.marshal(self, {d}, null, lib.version(self), {s}, &args);\n", .{ opcode, flags });
            }
            try w.writeAll("    }\n");
        }
        // Events.
        try w.writeAll("    pub const Event = union(enum) {\n");
        for (i.events.items) |m| {
            try w.print("        @\"{s}\": struct {{", .{m.name});
            for (m.args.items) |a| try w.print(" @\"{s}\": {s},", .{ a.name, zigType(a, true) });
            try w.writeAll(" },\n");
        }
        if (i.events.items.len == 0) try w.writeAll("        none: void,\n");
        try w.writeAll("    };\n");
        try w.writeAll("    pub fn event(opcode: u32, args: [*]const Argument) ?Event {\n");
        if (i.events.items.len == 0) try w.writeAll("        _ = opcode;\n        _ = args;\n        return null;\n") else {
            var any_args = false;
            for (i.events.items) |m| any_args = any_args or m.args.items.len > 0;
            if (!any_args) try w.writeAll("        _ = args;\n");
            try w.writeAll("        return switch (opcode) {\n");
            for (i.events.items, 0..) |m, opcode| {
                try w.print("            {d} => .{{ .@\"{s}\" = .{{", .{ opcode, m.name });
                for (m.args.items, 0..) |a, n| {
                    const k = a.kind;
                    try w.print(" .@\"{s}\" = ", .{a.name});
                    if (std.mem.eql(u8, k, "int") or std.mem.eql(u8, k, "fd")) {
                        try w.print("args[{d}].{c}", .{ n, letter(k) });
                    } else if (std.mem.eql(u8, k, "uint")) {
                        try w.print("args[{d}].u", .{n});
                    } else if (std.mem.eql(u8, k, "fixed")) {
                        try w.print("@as(f64, @floatFromInt(args[{d}].f)) / 256.0", .{n});
                    } else if (std.mem.eql(u8, k, "string")) {
                        if (a.nullable) try w.print("args[{d}].s", .{n}) else try w.print("args[{d}].s orelse \"\"", .{n});
                    } else if (std.mem.eql(u8, k, "object")) {
                        try w.print("args[{d}].o", .{n});
                    } else if (std.mem.eql(u8, k, "new_id")) {
                        try w.print("args[{d}].o orelse return null", .{n});
                    } else if (std.mem.eql(u8, k, "array")) {
                        try w.print("args[{d}].a orelse return null", .{n});
                    }
                    try w.writeAll(",");
                }
                try w.writeAll(" } },\n");
            }
            try w.writeAll("            else => null,\n        };\n");
        }
        try w.writeAll("    }\n};\n\n");
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) return error.Usage;
    var interfaces: std.ArrayList(Interface) = .empty;
    for (args[2..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
        try parse(gpa, text, &interfaces);
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    try generate(&out.writer, interfaces.items);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}
