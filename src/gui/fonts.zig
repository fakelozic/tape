//! Text: fontconfig finds the faces (Inter, then whatever covers Hindi, Chinese, emoji...),
//! HarfBuzz shapes each run in the face that covers it, and HarfBuzz's rasterizer draws the
//! glyphs into atlases (alpha for ordinary glyphs, colour for emoji). Glyphs are placed at a
//! third of a pixel, so spacing stays even without hinting.

const std = @import("std");
const load = @import("load.zig");
const why = @import("../why.zig");
const gfx = @import("gfx.zig");
const atlas_mod = @import("atlas.zig");
const icons_mod = @import("icons.zig");
const log = @import("zui").os.log;
const Atlas = atlas_mod.Atlas;

// ---------------------------------------------------------------------------------------------
// The C side.

/// Inter's capital (and digit) height, in ems (its OS/2 table: 1490 of 2048).
pub const cap_height: f32 = 0.7275;

/// The baseline that puts the middle of capital letters and digits on `cy`. That is what looks
/// centred in a pill or button; centring the font's whole height leaves room for descenders, so
/// the words sit low (1.4 px at 13 px).
pub fn centredBaseline(cy: f32, size: f32) f32 {
    return cy + cap_height * size / 2;
}

/// The first baseline of two lines (sizes `a` and `b`, baselines `gap` apart) whose block, from the
/// first line's capitals to the second line's baseline, is centred on `cy`.
pub fn centredBaselines(cy: f32, a: f32, gap: f32) f32 {
    return cy + (cap_height * a - gap) / 2;
}

const Blob = opaque {};
const HbFace = opaque {};
const HbFont = opaque {};
const Buffer = opaque {};
const Draw = opaque {};
const Paint = opaque {};
const Image = opaque {};
const FcConfig = opaque {};
const FcPattern = opaque {};
const FcCharSet = opaque {};

const GlyphInfo = extern struct { codepoint: u32, mask: u32, cluster: u32, var1: u32, var2: u32 };
const GlyphPosition = extern struct { x_advance: i32, y_advance: i32, x_offset: i32, y_offset: i32, var1: u32 };
const FontExtents = extern struct { ascender: i32, descender: i32, line_gap: i32, reserved: [9]i32 = @splat(0) };
const Variation = extern struct { tag: u32, value: f32 };
const Feature = extern struct { tag: u32, value: u32, start: c_uint, end: c_uint };
const RasterExtents = extern struct { x_origin: i32, y_origin: i32, width: u32, height: u32, stride: u32 };
const FcFontSet = extern struct { nfont: c_int, sfont: c_int, fonts: [*]*FcPattern };

const HbApi = struct {
    hb_blob_create_from_file_or_fail: *const fn (path: [*:0]const u8) callconv(.c) ?*Blob,
    hb_blob_destroy: *const fn (blob: *Blob) callconv(.c) void,
    hb_face_create: *const fn (blob: *Blob, index: c_uint) callconv(.c) *HbFace,
    hb_face_destroy: *const fn (face: *HbFace) callconv(.c) void,
    hb_face_get_upem: *const fn (face: *HbFace) callconv(.c) c_uint,
    hb_font_create: *const fn (face: *HbFace) callconv(.c) *HbFont,
    hb_font_destroy: *const fn (font: *HbFont) callconv(.c) void,
    hb_font_set_scale: *const fn (font: *HbFont, x: c_int, y: c_int) callconv(.c) void,
    hb_font_set_variations: *const fn (font: *HbFont, vars: [*]const Variation, len: c_uint) callconv(.c) void,
    hb_font_set_var_named_instance: *const fn (font: *HbFont, index: c_uint) callconv(.c) void,
    hb_font_get_h_extents: *const fn (font: *HbFont, out: *FontExtents) callconv(.c) c_int,
    hb_ot_metrics_get_position: *const fn (font: *HbFont, metrics_tag: u32, position: *i32) callconv(.c) c_int,
    hb_font_get_nominal_glyph: *const fn (font: *HbFont, unicode: u32, glyph: *u32) callconv(.c) c_int,
    hb_buffer_create: *const fn () callconv(.c) *Buffer,
    hb_buffer_destroy: *const fn (buf: *Buffer) callconv(.c) void,
    hb_buffer_clear_contents: *const fn (buf: *Buffer) callconv(.c) void,
    hb_buffer_add_utf8: *const fn (buf: *Buffer, text: [*]const u8, len: c_int, offset: c_uint, item_len: c_int) callconv(.c) void,
    hb_buffer_guess_segment_properties: *const fn (buf: *Buffer) callconv(.c) void,
    hb_buffer_get_direction: *const fn (buf: *Buffer) callconv(.c) c_uint,
    hb_buffer_get_glyph_infos: *const fn (buf: *Buffer, len: *c_uint) callconv(.c) [*]GlyphInfo,
    hb_buffer_get_glyph_positions: *const fn (buf: *Buffer, len: *c_uint) callconv(.c) [*]GlyphPosition,
    hb_shape: *const fn (font: *HbFont, buf: *Buffer, features: ?[*]const Feature, len: c_uint) callconv(.c) void,
    hb_ot_color_has_paint: *const fn (face: *HbFace) callconv(.c) c_int,
    hb_ot_color_has_layers: *const fn (face: *HbFace) callconv(.c) c_int,
    hb_ot_color_has_png: *const fn (face: *HbFace) callconv(.c) c_int,
};

const RasterApi = struct {
    hb_raster_draw_create_or_fail: *const fn () callconv(.c) ?*Draw,
    hb_raster_draw_destroy: *const fn (d: *Draw) callconv(.c) void,
    hb_raster_draw_set_scale_factor: *const fn (d: *Draw, x: f32, y: f32) callconv(.c) void,
    hb_raster_draw_set_transform: *const fn (d: *Draw, xx: f32, yx: f32, xy: f32, yy: f32, dx: f32, dy: f32) callconv(.c) void,
    hb_raster_draw_glyph: *const fn (d: *Draw, font: *HbFont, glyph: u32) callconv(.c) void,
    hb_raster_draw_render: *const fn (d: *Draw) callconv(.c) ?*Image,
    hb_raster_draw_recycle_image: *const fn (d: *Draw, img: *Image) callconv(.c) void,
    hb_raster_paint_create_or_fail: *const fn () callconv(.c) ?*Paint,
    hb_raster_paint_destroy: *const fn (p: *Paint) callconv(.c) void,
    hb_raster_paint_set_scale_factor: *const fn (p: *Paint, x: f32, y: f32) callconv(.c) void,
    hb_raster_paint_set_transform: *const fn (p: *Paint, xx: f32, yx: f32, xy: f32, yy: f32, dx: f32, dy: f32) callconv(.c) void,
    hb_raster_paint_set_foreground: *const fn (p: *Paint, color: u32) callconv(.c) void,
    hb_raster_paint_glyph: *const fn (p: *Paint, font: *HbFont, glyph: u32) callconv(.c) void,
    hb_raster_paint_render: *const fn (p: *Paint) callconv(.c) ?*Image,
    hb_raster_paint_recycle_image: *const fn (p: *Paint, img: *Image) callconv(.c) void,
    hb_raster_image_get_extents: *const fn (img: *const Image, out: *RasterExtents) callconv(.c) void,
    hb_raster_image_get_buffer: *const fn (img: *const Image) callconv(.c) [*]const u8,
};

const FcApi = struct {
    FcInitLoadConfigAndFonts: *const fn () callconv(.c) ?*FcConfig,
    FcNameParse: *const fn (name: [*:0]const u8) callconv(.c) ?*FcPattern,
    FcPatternAddInteger: *const fn (p: *FcPattern, object: [*:0]const u8, value: c_int) callconv(.c) c_int,
    FcConfigSubstitute: *const fn (config: ?*FcConfig, p: *FcPattern, kind: c_int) callconv(.c) c_int,
    FcDefaultSubstitute: *const fn (p: *FcPattern) callconv(.c) void,
    FcFontSort: *const fn (config: ?*FcConfig, p: *FcPattern, trim: c_int, csp: ?*?*FcCharSet, result: *c_int) callconv(.c) ?*FcFontSet,
    FcPatternGetString: *const fn (p: *FcPattern, object: [*:0]const u8, n: c_int, out: *?[*:0]const u8) callconv(.c) c_int,
    FcPatternGetInteger: *const fn (p: *FcPattern, object: [*:0]const u8, n: c_int, out: *c_int) callconv(.c) c_int,
    FcPatternGetBool: *const fn (p: *FcPattern, object: [*:0]const u8, n: c_int, out: *c_int) callconv(.c) c_int,
    FcPatternGetCharSet: *const fn (p: *FcPattern, object: [*:0]const u8, n: c_int, out: *?*FcCharSet) callconv(.c) c_int,
    FcCharSetHasChar: *const fn (cs: *const FcCharSet, ucs4: u32) callconv(.c) c_int,
    FcPatternDestroy: *const fn (p: *FcPattern) callconv(.c) void,
};

const Hb = load.Library(HbApi, "libharfbuzz.so.0");
const Raster = load.Library(RasterApi, "libharfbuzz-raster.so.0");
const Fc = load.Library(FcApi, "libfontconfig.so.1");

fn tag(s: *const [4]u8) u32 {
    return @as(u32, s[0]) << 24 | @as(u32, s[1]) << 16 | @as(u32, s[2]) << 8 | s[3];
}

const direction_rtl: c_uint = 5;

// ---------------------------------------------------------------------------------------------

pub const Weight = enum(u16) {
    regular = 400,
    medium = 500,
    semibold = 600,
    bold = 700,

    /// fontconfig's own scale.
    fn fc(w: Weight) c_int {
        return switch (w) {
            .regular => 80,
            .medium => 100,
            .semibold => 180,
            .bold => 200,
        };
    }
};

pub const Style = struct {
    /// Logical pixels.
    size: f32 = 13,
    weight: Weight = .regular,
    italic: bool = false,
    /// Digits all one width, for numbers that change (times, percentages).
    tabular: bool = false,
};

/// One face in a fallback chain, loaded when first needed.
const Face = struct {
    path: [:0]const u8,
    index: u32,
    charset: ?*FcCharSet,
    hb: ?*HbFace = null,
    color: bool = false,
    failed: bool = false,
    /// Only for pictographs: never the face for ordinary text.
    emoji: bool = false,
};

/// The faces to try, best first, for one weight and slant.
const Chain = struct {
    faces: std.ArrayList(Face) = .empty,
};

const Sized = struct {
    font: *HbFont,
    color: bool,
    /// Pixels, physical.
    ascender: f32,
    descender: f32,
    /// Glyphs are drawn this much taller (or shorter) so lowercase letters end on a whole pixel:
    /// their tops crisp instead of a faint half row, as a desktop's light hinting does.
    y_fit: f32 = 1,
};

const LoadedFace = struct { path: [:0]const u8, index: u32, hb: *HbFace, color: bool };

const SizedKey = struct { chain: u8, face: u16, px64: u32 };

pub const GlyphKey = struct { chain: u8, face: u16, px64: u32, glyph: u32, sub: u8 };

const Glyph = struct {
    slot: atlas_mod.Slot,
    /// From the pen position to the image's left edge, and from the baseline up to its top.
    left: i32,
    top: i32,
    color: bool,
    generation: u32,
    empty: bool,
};

/// A glyph of a shaped line.
pub const Placed = struct {
    chain: u8,
    face: u16,
    glyph: u32,
    /// From the line's start, physical pixels.
    x: f32,
    y: f32,
    /// Byte offset in the text where this glyph's cluster starts.
    cluster: u32,
    /// The pen after this glyph's advance, physical pixels: where it ends, whatever its offset
    /// (a combining mark drawn back over the letter before it ends where that letter does).
    pen_end: f32 = 0,
};

/// Text shaped at one size: glyphs in order, and how wide it is.
pub const Line = struct {
    glyphs: []const Placed,
    /// Physical pixels.
    width: f32,
    px64: u32,
    ascender: f32,
    descender: f32,
};

const LineKey = struct { hash: u64, len: usize, size: u32, weight: Weight, italic: bool, tabular: bool, scale: u32 };

const CachedLine = struct { line: Line, used: u64 };

pub const Fonts = struct {
    gpa: std.mem.Allocator,
    hb: *const HbApi,
    raster: *const RasterApi,
    fc: *const FcApi,
    config: ?*FcConfig,
    /// Indexed by `chainIndex(weight, italic)`, made when first needed.
    chains: [8]?Chain = @splat(null),
    sized: std.AutoHashMapUnmanaged(SizedKey, Sized) = .empty,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, Glyph) = .empty,
    lines: std.AutoHashMapUnmanaged(LineKey, CachedLine) = .empty,
    buffer: *Buffer,
    draw: *Draw,
    paint: *Paint,
    alpha: Atlas,
    colour: Atlas,
    frame: u64 = 0,
    /// Paths of the chosen faces live here.
    strings: std.heap.ArenaAllocator,
    /// Every HarfBuzz face loaded, once per file and index: the chains for each weight and
    /// slant mostly name the same files (Inter's one variable file, the emoji font), and each
    /// face keeps its own tables and caches.
    hb_faces: std.ArrayList(LoadedFace) = .empty,

    pub fn init(gpa: std.mem.Allocator) why.Error!Fonts {
        const hb = try Hb.get();
        const raster = try Raster.get();
        const fc = try Fc.get();
        const config = fc.FcInitLoadConfigAndFonts();
        const draw = raster.hb_raster_draw_create_or_fail() orelse return why.fail(.library, "HarfBuzz can't draw glyphs", .{});
        const paint = raster.hb_raster_paint_create_or_fail() orelse return why.fail(.library, "HarfBuzz can't paint glyphs", .{});
        raster.hb_raster_draw_set_scale_factor(draw, 64, 64);
        raster.hb_raster_paint_set_scale_factor(paint, 64, 64);
        raster.hb_raster_paint_set_foreground(paint, 0xffffffff);
        return .{
            .gpa = gpa,
            .hb = hb,
            .raster = raster,
            .fc = fc,
            .config = config,
            .buffer = hb.hb_buffer_create(),
            .draw = draw,
            .paint = paint,
            .alpha = Atlas.init(gpa, 1024, 2048, .alpha, false) catch return why.fail(.library, "out of memory", .{}),
            // Emoji only, and few: a quarter of the text atlas's area (1 MB, not 4), enough for
            // ~600 at 1x; when full it is emptied and redrawn as needed (`settle`). Made (in memory
            // and on the GPU) with the first emoji: most lists never show one.
            .colour = Atlas.init(gpa, 512, 1024, .rgba, true) catch return why.fail(.library, "out of memory", .{}),
            .strings = .init(gpa),
        };
    }

    /// Gives back HarfBuzz's fonts, faces and buffers and the atlases' memory (textures go
    /// with the GL context).
    pub fn deinit(self: *Fonts) void {
        var sized = self.sized.valueIterator();
        while (sized.next()) |s| self.hb.hb_font_destroy(s.font);
        self.sized.deinit(self.gpa);
        // The chains' faces are these, shared.
        for (self.hb_faces.items) |lf| self.hb.hb_face_destroy(lf.hb);
        self.hb_faces.deinit(self.gpa);
        var lines = self.lines.valueIterator();
        while (lines.next()) |l| self.gpa.free(l.line.glyphs);
        self.lines.deinit(self.gpa);
        self.glyphs.deinit(self.gpa);
        self.hb.hb_buffer_destroy(self.buffer);
        self.raster.hb_raster_draw_destroy(self.draw);
        self.raster.hb_raster_paint_destroy(self.paint);
        self.alpha.deinit();
        self.colour.deinit();
        self.strings.deinit();
    }

    fn chainIndex(weight: Weight, italic: bool) u8 {
        const w: u8 = switch (weight) {
            .regular => 0,
            .medium => 1,
            .semibold => 2,
            .bold => 3,
        };
        return w * 2 + @intFromBool(italic);
    }

    fn chain(self: *Fonts, index: u8) *Chain {
        if (self.chains[index] == null) self.chains[index] = self.makeChain(index);
        return &self.chains[index].?;
    }

    fn makeChain(self: *Fonts, index: u8) Chain {
        var c: Chain = .{};
        // Colour emoji first in the list of faces for pictographs: fontconfig's sorted list
        // drops it when a text face (with plain pictographs) already covers the same characters.
        self.addFaces(&c, "emoji:color=true", .regular, false, 2, true);
        const weight: Weight = switch (index / 2) {
            0 => .regular,
            1 => .medium,
            2 => .semibold,
            else => .bold,
        };
        self.addFaces(&c, "Inter", weight, index % 2 == 1, 400, false);
        return c;
    }

    /// Adds the faces fontconfig sorts first for `name` (at most `most`), in order. With
    /// `color_only`, only colour faces.
    fn addFaces(self: *Fonts, c: *Chain, name: [:0]const u8, weight: Weight, italic: bool, most: usize, color_only: bool) void {
        const fc = self.fc;
        const pattern = fc.FcNameParse(name) orelse return;
        defer fc.FcPatternDestroy(pattern);
        _ = fc.FcPatternAddInteger(pattern, "weight", weight.fc());
        if (italic) _ = fc.FcPatternAddInteger(pattern, "slant", 100);
        _ = fc.FcConfigSubstitute(self.config, pattern, 0);
        fc.FcDefaultSubstitute(pattern);
        var result: c_int = 0;
        // Kept for the life of the process: the charsets point into it.
        const set = fc.FcFontSort(self.config, pattern, 1, null, &result) orelse return;
        const arena = self.strings.allocator();
        var added: usize = 0;
        for (set.fonts[0..@intCast(set.nfont)]) |font| {
            if (added >= most) break;
            var file: ?[*:0]const u8 = null;
            if (fc.FcPatternGetString(font, "file", 0, &file) != 0 or file == null) continue;
            var face_index: c_int = 0;
            _ = fc.FcPatternGetInteger(font, "index", 0, &face_index);
            var color: c_int = 0;
            _ = fc.FcPatternGetBool(font, "color", 0, &color);
            if (color_only and color == 0) continue;
            var charset: ?*FcCharSet = null;
            _ = fc.FcPatternGetCharSet(font, "charset", 0, &charset);
            const path = arena.dupeSentinel(u8, std.mem.span(file.?), 0) catch continue;
            c.faces.append(arena, .{ .path = path, .index = @intCast(face_index), .charset = charset, .emoji = color_only }) catch continue;
            added += 1;
        }
    }

    fn face(self: *Fonts, chain_index: u8, face_index: u16) ?*Face {
        // No fonts at all (fontconfig found none): nothing to draw with, not a crash.
        const faces = self.chain(chain_index).faces.items;
        if (face_index >= faces.len) return null;
        const f = &faces[face_index];
        if (f.failed) return null;
        if (f.hb == null) {
            const loaded = self.loadFace(f.path, f.index & 0xffff) orelse {
                f.failed = true;
                return null;
            };
            f.hb = loaded.hb;
            f.color = loaded.color;
        }
        return f;
    }

    /// The HarfBuzz face for face `index` of the file at `path`, loaded once and shared.
    fn loadFace(self: *Fonts, path: [:0]const u8, index: u32) ?LoadedFace {
        for (self.hb_faces.items) |lf| if (lf.index == index and std.mem.eql(u8, lf.path, path)) return lf;
        self.hb_faces.ensureUnusedCapacity(self.gpa, 1) catch return null;
        const blob = self.hb.hb_blob_create_from_file_or_fail(path) orelse return null;
        const hf = self.hb.hb_face_create(blob, index);
        // The face keeps its own reference to the file's bytes.
        self.hb.hb_blob_destroy(blob);
        const lf: LoadedFace = .{
            .path = path,
            .index = index,
            .hb = hf,
            .color = self.hb.hb_ot_color_has_paint(hf) != 0 or self.hb.hb_ot_color_has_layers(hf) != 0 or self.hb.hb_ot_color_has_png(hf) != 0,
        };
        self.hb_faces.appendAssumeCapacity(lf);
        return lf;
    }

    /// The face that has `c`: the first in the chain whose character set holds it.
    fn faceFor(self: *Fonts, chain_index: u8, c: u21, prefer_emoji: bool) u16 {
        const faces = self.chain(chain_index).faces.items;
        if (prefer_emoji) {
            for (faces, 0..) |*f, i| {
                const cs = f.charset orelse continue;
                if (self.fc.FcCharSetHasChar(cs, c) == 0) continue;
                const loaded = self.face(chain_index, @intCast(i)) orelse continue;
                if (loaded.color) return @intCast(i);
            }
        }
        for (faces, 0..) |*f, i| {
            const cs = f.charset orelse continue;
            if (f.failed or f.emoji) continue;
            if (self.fc.FcCharSetHasChar(cs, c) != 0) return @intCast(i);
        }
        // Nothing has it: the primary face (it draws its "missing" box).
        for (faces, 0..) |f, i| if (!f.emoji) return @intCast(i);
        return 0;
    }

    /// A face that has both the key and the cap around it, so a keycap is never put together from
    /// two fonts: a colour one first if it asks to be an emoji, else a plain one first.
    fn faceForKeycap(self: *Fonts, chain_index: u8, k: Keycap) ?u16 {
        for ([_]bool{ k.emoji, !k.emoji }) |color| {
            for (self.chain(chain_index).faces.items, 0..) |*f, i| {
                const cs = f.charset orelse continue;
                if (f.failed or f.emoji != color) continue;
                if (self.fc.FcCharSetHasChar(cs, k.key) == 0 or self.fc.FcCharSetHasChar(cs, 0x20E3) == 0) continue;
                if (self.face(chain_index, @intCast(i)) != null) return @intCast(i);
            }
        }
        return null;
    }

    fn primaryFace(self: *Fonts, ci: u8) ?u16 {
        for (self.chain(ci).faces.items, 0..) |f, i| if (!f.emoji) return @intCast(i);
        return null;
    }

    fn sizedFont(self: *Fonts, chain_index: u8, face_index: u16, px64: u32, weight: Weight) ?Sized {
        const key: SizedKey = .{ .chain = chain_index, .face = face_index, .px64 = px64 };
        if (self.sized.get(key)) |s| return s;
        const f = self.face(chain_index, face_index) orelse return null;
        const font = self.hb.hb_font_create(f.hb.?);
        self.hb.hb_font_set_scale(font, @intCast(px64), @intCast(px64));
        if (f.index >> 16 != 0) {
            self.hb.hb_font_set_var_named_instance(font, (f.index >> 16) - 1);
        } else {
            const vars = [_]Variation{.{ .tag = tag("wght"), .value = @floatFromInt(@backingInt(weight)) }};
            self.hb.hb_font_set_variations(font, &vars, 1);
        }
        var ext: FontExtents = .{ .ascender = 0, .descender = 0, .line_gap = 0 };
        _ = self.hb.hb_font_get_h_extents(font, &ext);
        var s: Sized = .{
            .font = font,
            .color = f.color,
            .ascender = @as(f32, @floatFromInt(ext.ascender)) / 64,
            .descender = @as(f32, @floatFromInt(-ext.descender)) / 64,
        };
        // Only the main face (Inter): others (Devanagari, CJK) have no x-height to fit.
        var x_height: i32 = 0;
        if (face_index == self.primaryFace(chain_index) and !f.color and self.hb.hb_ot_metrics_get_position(font, tag("xhgt"), &x_height) != 0)
            s.y_fit = xHeightFit(@as(f32, @floatFromInt(x_height)) / 64);
        self.sized.put(self.gpa, key, s) catch {};
        return s;
    }

    /// Called once per frame: lines not used for a while are forgotten.
    pub fn nextFrame(self: *Fonts) void {
        self.frame += 1;
        if (self.frame % 120 != 0) return;
        var it = self.lines.iterator();
        var stale: std.ArrayList(LineKey) = .empty;
        defer stale.deinit(self.gpa);
        while (it.next()) |e| if (self.frame - e.value_ptr.used > 600) stale.append(self.gpa, e.key_ptr.*) catch {};
        for (stale.items) |k| if (self.lines.fetchRemove(k)) |kv| self.gpa.free(kv.value.line.glyphs);
    }

    /// `text` shaped in `style` at `scale` (physical pixels per logical one). Cached.
    pub fn shape(self: *Fonts, text: []const u8, style: Style, scale: f32) Line {
        const px64: u32 = @intFromFloat(@round(style.size * scale * 64));
        const key: LineKey = .{
            .hash = std.hash.Wyhash.hash(0, text),
            .len = text.len,
            .size = px64,
            .weight = style.weight,
            .italic = style.italic,
            .tabular = style.tabular,
            .scale = @intFromFloat(scale * 1000),
        };
        if (self.lines.getPtr(key)) |cached| {
            cached.used = self.frame;
            return cached.line;
        }
        const line = self.shapeUncached(text, style, px64) catch Line{ .glyphs = &.{}, .width = 0, .px64 = px64, .ascender = 0, .descender = 0 };
        self.lines.put(self.gpa, key, .{ .line = line, .used = self.frame }) catch {};
        return line;
    }

    fn shapeUncached(self: *Fonts, text: []const u8, style: Style, px64: u32) !Line {
        const ci = chainIndex(style.weight, style.italic);
        var glyphs: std.ArrayList(Placed) = .empty;
        errdefer glyphs.deinit(self.gpa);
        var pen: f32 = 0;
        // Ascender and descender of the primary face, so lines line up whatever they contain
        // (physical pixels, like the face's own; guessed if there is no face).
        const px: f32 = @as(f32, @floatFromInt(px64)) / 64.0;
        var ascender: f32 = px * 0.95;
        var descender: f32 = px * 0.25;
        const primary = self.primaryFace(ci);
        if (primary) |pf| if (self.sizedFont(ci, pf, px64, style.weight)) |s| {
            ascender = s.ascender;
            descender = s.descender;
        };
        // Split into runs of one face. Bad UTF-8 (a title cut mid-character by someone) is
        // read as U+FFFD a byte at a time, as HarfBuzz itself does, not as no text at all.
        var run_start: usize = 0;
        var run_face: ?u16 = null;
        var pos: usize = 0;
        while (true) {
            const at = pos;
            const cp: ?u21 = if (pos < text.len) lossy(text, &pos) else null;
            const f: ?u16 = if (cp) |c| blk: {
                if (keycap(text[at..])) |k| {
                    // Keep the whole sequence in one run even if only the key is available.
                    pos = at + k.len;
                    break :blk self.faceForKeycap(ci, k) orelse self.faceFor(ci, k.key, false);
                }
                // Marks, joiners and selectors stay with what they follow.
                if (run_face != null and joins(c)) break :blk run_face;
                const next_is_vs16 = pos + 3 <= text.len and std.mem.eql(u8, text[pos..][0..3], "\u{FE0F}");
                break :blk self.faceFor(ci, c, next_is_vs16 or isEmoji(c));
            } else null;
            if (run_face != null and (f == null or f.? != run_face.?)) {
                try self.shapeRun(&glyphs, text, run_start, at, ci, run_face.?, px64, style, &pen);
                run_start = at;
            }
            if (f == null) break;
            run_face = f;
        }
        return .{ .glyphs = try glyphs.toOwnedSlice(self.gpa), .width = pen, .px64 = px64, .ascender = ascender, .descender = descender };
    }

    fn shapeRun(self: *Fonts, out: *std.ArrayList(Placed), text: []const u8, start: usize, end: usize, ci: u8, face_index: u16, px64: u32, style: Style, pen: *f32) !void {
        const s = self.sizedFont(ci, face_index, px64, style.weight) orelse return;
        const hb = self.hb;
        hb.hb_buffer_clear_contents(self.buffer);
        hb.hb_buffer_add_utf8(self.buffer, text.ptr, @intCast(text.len), @intCast(start), @intCast(end - start));
        hb.hb_buffer_guess_segment_properties(self.buffer);
        const features = [_]Feature{.{ .tag = tag("tnum"), .value = 1, .start = 0, .end = std.math.maxInt(c_uint) }};
        hb.hb_shape(s.font, self.buffer, if (style.tabular) &features else null, if (style.tabular) 1 else 0);
        var n: c_uint = 0;
        const infos = hb.hb_buffer_get_glyph_infos(self.buffer, &n);
        const positions = hb.hb_buffer_get_glyph_positions(self.buffer, &n);
        for (infos[0..n], positions[0..n]) |info, p| {
            try out.append(self.gpa, .{
                .chain = ci,
                .face = face_index,
                .glyph = info.codepoint,
                .x = pen.* + @as(f32, @floatFromInt(p.x_offset)) / 64,
                .y = -@as(f32, @floatFromInt(p.y_offset)) / 64,
                .cluster = info.cluster,
                .pen_end = pen.* + @as(f32, @floatFromInt(p.x_advance)) / 64,
            });
            pen.* += @as(f32, @floatFromInt(p.x_advance)) / 64;
        }
    }

    /// Width in logical pixels.
    pub fn width(self: *Fonts, text: []const u8, style: Style, scale: f32) f32 {
        return self.shape(text, style, scale).width / scale;
    }

    /// How many bytes of `text` fit in `max` logical pixels with "…" after them; `text.len` if
    /// all of it fits.
    pub fn fit(self: *Fonts, text: []const u8, style: Style, scale: f32, max: f32) usize {
        const line = self.shape(text, style, scale);
        if (line.width <= max * scale) return text.len;
        const dots = self.shape("…", style, scale).width;
        const room = max * scale - dots;
        var cut: usize = text.len;
        if (inLogicalOrder(line.glyphs)) {
            // The first glyph that ends past the room starts the cut; cut at its cluster.
            for (line.glyphs) |g| if (g.pen_end > room) {
                cut = g.cluster;
                break;
            };
        } else {
            // Right-to-left runs come in visual order: the longest start that fits, measured.
            var lo: usize = 0;
            var hi: usize = text.len;
            while (lo < hi) {
                var mid = lo + (hi - lo + 1) / 2;
                while (mid > lo and mid < text.len and (text[mid] & 0xc0) == 0x80) mid -= 1;
                if (mid == lo) break;
                if (self.shape(text[0..mid], style, scale).width <= room) lo = mid else hi = mid - 1;
            }
            // The search probes code points and can stop inside a keycap or a combining sequence.
            cut = @import("zui").text.graphemePrefix(text, lo).len;
        }
        if (cut > text.len) cut = text.len;
        // Never leave half a character, or a space before the dots.
        while (cut > 0 and cut < text.len and (text[cut] & 0xc0) == 0x80) cut -= 1;
        while (cut > 0 and text[cut - 1] == ' ') cut -= 1;
        return cut;
    }

    /// The glyph, if it is in its atlas now (or has no pixels, as a space: then it needs none).
    fn held(self: *Fonts, key: GlyphKey) ?Glyph {
        const g = self.glyphs.get(key) orelse return null;
        const atlas = if (g.color) &self.colour else &self.alpha;
        return if (g.empty or g.generation == atlas.generation) g else null;
    }

    fn fontOf(self: *Fonts, key: GlyphKey) ?Sized {
        const weight: Weight = switch (key.chain / 2) {
            0 => .regular,
            1 => .medium,
            2 => .semibold,
            else => .bold,
        };
        return self.sizedFont(key.chain, key.face, key.px64, weight);
    }

    /// The glyph, drawn into its atlas if it wasn't there.
    fn find(self: *Fonts, s: Sized, key: GlyphKey) atlas_mod.Error!Glyph {
        if (self.held(key)) |g| return g;
        const g = try self.rasterize(s, key.glyph, key.sub);
        self.glyphs.put(self.gpa, key, g) catch {};
        return g;
    }

    /// How much taller to draw glyphs so an x-height of `px` pixels becomes a whole number of
    /// pixels (at most a tenth either way; 1 when there is none).
    pub fn xHeightFit(px: f32) f32 {
        if (!(px >= 3)) return 1;
        const k = @round(px) / px;
        return if (@abs(k - 1) <= 0.1) k else 1;
    }

    fn rasterize(self: *Fonts, s: Sized, id: u32, sub: u8) atlas_mod.Error!Glyph {
        const atlas = if (s.color) &self.colour else &self.alpha;
        // Not drawn only to find there is no room.
        if (atlas.full) return error.Full;
        const r = self.raster;
        const dx: f32 = @as(f32, @floatFromInt(sub)) * 64.0 / 3.0;
        const image = if (s.color) blk: {
            r.hb_raster_paint_set_transform(self.paint, 1, 0, 0, 1, dx, 0);
            r.hb_raster_paint_glyph(self.paint, s.font, id);
            break :blk r.hb_raster_paint_render(self.paint);
        } else blk: {
            r.hb_raster_draw_set_transform(self.draw, 1, 0, 0, s.y_fit, dx, 0);
            r.hb_raster_draw_glyph(self.draw, s.font, id);
            break :blk r.hb_raster_draw_render(self.draw);
        };
        const img = image orelse return error.Undrawable;
        defer if (s.color) r.hb_raster_paint_recycle_image(self.paint, img) else r.hb_raster_draw_recycle_image(self.draw, img);
        var e: RasterExtents = undefined;
        r.hb_raster_image_get_extents(img, &e);
        if (e.width == 0 or e.height == 0) return .{ .slot = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .left = 0, .top = 0, .color = s.color, .generation = atlas.generation, .empty = true };
        const slot = try atlas.room(e.width, e.height);
        const pixels = r.hb_raster_image_get_buffer(img);
        // HarfBuzz's rows go bottom to top.
        for (0..e.height) |y| {
            const src = pixels + (e.height - 1 - y) * e.stride;
            const dst = atlas.row(slot, @intCast(y));
            if (s.color) {
                // BGRA (premultiplied) to RGBA.
                for (0..e.width) |x| {
                    dst[x * 4 + 0] = src[x * 4 + 2];
                    dst[x * 4 + 1] = src[x * 4 + 1];
                    dst[x * 4 + 2] = src[x * 4 + 0];
                    dst[x * 4 + 3] = src[x * 4 + 3];
                }
            } else @memcpy(dst, src[0..e.width]);
        }
        atlas.markDirty(slot.y, slot.y + slot.h);
        return .{
            .slot = slot,
            .left = e.x_origin,
            .top = e.y_origin + @as(i32, @intCast(e.height)),
            .color = s.color,
            .generation = atlas.generation,
            .empty = false,
        };
    }

    /// Draws a shaped line with its baseline at (`x`, `baseline`), logical pixels.
    pub fn drawLine(self: *Fonts, painter: *gfx.Painter, line: Line, x: f32, baseline: f32, color: gfx.Color) void {
        const o = painter.toPhys(x, baseline);
        const oy = gfx.whole(o[1]);
        for (line.glyphs) |p| self.drawGlyph(painter, p, line.px64, o[0] + p.x, oy + p.y, color);
    }

    /// Draws `text` from `x` with its baseline at `baseline`; if it is wider than `max`, as much
    /// as fits followed by "…". Returns the width drawn, logical pixels.
    pub fn drawText(self: *Fonts, painter: *gfx.Painter, text: []const u8, style: Style, x: f32, baseline: f32, color: gfx.Color, max: ?f32) f32 {
        const s = painter.scale;
        const line = self.shape(text, style, s);
        if (max == null or line.width <= max.? * s) {
            self.drawLine(painter, line, x, baseline, color);
            return line.width / s;
        }
        const cut = self.fit(text, style, s, max.?);
        const head = self.shape(text[0..cut], style, s);
        self.drawLine(painter, head, x, baseline, color);
        const dots = self.shape("…", style, s);
        self.drawLine(painter, dots, x + head.width / s, baseline, color);
        return (head.width + dots.width) / s;
    }

    /// Call when the frame is built, before `upload`. Usually there is nothing to do. If an atlas
    /// had no room for something the frame shows, it is emptied of what earlier frames left and
    /// packed with this one's pictures (growing, up to its limit, if they need it), and the
    /// frame's shapes are pointed at their new places. The frame itself isn't built again, so
    /// nothing in it (fades, hits, tooltips) happens twice.
    pub fn settle(self: *Fonts, painter: *gfx.Painter, icons: *icons_mod.Cache) void {
        if (self.alpha.full) self.pack(&self.alpha, painter, icons);
        if (self.colour.full) self.pack(&self.colour, painter, icons);
    }

    fn pack(self: *Fonts, atlas: *Atlas, painter: *gfx.Painter, icons: *icons_mod.Cache) void {
        var hash = std.hash.Wyhash.init(0);
        for (painter.uses.items) |u| if (u.color == (atlas == &self.colour)) std.hash.autoHash(&hash, u.picture);
        const uses = hash.final();
        if (atlas.short) |s| if (s.generation == atlas.generation and s.uses == uses) {
            // The same frame that didn't fit before: the same is left out, with nothing drawn
            // again (`full` stays set meanwhile, so nothing new goes in).
            _ = self.packUses(atlas, painter, icons);
            atlas.full = false;
            return;
        };
        atlas.short = null;
        atlas.full = false;
        atlas.clear();
        const name = if (atlas == &self.colour) "colour" else "alpha";
        while (!self.packUses(atlas, painter, icons)) {
            atlas.full = false;
            // More than fits at all, or no memory: what didn't fit isn't shown.
            if (!atlas.grow()) {
                atlas.short = .{ .generation = atlas.generation, .uses = uses };
                log.notef("text.atlas", "{s} {d} px can't hold one frame's {d} pictures; some are left out", .{ name, atlas.size, painter.uses.items.len });
                return;
            }
        }
        log.eventf("text.atlas", "{s} packed again at {d} px", .{ name, atlas.size });
    }

    /// Gives every shape from `atlas` its place there. False if some didn't fit: those are left
    /// out. Buttons' icons go first, then from the top of the picture (a menu, the dock) down.
    fn packUses(self: *Fonts, atlas: *Atlas, painter: *gfx.Painter, icons: *icons_mod.Cache) bool {
        var all = true;
        for ([_]bool{ true, false }) |want_icon| {
            var i = painter.uses.items.len;
            while (i > 0) {
                i -= 1;
                const u = painter.uses.items[i];
                if (u.color != (atlas == &self.colour) or (u.picture == .icon) != want_icon) continue;
                self.placeUse(atlas, painter, icons, u) catch |err| {
                    painter.leaveOut(u);
                    if (err == error.Full) all = false;
                };
            }
        }
        return all;
    }

    fn placeUse(self: *Fonts, atlas: *Atlas, painter: *gfx.Painter, icons: *icons_mod.Cache, u: atlas_mod.Use) atlas_mod.Error!void {
        switch (u.picture) {
            .icon => |key| icons_mod.Cache.place(atlas, painter, u, try icons.find(atlas, key)),
            .glyph => |key| placeGlyph(atlas, painter, u, try self.find(self.fontOf(key) orelse return error.Undrawable, key)),
        }
    }

    fn placeGlyph(atlas: *const Atlas, painter: *gfx.Painter, u: atlas_mod.Use, g: Glyph) void {
        // A space: it was given a shape only because the atlas was full.
        if (g.empty) return painter.leaveOut(u);
        painter.place(u, .{
            u.at[0] + @as(f32, @floatFromInt(g.left)),
            u.at[1] - @as(f32, @floatFromInt(g.top)),
            @floatFromInt(g.slot.w),
            @floatFromInt(g.slot.h),
        }, atlas.uv(g.slot));
    }

    /// Makes the atlas textures, so glyphs can name them before their first upload.
    pub fn attach(self: *Fonts, r: *const gfx.Renderer) void {
        self.alpha.upload(r);
        self.colour.upload(r);
    }

    /// Sends new glyphs to the GPU; call before drawing a frame, after `settle`.
    pub fn upload(self: *Fonts, r: *const gfx.Renderer) void {
        self.alpha.upload(r);
        self.colour.upload(r);
    }

    pub fn drawGlyph(self: *Fonts, painter: *gfx.Painter, p: Placed, px64: u32, px: f32, py: f32, color: gfx.Color) void {
        const whole = @floor(px);
        const sub: u8 = @intFromFloat(@min(2, @floor((px - whole) * 3)));
        const key: GlyphKey = .{ .chain = p.chain, .face = p.face, .px64 = px64, .glyph = p.glyph, .sub = sub };
        var in_color = false;
        const g: ?Glyph = self.held(key) orelse blk: {
            const s = self.fontOf(key) orelse return;
            in_color = s.color;
            break :blk self.find(s, key) catch |err| switch (err) {
                error.Full => null, // `settle` finds it room
                error.Undrawable => return,
            };
        };
        if (g) |got| {
            if (got.empty) return;
            in_color = got.color;
        }
        const atlas = if (in_color) &self.colour else &self.alpha;
        const u = painter.use(atlas.texture, .{ .at = .{ whole, gfx.whole(py) }, .picture = .{ .glyph = key }, .color = in_color }, color) orelse return;
        if (g) |got| placeGlyph(atlas, painter, u, got);
    }
};

/// The next character of `text` at `pos.*` (moved past it); bad UTF-8 is U+FFFD, one byte.
fn lossy(text: []const u8, pos: *usize) u21 {
    const start = pos.*;
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch {
        pos.* += 1;
        return 0xfffd;
    };
    if (start + len > text.len) {
        pos.* += 1;
        return 0xfffd;
    }
    const c = std.unicode.utf8Decode(text[start..][0..len]) catch {
        pos.* += 1;
        return 0xfffd;
    };
    pos.* += len;
    return c;
}

/// Whether the glyphs' clusters never go backwards (no right-to-left run).
fn inLogicalOrder(glyphs: []const Placed) bool {
    var last: u32 = 0;
    for (glyphs) |g| {
        if (g.cluster < last) return false;
        last = g.cluster;
    }
    return true;
}

/// Characters that belong to the run before them: combining marks, joiners, variation selectors,
/// emoji modifiers and tags.
fn joins(c: u21) bool {
    return (c >= 0x300 and c <= 0x36F) or c == 0x200C or c == 0x200D or (c >= 0xFE00 and c <= 0xFE0F) or
        (c >= 0x1F3FB and c <= 0x1F3FF) or (c >= 0xE0020 and c <= 0xE007F) or
        // Devanagari and other Indic signs and vowel marks.
        (c >= 0x900 and c <= 0x903) or (c >= 0x93A and c <= 0x94F) or (c >= 0x951 and c <= 0x957) or (c >= 0x962 and c <= 0x963);
}

const Keycap = struct { key: u21, len: usize, emoji: bool };

/// Whether `text` starts with a keycap ("1️⃣", "#⃣"): a key, perhaps the mark that asks for an
/// emoji, and the cap.
fn keycap(text: []const u8) ?Keycap {
    const cap = "\u{20E3}";
    if (text.len == 0 or !(std.ascii.isDigit(text[0]) or text[0] == '#' or text[0] == '*')) return null;
    if (std.mem.startsWith(u8, text[1..], cap)) return .{ .key = text[0], .len = 1 + cap.len, .emoji = false };
    if (std.mem.startsWith(u8, text[1..], "\u{FE0F}" ++ cap)) return .{ .key = text[0], .len = 1 + 3 + cap.len, .emoji = true };
    return null;
}

/// Pictographs that should come from a colour face even when a text face has them.
fn isEmoji(c: u21) bool {
    return (c >= 0x1F300 and c <= 0x1FAFF) or (c >= 0x2600 and c <= 0x27BF and c != 0x2713 and c != 0x2714) or (c >= 0x1F1E6 and c <= 0x1F1FF);
}

test "bad UTF-8 is read a byte at a time as U+FFFD" {
    const t = std.testing;
    const s = "a\xffé\xe6\x97";
    var pos: usize = 0;
    try t.expectEqual(@as(u21, 'a'), lossy(s, &pos));
    try t.expectEqual(@as(u21, 0xfffd), lossy(s, &pos));
    try t.expectEqual(@as(usize, 2), pos);
    try t.expectEqual(@as(u21, 'é'), lossy(s, &pos));
    // A character cut short at the end: one byte at a time.
    try t.expectEqual(@as(u21, 0xfffd), lossy(s, &pos));
    try t.expectEqual(@as(u21, 0xfffd), lossy(s, &pos));
    try t.expectEqual(s.len, pos);
}

test "keycaps are read whole" {
    const t = std.testing;
    try t.expectEqual(Keycap{ .key = '1', .len = 7, .emoji = true }, keycap("1\u{FE0F}\u{20E3} more").?);
    try t.expectEqual(Keycap{ .key = '#', .len = 4, .emoji = false }, keycap("#\u{20E3}").?);
    for ([_][]const u8{ "", "1", "12", "1\u{FE0F}", "1\u{FE0F}2", "a\u{20E3}", "\u{20E3}", "*\xe2\x83" }) |s| try t.expect(keycap(s) == null);
}

test "right-to-left glyphs are noticed" {
    const ltr = [_]Placed{ .{ .chain = 0, .face = 0, .glyph = 1, .x = 0, .y = 0, .cluster = 0 }, .{ .chain = 0, .face = 0, .glyph = 2, .x = 5, .y = 0, .cluster = 1 } };
    const rtl = [_]Placed{ .{ .chain = 0, .face = 0, .glyph = 1, .x = 0, .y = 0, .cluster = 2 }, .{ .chain = 0, .face = 0, .glyph = 2, .x = 5, .y = 0, .cluster = 0 } };
    try std.testing.expect(inLogicalOrder(&ltr));
    try std.testing.expect(!inLogicalOrder(&rtl));
}

test "x-heights are fitted to whole pixels, gently" {
    const t = std.testing;
    try t.expectApproxEqAbs(@as(f32, 7.0), 7.1 * Fonts.xHeightFit(7.1), 0.001);
    try t.expectApproxEqAbs(@as(f32, 7.0), 6.55 * Fonts.xHeightFit(6.55), 0.001);
    try t.expectEqual(@as(f32, 1), Fonts.xHeightFit(0));
    try t.expectEqual(@as(f32, 1), Fonts.xHeightFit(std.math.nan(f32)));
    // Tiny text would change shape too much: left alone.
    try t.expectEqual(@as(f32, 1), Fonts.xHeightFit(3.4));
}

test "a keycap stays together when no face covers the cap" {
    var fonts = try Fonts.init(std.testing.allocator);
    defer fonts.deinit();
    var fc = fonts.fc.*;
    const KeysOnly = struct {
        fn has(_: *const FcCharSet, cp: u32) callconv(.c) c_int {
            return @intFromBool(cp == '1');
        }
    };
    fc.FcCharSetHasChar = KeysOnly.has;
    fonts.fc = &fc;
    const line = fonts.shape("1\u{FE0F}\u{20E3}", .{}, 1);
    try std.testing.expect(line.glyphs.len != 0);
    for (line.glyphs) |g| try std.testing.expectEqual(@as(u32, 0), g.cluster);
}

test "truncating mixed direction text never splits a keycap" {
    var fonts = try Fonts.init(std.testing.allocator);
    defer fonts.deinit();
    const prefix = "שלום ";
    const cap = "1\u{FE0F}\u{20E3}";
    const line = prefix ++ cap ++ " long title";
    const width = fonts.width(line, .{}, 1);
    var max: f32 = 0;
    while (max < width) : (max += 0.5) {
        const cut = fonts.fit(line, .{}, 1, max);
        try std.testing.expect(cut <= prefix.len or cut >= prefix.len + cap.len);
    }
}
