const ft = @import("ft");
const std = @import("std");

const Atlas = @import("atlas.zig").Atlas;
const Color = @import("color.zig").Color;
const Instance = @import("instance.zig").Instance;

pub const Error = std.mem.Allocator.Error || error{
    FontLoad,
    FreeType,
    HarfBuzz,
    NoFont,
};

// Hinting only snaps glyphs to the pixel grid vertically. Stems stay where
// the font put them, which keeps the spacing of a line independent of size.
const load_flags: c_int = ft.FT_LOAD_DEFAULT | (ft.FT_RENDER_MODE_LIGHT << 16);

const cache_lifetime = 256;
const max_fonts = 8;
const max_axes = 8;

pub const Font = enum(u16) { _ };

pub const FontOptions = struct {
    index: u32 = 0,
};

pub const Variation = struct {
    tag: *const [4]u8,
    value: f32,
};

pub const TextAlign = enum {
    center,
    end,
    start,
};

pub const TextStyle = struct {
    fonts: []const Font,
    size: f32 = 16,
    weight: f32 = 400,
    variations: []const Variation = &.{},
    line_height: ?f32 = null,
    tracking: f32 = 0,
    width: ?f32 = null,
    alignment: TextAlign = .start,
};

pub const Text = struct {
    x: f32,
    y: f32,
    layout: *Layout,
    color: Color = .white,
};

pub const Caret = struct {
    x: f32,
    y: f32,
    height: f32,
};

pub const Glyph = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    atlas_x: f32,
    atlas_y: f32,
    kind: f32,
    font: Font,
    variant: Variant,
    id: u32,
};

const Stop = struct {
    byte: u32,
    x: f32,
};

const Line = struct {
    top: f32,
    first_stop: u32,
    end_stop: u32,
};

pub const Layout = struct {
    width: f32,
    height: f32,
    // A layout drawn at another scale than this comes out at the wrong
    // size.
    scale: f32,

    glyphs: []Glyph,
    lines: []Line,
    stops: []Stop,
    line_height: f32,
    // 26.6 fixed point.
    size: i32,
    generation: u32,
    last_used: u32 = 0,

    pub fn lineCount(self: *const Layout) usize {
        return self.lines.len;
    }

    pub fn indexAt(self: *const Layout, x: f32, y: f32) usize {
        const row = @floor(y * self.scale / self.line_height);
        const last: f32 = @floatFromInt(self.lines.len - 1);
        const clamped = std.math.clamp(row, 0, last);
        const line = self.lines[@intFromFloat(clamped)];

        const target = x * self.scale;
        var best = self.stops[line.first_stop];

        for (self.stops[line.first_stop..line.end_stop]) |stop| {
            const closer = @abs(stop.x - target) < @abs(best.x - target);
            if (closer) best = stop;
        }

        return best.byte;
    }

    pub fn caret(self: *const Layout, index: usize) Caret {
        // A line break offers the same byte twice, at the end of one line
        // and at the start of the next. The later one wins.
        var found_line = self.lines[0];
        var found = self.stops[0];

        for (self.lines) |line| {
            stops: for (self.stops[line.first_stop..line.end_stop]) |stop| {
                if (stop.byte > index) continue :stops;

                found = stop;
                found_line = line;
            }
        }

        return .{
            .x = found.x / self.scale,
            .y = found_line.top / self.scale,
            .height = self.line_height / self.scale,
        };
    }
};

// Zero is the defaults of any font.
const Variant = u16;

const Request = struct {
    fonts: []const Font,
    variants: [max_fonts]Variant = @splat(0),
    size: i32,
    line_height: ?f32,
    tracking: f32,
    width: ?f32,
    alignment: TextAlign,
    scale: f32,

    fn from(style: TextStyle, scale: f32) Request {
        const line_height = if (style.line_height) |height|
            @round(height * scale)
        else
            null;

        return .{
            .fonts = style.fonts[0..@min(style.fonts.len, max_fonts)],
            .size = @intFromFloat(@round(style.size * scale * 64)),
            .line_height = line_height,
            .tracking = style.tracking * scale,
            .width = if (style.width) |width| width * scale else null,
            .alignment = style.alignment,
            .scale = scale,
        };
    }
};

const Face = struct {
    path: []const u8,
    index: u32,
    face: ft.FT_Face,
    shaper: *ft.hb_font_t,
    fixed: bool,
    color: bool,
    axes: [max_axes]Axis = undefined,
    axis_count: usize = 0,
    size: i32 = 0,
    variant: Variant = 0,
    unit: f32 = 1,
};

const Axis = struct {
    tag: u32,
    minimum: f32,
    default: f32,
    maximum: f32,
};

const Coordinates = struct {
    font: Font,
    values: [max_axes]ft.FT_Fixed,
};

const Shaped = struct {
    font: Font,
    variant: Variant,
    id: u32,
    cluster: u32,
    advance: f32,
    x_offset: f32,
    y_offset: f32,
    pen: f32 = 0,
};

const Raster = struct {
    left: f32,
    top: f32,
    width: u32,
    height: u32,
    x: u32,
    y: u32,
    kind: f32,
};

const RasterKey = struct {
    font: Font,
    variant: Variant,
    glyph: u32,
    size: i32,
};

const LineDraft = struct {
    first: usize,
    end: usize,
    origin: f32,
    ink: f32,
};

const LineChance = struct {
    index: usize,
    pen: f32,
    ink: f32,
};

pub const System = struct {
    allocator: std.mem.Allocator,
    library: ft.FT_Library,
    buffer: *ft.hb_buffer_t,
    faces: std.ArrayList(Face) = .empty,
    coordinates: std.ArrayList(Coordinates) = .empty,
    variants: std.AutoHashMapUnmanaged(u64, Variant) = .empty,

    masks: Atlas,
    colors: Atlas,
    rasters: std.AutoHashMapUnmanaged(RasterKey, ?Raster) = .empty,
    generation: u32 = 0,
    atlas_full: bool = false,

    cache: std.AutoHashMapUnmanaged(u64, *Layout) = .empty,
    frame: u32 = 0,

    shaped: std.ArrayList(Shaped) = .empty,
    breaks: std.ArrayList(u8) = .empty,
    drafts: std.ArrayList(LineDraft) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    lines: std.ArrayList(Line) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    scaled: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Error!System {
        var library: ft.FT_Library = null;
        if (ft.FT_Init_FreeType(&library) != 0) return error.FreeType;
        errdefer _ = ft.FT_Done_FreeType(library);

        const buffer = ft.hb_buffer_create() orelse return error.HarfBuzz;
        errdefer ft.hb_buffer_destroy(buffer);
        ft.init_linebreak();

        var masks: Atlas = try .init(allocator, .{
            .kind = .mask,
            .width = 1024,
            .height = 256,
            .max_height = 4096,
        });
        errdefer masks.deinit();

        const colors: Atlas = try .init(allocator, .{
            .kind = .color,
            .width = 1024,
            .height = 128,
            .max_height = 4096,
        });

        return .{
            .allocator = allocator,
            .library = library,
            .buffer = buffer,
            .masks = masks,
            .colors = colors,
        };
    }

    pub fn deinit(self: *System) void {
        const allocator = self.allocator;
        var cached_layouts = self.cache.valueIterator();
        while (cached_layouts.next()) |layout| self.destroy(layout.*);
        self.cache.deinit(allocator);

        self.rasters.deinit(allocator);
        self.coordinates.deinit(allocator);
        self.variants.deinit(allocator);
        self.shaped.deinit(allocator);
        self.breaks.deinit(allocator);
        self.drafts.deinit(allocator);
        self.glyphs.deinit(allocator);
        self.lines.deinit(allocator);
        self.stops.deinit(allocator);
        self.scaled.deinit(allocator);
        self.masks.deinit();
        self.colors.deinit();

        for (self.faces.items) |face| {
            ft.hb_font_destroy(face.shaper);
            _ = ft.FT_Done_Face(face.face);
            allocator.free(face.path);
        }

        self.faces.deinit(allocator);
        ft.hb_buffer_destroy(self.buffer);
        _ = ft.FT_Done_FreeType(self.library);
    }

    pub fn loadFont(
        self: *System,
        path: [:0]const u8,
        options: FontOptions,
    ) Error!Font {
        for (self.faces.items, 0..) |existing, slot| {
            const same = existing.index == options.index and std.mem.eql(
                u8,
                existing.path,
                path,
            );
            if (same) return @fromBackingInt(@intCast(slot));
        }

        var face: ft.FT_Face = null;
        const index: c_long = @intCast(options.index);
        if (ft.FT_New_Face(self.library, path.ptr, index, &face) != 0)
            return error.FontLoad;
        errdefer _ = ft.FT_Done_Face(face);

        const flags = face.*.face_flags;
        const shaper = ft.hb_ft_font_create_referenced(face) orelse
            return error.HarfBuzz;
        errdefer ft.hb_font_destroy(shaper);

        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);

        const color = flags & ft.FT_FACE_FLAG_COLOR != 0;
        const color_flags: c_int = @intCast(load_flags | ft.FT_LOAD_COLOR);

        ft.hb_ft_font_set_load_flags(
            shaper,
            if (color) color_flags else load_flags,
        );

        var loaded: Face = .{
            .path = owned_path,
            .index = options.index,
            .face = face,
            .shaper = shaper,
            .fixed = flags & ft.FT_FACE_FLAG_SCALABLE == 0 and
                flags & ft.FT_FACE_FLAG_FIXED_SIZES != 0,
            .color = color,
        };
        if (flags & ft.FT_FACE_FLAG_MULTIPLE_MASTERS != 0)
            self.readAxes(&loaded);

        if (self.coordinates.items.len == 0) {
            try self.coordinates.append(self.allocator, .{
                .font = @fromBackingInt(@intCast(0)),
                .values = @splat(0),
            });
        }

        try self.faces.append(self.allocator, loaded);

        return @fromBackingInt(@intCast(self.faces.items.len - 1));
    }

    fn readAxes(self: *System, face: *Face) void {
        var master: [*c]ft.FT_MM_Var = null;
        if (ft.FT_Get_MM_Var(face.face, &master) != 0) return;
        defer _ = ft.FT_Done_MM_Var(self.library, master);

        face.axis_count = @min(master.*.num_axis, max_axes);

        for (face.axes[0..face.axis_count], 0..) |*axis, index| {
            const source = master.*.axis[index];

            axis.* = .{
                .tag = @intCast(source.tag),
                .minimum = fixed16(source.minimum),
                .default = fixed16(source.def),
                .maximum = fixed16(source.maximum),
            };
        }
    }

    fn variantFor(self: *System, font: Font, style: TextStyle) Variant {
        const face = &self.faces.items[@backingInt(font)];
        if (face.axis_count == 0) return 0;

        var record: Coordinates = .{
            .font = font,
            .values = @splat(0),
        };
        var changed = false;

        for (face.axes[0..face.axis_count], 0..) |axis, index| {
            var value = axis.default;
            if (axis.tag == tag("wght")) value = style.weight;
            if (axis.tag == tag("opsz")) value = style.size;

            for (style.variations) |variation| {
                if (axis.tag == tag(variation.tag)) value = variation.value;
            }

            value = std.math.clamp(value, axis.minimum, axis.maximum);

            // Every distinct value means drawing every glyph again, so a
            // value that is being animated moves in steps.
            const range = axis.maximum - axis.minimum;
            const step: f32 = if (range >= 50)
                5
            else if (range >= 10)
                1
            else
                range / 16;
            if (step > 0) {
                const steps = @round((value - axis.minimum) / step);
                value = axis.minimum + steps * step;
            }

            if (value != axis.default) changed = true;
            record.values[index] = @intFromFloat(@round(value * 65536));
        }
        if (!changed) return 0;

        const key = std.hash.Wyhash.hash(0, std.mem.asBytes(&record));
        if (self.variants.get(key)) |found| return found;

        const variant: Variant = @intCast(self.coordinates.items.len);

        self.coordinates.append(self.allocator, record) catch return 0;
        self.variants.put(self.allocator, key, variant) catch {
            // Only the lookup is lost; the next request adds another copy.
        };

        return variant;
    }

    pub fn endFrame(self: *System) void {
        self.frame +%= 1;

        // Emptying an atlas in the middle of a frame would pull the images
        // out from under the glyphs already drawn, so it waits until here.
        if (self.atlas_full) {
            self.atlas_full = false;
            self.masks.clear();
            self.colors.clear();
            self.rasters.clearRetainingCapacity();
            self.generation +%= 1;
        }

        if (self.frame % cache_lifetime != 0) return;

        var entries = self.cache.iterator();
        while (entries.next()) |entry| {
            const idle = self.frame -% entry.value_ptr.*.last_used;
            if (idle < cache_lifetime) continue;

            self.destroy(entry.value_ptr.*);
            self.cache.removeByPtr(entry.key_ptr);
        }
    }

    // The layout lives only while it is asked for every now and then, so do not
    // hold on to it across frames.
    pub fn cached(
        self: *System,
        string: []const u8,
        style: TextStyle,
        scale: f32,
    ) ?*Layout {
        if (style.fonts.len == 0) return null;

        const request: Request = .from(style, scale);
        const key = cacheKey(string, style, request);
        if (self.cache.get(key)) |found| {
            found.last_used = self.frame;

            return found;
        }

        const layout = self.build(string, style, request) catch return null;
        layout.last_used = self.frame;
        self.cache.put(self.allocator, key, layout) catch {
            self.destroy(layout);

            return null;
        };

        return layout;
    }

    pub fn create(
        self: *System,
        string: []const u8,
        style: TextStyle,
        scale: f32,
    ) Error!*Layout {
        if (style.fonts.len == 0) return error.NoFont;

        return self.build(string, style, .from(style, scale));
    }

    pub fn destroy(self: *System, layout: *Layout) void {
        self.allocator.free(layout.glyphs);
        self.allocator.free(layout.lines);
        self.allocator.free(layout.stops);
        self.allocator.destroy(layout);
    }

    pub fn prepare(self: *System, layout: *Layout) void {
        if (layout.generation == self.generation) return;

        layout.generation = self.generation;

        for (layout.glyphs) |*glyph| {
            const image = self.raster(
                glyph.font,
                glyph.variant,
                glyph.id,
                layout.size,
            ) orelse {
                // It reads an empty part of the atlas for the frame it
                // takes to make room.
                glyph.atlas_x = 0;
                glyph.atlas_y = 0;
                glyph.width = 0;
                glyph.height = 0;
                continue;
            };

            glyph.atlas_x = @floatFromInt(image.x);
            glyph.atlas_y = @floatFromInt(image.y);
            glyph.width = @floatFromInt(image.width);
            glyph.height = @floatFromInt(image.height);
        }
    }

    fn build(
        self: *System,
        string: []const u8,
        style: TextStyle,
        unresolved: Request,
    ) Error!*Layout {
        const allocator = self.allocator;
        var request = unresolved;
        for (request.fonts, 0..) |font, index|
            request.variants[index] = self.variantFor(font, style);

        try self.shape(string, request);
        try self.breakLines(string, request);

        const primary = self.sized(
            request.fonts[0],
            request.variants[0],
            request.size,
        );
        const metrics = primary.face.*.size.*.metrics;
        const natural = @round(fixed(metrics.height) * primary.unit);
        const ascent = @round(fixed(metrics.ascender) * primary.unit);
        const line_height = request.line_height orelse natural;
        const lead = @round((line_height - natural) / 2);

        var longest: f32 = 0;
        for (self.drafts.items) |draft|
            longest = @max(longest, draft.ink - draft.origin);

        const box = request.width orelse longest;

        self.glyphs.clearRetainingCapacity();
        self.lines.clearRetainingCapacity();
        self.stops.clearRetainingCapacity();

        const shaped = self.shaped.items;
        const end_pen = endPen(shaped);

        for (self.drafts.items, 0..) |draft, row| {
            const spare = box - (draft.ink - draft.origin);
            const indent = @round(switch (request.alignment) {
                .start => 0,
                .center => spare / 2,
                .end => spare,
            });
            const top = @as(f32, @floatFromInt(row)) * line_height;
            const baseline = top + lead + ascent;
            const first_stop: u32 = @intCast(self.stops.items.len);

            var previous: ?u32 = null;

            glyphs: for (shaped[draft.first..draft.end]) |glyph| {
                if (previous != glyph.cluster) {
                    try self.stops.append(allocator, .{
                        .byte = glyph.cluster,
                        .x = indent + glyph.pen - draft.origin,
                    });
                    previous = glyph.cluster;
                }

                // Fonts draw a placeholder for control characters.
                if (string[glyph.cluster] < ' ') continue :glyphs;

                const image = self.raster(
                    glyph.font,
                    glyph.variant,
                    glyph.id,
                    request.size,
                ) orelse continue :glyphs;
                const pen = @round(glyph.pen - draft.origin + glyph.x_offset);

                try self.glyphs.append(allocator, .{
                    .x = indent + pen + image.left,
                    .y = baseline - @round(glyph.y_offset) - image.top,
                    .width = @floatFromInt(image.width),
                    .height = @floatFromInt(image.height),
                    .atlas_x = @floatFromInt(image.x),
                    .atlas_y = @floatFromInt(image.y),
                    .kind = image.kind,
                    .font = glyph.font,
                    .variant = glyph.variant,
                    .id = glyph.id,
                });
            }

            // The end of the line is also where the caret goes on a line
            // without any characters.
            const ends_inside = draft.end < shaped.len;
            const line_end = if (ends_inside)
                shaped[draft.end].pen
            else
                end_pen;
            const end_byte: u32 = if (ends_inside)
                shaped[draft.end].cluster
            else
                @intCast(string.len);

            try self.stops.append(allocator, .{
                .byte = end_byte,
                .x = indent + line_end - draft.origin,
            });
            try self.lines.append(allocator, .{
                .top = top,
                .first_stop = first_stop,
                .end_stop = @intCast(self.stops.items.len),
            });
        }

        const layout = try allocator.create(Layout);
        errdefer allocator.destroy(layout);

        const glyphs = try allocator.dupe(Glyph, self.glyphs.items);
        errdefer allocator.free(glyphs);

        const lines = try allocator.dupe(Line, self.lines.items);
        errdefer allocator.free(lines);

        const stops = try allocator.dupe(Stop, self.stops.items);

        const line_count: f32 = @floatFromInt(lines.len);

        layout.* = .{
            .width = @ceil(longest) / request.scale,
            .height = line_count * line_height / request.scale,
            .scale = request.scale,
            .glyphs = glyphs,
            .lines = lines,
            .stops = stops,
            .line_height = line_height,
            .size = request.size,
            .generation = self.generation,
        };

        return layout;
    }

    fn shape(self: *System, string: []const u8, request: Request) Error!void {
        self.shaped.clearRetainingCapacity();

        const unicode = ft.hb_unicode_funcs_get_default();

        // HarfBuzz shapes one font and one script at a time, so the string
        // is cut wherever either changes.
        var start: usize = 0;
        while (start < string.len) {
            const first = decode(string[start..]);
            const chosen = self.fontFor(string, start, request.fonts);
            var script = ft.hb_unicode_script(unicode, first.codepoint);
            var end = start + first.length;
            while (end < string.len) {
                const next = decode(string[end..]);
                // A joiner or a modifier belongs to the character before it
                // whichever font holds it.
                if (!continues(next.codepoint)) {
                    const font = self.fontFor(string, end, request.fonts);
                    if (font != chosen) break;

                    const next_script = ft.hb_unicode_script(
                        unicode,
                        next.codepoint,
                    );
                    if (specific(next_script)) {
                        const other = next_script != script;
                        if (specific(script) and other) break;

                        script = next_script;
                    }
                }
                end += next.length;
            }
            try self.shapeRun(string, .{
                .start = start,
                .end = end,
                .font = request.fonts[chosen],
                .variant = request.variants[chosen],
                .script = script,
                .size = request.size,
            });
            start = end;
        }

        var pen: f32 = 0;
        var index: usize = 0;
        const shaped = self.shaped.items;
        while (index < shaped.len) {
            // Glyphs of one cluster are one character to the reader, and
            // the tracking goes after all of them.
            const cluster = shaped[index].cluster;
            while (index < shaped.len and shaped[index].cluster == cluster) {
                if (isLineFeed(string[cluster])) shaped[index].advance = 0;
                shaped[index].pen = pen;
                pen += shaped[index].advance;
                index += 1;
            }

            shaped[index - 1].advance += request.tracking;
            pen += request.tracking;
        }
    }

    const Run = struct {
        start: usize,
        end: usize,
        font: Font,
        variant: Variant,
        script: ft.hb_script_t,
        size: i32,
    };

    fn shapeRun(self: *System, string: []const u8, run: Run) Error!void {
        const face = self.sized(run.font, run.variant, run.size);
        const buffer = self.buffer;

        ft.hb_buffer_reset(buffer);
        // The whole string is passed so that the shaper sees what surrounds
        // the run.
        ft.hb_buffer_add_utf8(
            buffer,
            string.ptr,
            @intCast(string.len),
            @intCast(run.start),
            @intCast(run.end - run.start),
        );
        ft.hb_buffer_set_direction(buffer, ft.HB_DIRECTION_LTR);
        if (specific(run.script)) ft.hb_buffer_set_script(buffer, run.script);
        ft.hb_buffer_guess_segment_properties(buffer);
        ft.hb_shape(face.shaper, buffer, null, 0);

        var count: c_uint = 0;
        const infos = ft.hb_buffer_get_glyph_infos(buffer, &count);
        const positions = ft.hb_buffer_get_glyph_positions(buffer, &count);

        try self.shaped.ensureUnusedCapacity(self.allocator, count);

        for (0..count) |index| {
            const position = positions[index];

            self.shaped.appendAssumeCapacity(.{
                .font = run.font,
                .variant = run.variant,
                .id = infos[index].codepoint,
                .cluster = infos[index].cluster,
                .advance = fixed(position.x_advance) * face.unit,
                .x_offset = fixed(position.x_offset) * face.unit,
                .y_offset = fixed(position.y_offset) * face.unit,
            });
        }
    }

    fn breakLines(
        self: *System,
        string: []const u8,
        request: Request,
    ) Error!void {
        const allocator = self.allocator;

        self.drafts.clearRetainingCapacity();
        try self.breaks.resize(allocator, string.len);

        if (string.len > 0) {
            ft.set_linebreaks_utf8(
                string.ptr,
                string.len,
                null,
                self.breaks.items.ptr,
            );
        }

        const breaks = self.breaks.items;
        const shaped = self.shaped.items;

        var chance: ?LineChance = null;
        var first: usize = 0;
        var origin: f32 = 0;
        var ink: f32 = 0;

        var index: usize = 0;
        while (index < shaped.len) {
            const cluster = shaped[index].cluster;
            var end = index + 1;
            while (end < shaped.len and shaped[end].cluster == cluster)
                end += 1;

            const next_byte = if (end < shaped.len)
                shaped[end].cluster
            else
                string.len;
            const after = shaped[end - 1].pen + shaped[end - 1].advance;
            const blank = isBlank(string[cluster..]);

            // Blanks may hang past the edge; they are not seen there.
            if (request.width) |limit| {
                const overflows = after - origin > limit and index > first;
                if (!blank and overflows) {
                    const cut: LineChance = chance orelse .{
                        .index = index,
                        .pen = shaped[index].pen,
                        .ink = ink,
                    };

                    try self.drafts.append(allocator, .{
                        .first = first,
                        .end = cut.index,
                        .origin = origin,
                        .ink = @min(cut.ink, cut.pen),
                    });
                    first = cut.index;
                    origin = cut.pen;
                    ink = @max(ink, origin);
                    chance = null;
                    // Looked at again: what moved to the new line may be
                    // too long for it as well.
                    continue;
                }
            }

            if (!blank) ink = after - request.tracking;

            const verdict = breaks[next_byte - 1];
            const must = verdict == ft.LINEBREAK_MUSTBREAK;
            if (must and next_byte < string.len) {
                try self.drafts.append(allocator, .{
                    .first = first,
                    .end = end,
                    .origin = origin,
                    .ink = ink,
                });
                first = end;
                origin = after;
                ink = after;
                chance = null;
            } else if (verdict == ft.LINEBREAK_ALLOWBREAK) {
                chance = .{
                    .index = end,
                    .pen = after,
                    .ink = ink,
                };
            }

            index = end;
        }

        const end_pen = endPen(shaped);

        try self.drafts.append(allocator, .{
            .first = first,
            .end = shaped.len,
            .origin = origin,
            .ink = @max(ink, origin),
        });

        // A line feed at the very end opens a line for the caret to go to.
        if (string.len > 0 and string[string.len - 1] == '\n') {
            try self.drafts.append(allocator, .{
                .first = shaped.len,
                .end = shaped.len,
                .origin = end_pen,
                .ink = end_pen,
            });
        }
    }

    fn raster(
        self: *System,
        font: Font,
        variant: Variant,
        glyph: u32,
        size: i32,
    ) ?Raster {
        const key: RasterKey = .{
            .font = font,
            .variant = variant,
            .glyph = glyph,
            .size = size,
        };
        if (self.rasters.get(key)) |found| return found;

        const drawn = self.draw(key) catch |failure| switch (failure) {
            // Not remembered, so that it is tried again once there is room.
            error.AtlasFull => {
                self.atlas_full = true;

                return null;
            },
            error.OutOfMemory => return null,
        };
        self.rasters.put(self.allocator, key, drawn) catch {
            // Drawn again the next time it is asked for.
        };

        return drawn;
    }

    fn draw(
        self: *System,
        key: RasterKey,
    ) (std.mem.Allocator.Error || error{AtlasFull})!?Raster {
        const face = self.sized(key.font, key.variant, key.size);
        var flags = load_flags | ft.FT_LOAD_RENDER;
        if (face.color) flags |= ft.FT_LOAD_COLOR;

        if (ft.FT_Load_Glyph(face.face, key.glyph, @intCast(flags)) != 0)
            return null;

        const slot = face.face.*.glyph;
        const bitmap = slot.*.bitmap;
        if (bitmap.width == 0 or bitmap.rows == 0) return null;

        const left: f32 = @floatFromInt(slot.*.bitmap_left);
        const top: f32 = @floatFromInt(slot.*.bitmap_top);

        if (bitmap.pixel_mode == ft.FT_PIXEL_MODE_GRAY) {
            const spot = self.masks.add(
                bitmap.buffer,
                bitmap.width,
                bitmap.rows,
                @intCast(bitmap.pitch),
            ) orelse return error.AtlasFull;

            return .{
                .left = left,
                .top = top,
                .width = bitmap.width,
                .height = bitmap.rows,
                .x = spot.x,
                .y = spot.y,
                .kind = Instance.kind_glyph,
            };
        }
        if (bitmap.pixel_mode != ft.FT_PIXEL_MODE_BGRA) return null;

        const width = scaledSide(bitmap.width, face.unit);
        const height = scaledSide(bitmap.rows, face.unit);

        try self.scaled.resize(self.allocator, width * height * 4);

        const source: Bitmap = .{
            .pixels = bitmap.buffer,
            .width = bitmap.width,
            .height = bitmap.rows,
            .pitch = @intCast(bitmap.pitch),
        };

        resample(source, self.scaled.items, width, height);

        const spot = self.colors.add(
            self.scaled.items.ptr,
            width,
            height,
            width * 4,
        ) orelse return error.AtlasFull;

        return .{
            .left = @round(left * face.unit),
            .top = @round(top * face.unit),
            .width = width,
            .height = height,
            .x = spot.x,
            .y = spot.y,
            .kind = Instance.kind_color_glyph,
        };
    }

    fn fontFor(
        self: *System,
        string: []const u8,
        at: usize,
        fonts: []const Font,
    ) usize {
        const here = decode(string[at..]);
        const after = at + here.length;

        // A character followed by the emoji selector is meant in color,
        // even when a font before the emoji one has it in outline.
        const emoji_selector = 0xFE0F;
        const selected = after < string.len and
            decode(string[after..]).codepoint == emoji_selector;
        if (selected) {
            for (fonts, 0..) |font, index| {
                const face = self.faces.items[@backingInt(font)];
                const found = ft.FT_Get_Char_Index(face.face, here.codepoint);
                if (face.color and found != 0) return index;
            }
        }

        for (fonts, 0..) |font, index| {
            const face = self.faces.items[@backingInt(font)].face;
            if (ft.FT_Get_Char_Index(face, here.codepoint) != 0) return index;
        }

        return 0;
    }

    // A face holds one variant and one size at a time.
    fn sized(self: *System, font: Font, variant: Variant, size: i32) *Face {
        const face = &self.faces.items[@backingInt(font)];
        if (face.size == size and face.variant == variant) return face;

        if (face.variant != variant) {
            face.variant = variant;

            var values = self.coordinates.items[variant].values;

            if (variant == 0) {
                for (face.axes[0..face.axis_count], 0..) |axis, index|
                    values[index] = @intFromFloat(@round(axis.default * 65536));
            }

            _ = ft.FT_Set_Var_Design_Coordinates(
                face.face,
                @intCast(face.axis_count),
                &values,
            );
        }

        face.size = size;

        if (face.fixed) {
            const best = closestBitmap(face.face, size);
            _ = ft.FT_Select_Size(face.face, @intCast(best));

            const chosen = face.face.*.available_sizes[best].y_ppem;

            face.unit = @as(f32, @floatFromInt(size)) /
                @as(f32, @floatFromInt(chosen));
        } else {
            _ = ft.FT_Set_Char_Size(face.face, 0, size, 72, 72);
            face.unit = 1;
        }

        ft.hb_ft_font_changed(face.shaper);

        return face;
    }
};

fn cacheKey(string: []const u8, style: TextStyle, request: Request) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(string);
    hasher.update(std.mem.sliceAsBytes(request.fonts));
    hasher.update(std.mem.asBytes(&request.size));
    hasher.update(std.mem.asBytes(&style.weight));

    for (style.variations) |variation| {
        hasher.update(variation.tag);
        hasher.update(std.mem.asBytes(&variation.value));
    }

    hasher.update(std.mem.asBytes(&request.tracking));

    // No real line height or width is negative.
    const line_height: f32 = request.line_height orelse -1;
    const width: f32 = request.width orelse -1;

    hasher.update(std.mem.asBytes(&line_height));
    hasher.update(std.mem.asBytes(&width));
    hasher.update(std.mem.asBytes(&request.alignment));

    return hasher.final();
}

// The smallest bitmap that is at least as large as asked for scales down
// the best; failing that, the largest there is.
fn closestBitmap(face: ft.FT_Face, size: i32) usize {
    const sizes = face.*.available_sizes;
    const count: usize = @intCast(face.*.num_fixed_sizes);
    var best: usize = 0;

    for (0..count) |index| {
        const candidate = sizes[index].y_ppem;
        const current = sizes[best].y_ppem;
        const better = if (current < size)
            candidate > current
        else
            candidate >= size and candidate < current;
        if (better) best = index;
    }

    return best;
}

fn endPen(shaped: []const Shaped) f32 {
    if (shaped.len == 0) return 0;

    const last = shaped[shaped.len - 1];

    return last.pen + last.advance;
}

fn scaledSide(side: u32, unit: f32) u32 {
    const scaled = @round(@as(f32, @floatFromInt(side)) * unit);

    return @max(1, @as(u32, @intFromFloat(scaled)));
}

fn fixed16(value: i64) f32 {
    return @as(f32, @floatFromInt(value)) / 65536.0;
}

fn tag(letters: *const [4]u8) u32 {
    return std.mem.readInt(u32, letters, .big);
}

// 26.6 fixed point to pixels.
fn fixed(value: i64) f32 {
    return @as(f32, @floatFromInt(value)) / 64.0;
}

// BGRA, with rows `pitch` bytes apart.
const Bitmap = struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    pitch: usize,
};

fn resample(
    source: Bitmap,
    destination: []u8,
    width: u32,
    height: u32,
) void {
    const source_width = source.width;
    const source_height = source.height;
    for (0..height) |y| {
        const top = y * source_height / height;
        const bottom = @max(top + 1, (y + 1) * source_height / height);

        for (0..width) |x| {
            const left = x * source_width / width;
            const right = @max(left + 1, (x + 1) * source_width / width);

            var sum: [4]u32 = .{ 0, 0, 0, 0 };

            for (top..bottom) |row| {
                for (left..right) |column| {
                    const at = row * source.pitch + column * 4;
                    const pixel = source.pixels[at..][0..4];

                    sum[0] += pixel[2];
                    sum[1] += pixel[1];
                    sum[2] += pixel[0];
                    sum[3] += pixel[3];
                }
            }

            const count: u32 = @intCast((bottom - top) * (right - left));
            const out = destination[(y * width + x) * 4 ..][0..4];
            for (out, sum) |*channel, total|
                channel.* = @intCast((total + count / 2) / count);
        }
    }
}

const Decoded = struct {
    codepoint: u21,
    length: usize,
};

fn decode(bytes: []const u8) Decoded {
    const replacement: Decoded = .{
        .codepoint = 0xFFFD,
        .length = 1,
    };
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch
        return replacement;
    if (length > bytes.len) return replacement;

    const decoded = switch (length) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch null,
        else => unreachable,
    };
    const codepoint: u21 = decoded orelse return replacement;

    return .{
        .codepoint = codepoint,
        .length = length,
    };
}

// Combining marks, joiners, variation selectors and skin tones, which only
// make sense attached to the character before them.
fn continues(codepoint: u21) bool {
    return switch (codepoint) {
        0x0300...0x036F,
        0x200C,
        0x200D,
        0x20E3,
        0x3099,
        0x309A,
        0xFE00...0xFE0F,
        0x1F3FB...0x1F3FF,
        0xE0020...0xE007F,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

fn specific(script: ft.hb_script_t) bool {
    return script != ft.HB_SCRIPT_COMMON and
        script != ft.HB_SCRIPT_INHERITED and
        script != ft.HB_SCRIPT_UNKNOWN;
}

fn isLineFeed(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}

fn isBlank(bytes: []const u8) bool {
    return switch (bytes[0]) {
        ' ', '\t', '\n', '\r' => true,
        else => std.mem.startsWith(u8, bytes, "\u{3000}"),
    };
}
