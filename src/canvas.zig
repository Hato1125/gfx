const std = @import("std");

const backend_zig = @import("backend/vk/backend.zig");
const Backend = backend_zig.Backend;
const blur_plan = @import("blur.zig");
const Color = @import("color.zig").Color;
const effect_zig = @import("effect.zig");
const Effect = effect_zig.Effect;
const max_shader_params = effect_zig.max_shader_params;
const Pass = effect_zig.Pass;
const Shader = effect_zig.Shader;
const ShaderSource = effect_zig.ShaderSource;
const geometry = @import("geometry.zig");
const Bounds = geometry.Bounds;
const Corners = geometry.Corners;
const Extent = geometry.Extent;
const image_zig = @import("image.zig");
const Image = image_zig.Image;
const ImageData = image_zig.ImageData;
const Picture = image_zig.Picture;
const Instance = @import("instance.zig").Instance;
const layer_zig = @import("layer.zig");
const Composite = layer_zig.Composite;
const Layer = layer_zig.Layer;
const max_depth = layer_zig.max_depth;
const max_effects = layer_zig.max_effects;
const material_zig = @import("material.zig");
const Material = material_zig.Material;
const MaterialFill = material_zig.MaterialFill;
const MaterialPass = material_zig.MaterialPass;
const MaterialSource = material_zig.MaterialSource;
const shape = @import("shape.zig");
const Circle = shape.Circle;
const Rect = shape.Rect;
const Surface = @import("surface.zig").Surface;
const text = @import("text.zig");
const Font = text.Font;
const FontOptions = text.FontOptions;
const Text = text.Text;
const TextLayout = text.Layout;
const TextStyle = text.TextStyle;
const TextSystem = text.System;

pub const Error = backend_zig.Error || text.Error;

const max_instances = 16384;
const max_layers = 1024;
const max_image_changes = 2048;
const max_passes = 1024;

const nowhere: [4]f32 = .{
    std.math.inf(f32),
    std.math.inf(f32),
    -std.math.inf(f32),
    -std.math.inf(f32),
};

pub const Options = struct {
    surface: Surface,
    // Has to outlive the canvas.
    texts: ?*TextSystem = null,
    // Shows what is behind the window through the parts left unpainted.
    transparent: bool = false,
};

pub const Frame = struct {
    width: u32,
    height: u32,
    scale: f32 = 1,
    background: Color = .black,
    time: f32 = 0,
    vsync: bool = true,
};

// Left, top, right, bottom in pixels, and the radii clockwise from the top
// left.
const Clip = struct {
    bounds: [4]f32,
    radii: [4]f32 = .{ 0, 0, 0, 0 },

    // Each corner of the result is rounded like the corner it shares with
    // `self` or `other`, and square where two edges only happen to cross.
    fn intersect(self: Clip, other: Clip) Clip {
        const bounds = overlap(self.bounds, other.bounds);
        // The horizontal and the vertical edge that meet at each corner.
        const edges = [4][2]usize{
            .{ 0, 1 },
            .{ 2, 1 },
            .{ 2, 3 },
            .{ 0, 3 },
        };
        var radii: [4]f32 = undefined;
        for (&radii, edges, 0..) |*radius, edge, corner| {
            radius.* = 0;

            for ([_]Clip{ self, other }) |source| {
                const shared = source.bounds[edge[0]] == bounds[edge[0]] and
                    source.bounds[edge[1]] == bounds[edge[1]];
                if (shared) radius.* = @max(radius.*, source.radii[corner]);
            }
        }

        return .{
            .bounds = bounds,
            .radii = radii,
        };
    }
};

const State = struct {
    x: f32,
    y: f32,
    clip: Clip,
    layer: usize,
    // A separate layer is moved, scaled or blurred after it is drawn, so
    // what lies outside its clip may still reach what is inside.
    cull: bool = true,
    bounds: [4]f32 = nowhere,

    fn hides(
        self: State,
        left: f32,
        top: f32,
        right: f32,
        bottom: f32,
    ) bool {
        if (!self.cull) return false;

        const clip = self.clip.bounds;

        return right <= clip[0] or
            left >= clip[2] or
            bottom <= clip[1] or
            top >= clip[3];
    }
};

const LayerRecord = struct {
    effects: [max_effects]Pass = undefined,
    effect_count: usize = 0,
    separate: bool,
    how: Composite,
};

const Command = struct {
    kind: Kind,
    index: usize,
    at: usize,

    const Kind = enum {
        image,
        layer_begin,
        layer_end,
        material,
    };
};

const MaterialRecord = struct {
    backend: u32 = 0,
    blur: f32 = 0,
    reach: f32 = 0,
};

const ImageRecord = struct {
    backend: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
};

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    backend: Backend,
    texts: *TextSystem,
    owns_texts: bool,
    images: std.ArrayList(ImageRecord) = .empty,
    shaders: std.ArrayList(u32) = .empty,
    materials: std.ArrayList(MaterialRecord) = .empty,
    bound_image: u32 = 0,
    image_changes: usize = 0,
    scale: f32 = 1,

    instances: []Instance = &.{},
    instance_count: usize = 0,
    layers: []LayerRecord,
    layer_count: usize = 0,
    commands: []Command,
    command_count: usize = 0,
    passes: []MaterialPass,
    pass_count: usize = 0,
    states: [max_depth]State = undefined,
    depth: usize = 0,

    pub fn init(allocator: std.mem.Allocator, options: Options) Error!Canvas {
        const layers = try allocator.alloc(LayerRecord, max_layers);
        errdefer allocator.free(layers);

        const command_count = max_layers * 2 + max_image_changes + max_passes;
        const commands = try allocator.alloc(Command, command_count);
        errdefer allocator.free(commands);

        const passes = try allocator.alloc(MaterialPass, max_passes);
        errdefer allocator.free(passes);

        const owns_texts = options.texts == null;
        const texts = options.texts orelse try allocator.create(TextSystem);
        errdefer if (owns_texts) allocator.destroy(texts);
        if (owns_texts) texts.* = try .init(allocator);
        errdefer if (owns_texts) texts.deinit();
        // The backend starts without textures, whatever was drawn into the
        // atlases before.
        texts.masks.invalidate();
        texts.colors.invalidate();

        return .{
            .allocator = allocator,
            .backend = try .init(
                allocator,
                options.surface,
                options.transparent,
            ),
            .texts = texts,
            .owns_texts = owns_texts,
            .layers = layers,
            .commands = commands,
            .passes = passes,
        };
    }

    pub fn deinit(self: *Canvas) void {
        for (self.images.items) |slot|
            if (slot.backend != 0) self.backend.destroyImage(slot.backend);

        self.images.deinit(self.allocator);

        for (self.shaders.items) |program|
            if (program != 0) self.backend.destroyShader(program);

        self.shaders.deinit(self.allocator);

        for (self.materials.items) |material| {
            if (material.backend != 0)
                self.backend.destroyShader(material.backend);
        }

        self.materials.deinit(self.allocator);
        self.backend.deinit();

        if (self.owns_texts) {
            self.texts.deinit();
            self.allocator.destroy(self.texts);
        }

        self.allocator.free(self.passes);
        self.allocator.free(self.commands);
        self.allocator.free(self.layers);
    }

    pub fn begin(self: *Canvas, frame: Frame) void {
        self.scale = frame.scale;
        self.instance_count = 0;
        self.bound_image = 0;
        self.image_changes = 0;
        self.layer_count = 0;
        self.command_count = 0;
        self.pass_count = 0;
        self.depth = 0;
        self.states[0] = .{
            .x = 0,
            .y = 0,
            .clip = .{
                .bounds = .{
                    0,
                    0,
                    @floatFromInt(frame.width),
                    @floatFromInt(frame.height),
                },
            },
            .layer = 0,
        };

        const instances = self.backend.beginFrame(.{
            .width = frame.width,
            .height = frame.height,
            .background = vector(frame.background),
            .time = frame.time,
            .vsync = frame.vsync,
        });

        self.instances = instances[0..@min(instances.len, max_instances)];
    }

    pub fn end(self: *Canvas) Error!void {
        std.debug.assert(self.depth == 0);
        defer self.texts.endFrame();

        const backend = &self.backend;
        if (self.texts.masks.takeUpdate()) |update|
            try backend.updateAtlas(update);

        if (self.texts.colors.takeUpdate()) |update|
            try backend.updateAtlas(update);

        if (!try backend.start(self.instance_count)) return;
        errdefer backend.abandon();

        var replay: Replay = .{};
        for (self.commands[0..self.command_count]) |command|
            try self.replayCommand(&replay, command);

        const rest = self.instance_count - replay.drawn;
        backend.draw(replay.drawn, rest, replay.bound);
        try backend.finish();
    }

    const Replay = struct {
        drawn: usize = 0,
        bound: u32 = 0,
        hidden: usize = 0,
    };

    fn replayCommand(
        self: *Canvas,
        replay: *Replay,
        command: Command,
    ) Error!void {
        const backend = &self.backend;
        switch (command.kind) {
            .image => {
                const count = command.at - replay.drawn;
                if (replay.hidden == 0)
                    backend.draw(replay.drawn, count, replay.bound);

                replay.drawn = command.at;
                replay.bound = @intCast(command.index);

                return;
            },
            .material => {
                if (replay.hidden > 0) return;

                const count = command.at - replay.drawn;
                backend.draw(replay.drawn, count, replay.bound);
                replay.drawn = command.at;

                const filled = self.passes[command.index];
                const index = @backingInt(filled.material);
                const material = self.materials.items[index];
                const sigma = material.blur * self.scale;

                try backend.material(filled, material.backend, sigma);

                return;
            },
            .layer_begin, .layer_end => {},
        }

        const layer = self.layers[command.index];

        if (replay.hidden > 0) {
            if (command.kind == .layer_begin) {
                replay.hidden += 1;
            } else {
                replay.hidden -= 1;
            }

            if (replay.hidden == 0) replay.drawn = command.at;

            return;
        }
        if (!layer.separate) return;

        backend.draw(replay.drawn, command.at - replay.drawn, replay.bound);
        replay.drawn = command.at;

        const effects = layer.effects[0..layer.effect_count];
        if (command.kind == .layer_end)
            return backend.endLayer(effects, self.shaders.items);

        if (isEmpty(layer.how.region)) {
            replay.hidden = 1;
        } else {
            try backend.beginLayer(layer.how, runsShader(effects));
        }
    }

    pub fn createImage(self: *Canvas, data: ImageData) Error!Image {
        const size = @as(usize, data.width) * data.height * 4;
        std.debug.assert(data.pixels.len == size);

        const allocator = self.allocator;

        // Everything is blended with premultiplied alpha, so the image is
        // brought into that form once, here.
        const pixels = try allocator.alloc(u8, data.pixels.len);
        defer allocator.free(pixels);

        var offset: usize = 0;
        while (offset < pixels.len) : (offset += 4) {
            const alpha: u32 = data.pixels[offset + 3];

            for (0..3) |channel| {
                const value: u32 = data.pixels[offset + channel];
                const multiplied = (value * alpha + 127) / 255;

                pixels[offset + channel] = @intCast(multiplied);
            }

            pixels[offset + 3] = @intCast(alpha);
        }

        const made = try self.backend.createImage(
            data.width,
            data.height,
            pixels,
        );
        const created: ImageRecord = .{
            .backend = made,
            .width = data.width,
            .height = data.height,
        };

        for (self.images.items, 0..) |*slot, index| {
            if (slot.backend != 0) continue;

            slot.* = created;

            return @fromBackingInt(@intCast(index));
        }
        try self.images.append(allocator, created);

        return @fromBackingInt(@intCast(self.images.items.len - 1));
    }

    pub fn createShader(self: *Canvas, source: ShaderSource) Error!Shader {
        const program = try self.backend.createShader(source);
        errdefer self.backend.destroyShader(program);

        for (self.shaders.items, 0..) |*slot, index| {
            if (slot.* != 0) continue;

            slot.* = program;

            return .{ .custom = @fromBackingInt(@intCast(index)) };
        }
        try self.shaders.append(self.allocator, program);

        const index = self.shaders.items.len - 1;

        return .{ .custom = @fromBackingInt(@intCast(index)) };
    }

    // Not while a frame that runs the shader is still open.
    pub fn destroyShader(self: *Canvas, handle: Shader) void {
        const slot = &self.shaders.items[@backingInt(handle.custom)];
        self.backend.destroyShader(slot.*);
        slot.* = 0;
    }

    pub fn createMaterial(
        self: *Canvas,
        source: MaterialSource,
    ) Error!Material {
        const program = try self.backend.createMaterial(source);
        errdefer self.backend.destroyShader(program);

        const created: MaterialRecord = .{
            .backend = program,
            .blur = source.blur,
            .reach = source.reach,
        };

        for (self.materials.items, 0..) |*slot, index| {
            if (slot.backend != 0) continue;

            slot.* = created;

            return @fromBackingInt(@intCast(index));
        }
        try self.materials.append(self.allocator, created);

        return @fromBackingInt(@intCast(self.materials.items.len - 1));
    }

    // Not while a frame that uses the material is still open.
    pub fn destroyMaterial(self: *Canvas, handle: Material) void {
        const slot = &self.materials.items[@backingInt(handle)];
        self.backend.destroyShader(slot.backend);
        slot.* = .{};
    }

    // Not while a frame that draws the image is still open.
    pub fn destroyImage(self: *Canvas, handle: Image) void {
        const slot = &self.images.items[@backingInt(handle)];
        self.backend.destroyImage(slot.backend);
        slot.* = .{};
    }

    pub fn imageSize(self: *Canvas, handle: Image) Extent {
        const slot = self.images.items[@backingInt(handle)];

        return .{
            .width = @floatFromInt(slot.width),
            .height = @floatFromInt(slot.height),
        };
    }

    // Whether something drawn at `box` now would be seen, so that work for
    // what is scrolled away can be left out.
    pub fn shows(self: *const Canvas, box: Bounds) bool {
        const state = self.states[self.depth];
        const left = state.x + box.x * self.scale;
        const top = state.y + box.y * self.scale;

        return !state.hides(
            left,
            top,
            left + box.width * self.scale,
            top + box.height * self.scale,
        );
    }

    pub fn image(self: *Canvas, picture: Picture) void {
        const state = self.states[self.depth];
        const s = self.scale;
        const at_x = state.x + picture.x * s;
        const at_y = state.y + picture.y * s;
        const right = at_x + picture.width * s;
        const bottom = at_y + picture.height * s;
        if (state.hides(at_x, at_y, right, bottom)) return;
        if (!self.hasRoom()) return;

        const slot = self.images.items[@backingInt(picture.image)];
        const empty = picture.width <= 0 or picture.height <= 0;
        if (slot.backend == 0 or empty) return;

        var box: Bounds = .{
            .x = picture.x,
            .y = picture.y,
            .width = picture.width,
            .height = picture.height,
        };
        var uv: [4]f32 = .{ 0, 0, 1, 1 };

        fit(picture, slot, &box, &uv);

        if (!self.bindImage(slot.backend)) return;

        const width = box.width * s;
        const height = box.height * s;

        self.add(.{
            .rect = .{
                state.x + box.x * s,
                state.y + box.y * s,
                width,
                height,
            },
            .fill = .{ 1, 1, 1, picture.opacity },
            .radii = self.radii(picture.corners, width, height),
            .border_color = vector(picture.border.color),
            .clip = state.clip.bounds,
            .clip_radii = state.clip.radii,
            .border_width = picture.border.width * s,
            .uv = uv,
            .kind = Instance.kind_image,
        });
    }

    fn bindImage(self: *Canvas, backend: u32) bool {
        if (self.bound_image == backend) return true;

        if (self.image_changes == max_image_changes) {
            std.log.err(
                "canvas: more than {d} changes of image in one frame",
                .{max_image_changes},
            );

            return false;
        }
        self.image_changes += 1;
        self.bound_image = backend;
        self.record(.image, backend);

        return true;
    }

    pub fn loadFont(
        self: *Canvas,
        path: [:0]const u8,
        options: FontOptions,
    ) Error!Font {
        return self.texts.loadFont(path, options);
    }

    // The canvas keeps the layout only while it is asked for every few frames,
    // so call this each frame rather than holding on to the result.
    pub fn textLayout(
        self: *Canvas,
        string: []const u8,
        style: TextStyle,
    ) ?*TextLayout {
        return self.texts.cached(string, style, self.scale);
    }

    pub fn createTextLayout(
        self: *Canvas,
        string: []const u8,
        style: TextStyle,
    ) Error!*TextLayout {
        return self.texts.create(string, style, self.scale);
    }

    pub fn destroyTextLayout(self: *Canvas, layout: *TextLayout) void {
        self.texts.destroy(layout);
    }

    pub fn text(self: *Canvas, t: Text) void {
        const layout = t.layout;
        self.texts.prepare(layout);

        // Glyphs are drawn for whole pixels, so the layout starts on one.
        const state = self.states[self.depth];
        const left = @round(state.x + t.x * self.scale);
        const top = @round(state.y + t.y * self.scale);
        // A glyph may reach beyond the box of the layout by a little.
        const reach = layout.line_height;
        const hidden = state.hides(
            left - reach,
            top - reach,
            left + layout.width * self.scale + reach,
            top + layout.height * self.scale + reach,
        );
        if (hidden) return;

        const fill = vector(t.color);

        for (layout.glyphs) |glyph| {
            const x = left + glyph.x;
            const y = top + glyph.y;
            const outside = state.hides(
                x,
                y,
                x + glyph.width,
                y + glyph.height,
            );
            if (outside) continue;
            if (!self.hasRoom()) return;

            self.add(.{
                .rect = .{ x, y, glyph.width, glyph.height },
                .fill = fill,
                .radii = .{ 0, 0, 0, 0 },
                .border_color = .{ 0, 0, 0, 0 },
                .clip = state.clip.bounds,
                .clip_radii = state.clip.radii,
                .uv = .{
                    glyph.atlas_x,
                    glyph.atlas_y,
                    glyph.atlas_x + glyph.width,
                    glyph.atlas_y + glyph.height,
                },
                .kind = glyph.kind,
            });
        }
    }

    pub fn rect(self: *Canvas, r: Rect) void {
        const state = self.states[self.depth];
        const s = self.scale;
        const width = r.width * s;
        const height = r.height * s;
        const left = state.x + r.x * s;
        const top = state.y + r.y * s;
        if (state.hides(left, top, left + width, top + height)) return;

        const corner_radii = self.radii(r.corners, width, height);
        // A material fills the shape from what is drawn so far, and the
        // border, if any, is drawn over it as a shape with nothing inside.
        var fill = vector(r.color);

        if (r.material) |material| {
            const box = .{ left, top, left + width, top + height };
            self.fillWithMaterial(material, box, corner_radii, state);

            if (r.border.width <= 0) return;

            fill = .{ 0, 0, 0, 0 };
        }
        if (!self.hasRoom()) return;

        self.add(.{
            .rect = .{ left, top, width, height },
            .fill = fill,
            .radii = corner_radii,
            .border_color = vector(r.border.color),
            .clip = state.clip.bounds,
            .clip_radii = state.clip.radii,
            .border_width = r.border.width * s,
        });
    }

    pub fn circle(self: *Canvas, c: Circle) void {
        self.rect(.{
            .x = c.x - c.radius,
            .y = c.y - c.radius,
            .width = c.radius * 2,
            .height = c.radius * 2,
            .color = c.color,
            .material = c.material,
            .corners = .all(c.radius),
            .border = c.border,
        });
    }

    fn radii(
        self: *const Canvas,
        corners: Corners,
        width: f32,
        height: f32,
    ) [4]f32 {
        const s = self.scale;
        const limit = @min(width, height) / 2;

        return .{
            @min(corners.top_left * s, limit),
            @min(corners.top_right * s, limit),
            @min(corners.bottom_right * s, limit),
            @min(corners.bottom_left * s, limit),
        };
    }

    fn fillWithMaterial(
        self: *Canvas,
        fill: MaterialFill,
        box: [4]f32,
        corner_radii: [4]f32,
        state: State,
    ) void {
        if (self.pass_count == max_passes) {
            std.log.err(
                "canvas: more than {d} shapes filled with a material " ++
                    "in one frame",
                .{max_passes},
            );

            return;
        }
        const material = self.materials.items[@backingInt(fill.material)];
        std.debug.assert(material.backend != 0);

        var params: [max_shader_params][4]f32 = @splat(.{ 0, 0, 0, 0 });
        const count = @min(fill.params.len, params.len);

        @memcpy(params[0..count], fill.params[0..count]);

        // The backdrop reaches past the shape as far as the material reads
        // and the blur spreads, but not past the frame, on whole pixels.
        const reach = (material.reach + material.blur * 3) * self.scale + 1;
        const frame = self.states[0].clip.bounds;

        self.passes[self.pass_count] = .{
            .material = fill.material,
            .params = params,
            .rect = box,
            .radii = corner_radii,
            .clip = state.clip.bounds,
            .clip_radii = state.clip.radii,
            .region = .{
                @max(frame[0], @floor(box[0] - reach)),
                @max(frame[1], @floor(box[1] - reach)),
                @min(frame[2], @ceil(box[2] + reach)),
                @min(frame[3], @ceil(box[3] + reach)),
            },
            .scale = self.scale,
        };
        self.record(.material, self.pass_count);
        self.pass_count += 1;
        self.cover(box);
    }

    fn hasRoom(self: *Canvas) bool {
        if (self.instance_count < self.instances.len) return true;

        const count = self.instance_count;
        if (count < max_instances) {
            if (self.backend.growInstances(count)) |instances| {
                const limit = @min(instances.len, max_instances);
                self.instances = instances[0..limit];

                return true;
            }
        }
        std.log.err("canvas: more than {d} shapes in one frame", .{count});

        return false;
    }

    fn add(self: *Canvas, instance: Instance) void {
        self.instances[self.instance_count] = instance;
        self.instance_count += 1;

        const box = instance.rect;

        self.cover(.{
            box[0],
            box[1],
            box[0] + box[2],
            box[1] + box[3],
        });
    }

    fn cover(self: *Canvas, box: [4]f32) void {
        const bounds = &self.states[self.depth].bounds;

        // One pixel around the box holds its antialiased edge.
        bounds.* = unite(bounds.*, .{
            box[0] - 1,
            box[1] - 1,
            box[2] + 1,
            box[3] + 1,
        });
    }

    pub fn push(self: *Canvas, layer: Layer) void {
        std.debug.assert(self.depth + 1 < max_depth);
        std.debug.assert(self.layer_count < max_layers);

        const parent = self.states[self.depth];
        const frame = self.states[0].clip;
        const s = self.scale;
        const x = parent.x + layer.x * s;
        const y = parent.y + layer.y * s;

        var own = frame;

        if (layer.clip) |clip| {
            const left = x + clip.x * s;
            const top = y + clip.y * s;
            const width = clip.width * s;
            const height = clip.height * s;

            own = .{
                .bounds = .{
                    left,
                    top,
                    left + width,
                    top + height,
                },
                .radii = self.radii(layer.corners, width, height),
            };
        }

        const separate = layer.opacity < 1 or
            layer.scale != 1 or
            layer.rotation != 0;
        const record_index = self.layer_count;

        self.layers[record_index] = .{
            .separate = separate,
            .how = .{
                .region = nowhere,
                .clip = own.bounds,
                .clip_radii = own.radii,
                .outer_clip = parent.clip.bounds,
                .outer_clip_radii = parent.clip.radii,
                .opacity = layer.opacity,
                .scale = layer.scale,
                .rotation = layer.rotation,
                .origin = .{
                    x + layer.origin.x * s,
                    y + layer.origin.y * s,
                },
            },
        };
        self.layer_count += 1;
        self.record(.layer_begin, record_index);

        self.depth += 1;
        self.states[self.depth] = .{
            .x = x,
            .y = y,
            // A separate layer is clipped when it is laid over the rest, so
            // nothing inside it has to be.
            .clip = if (separate) frame else parent.clip.intersect(own),
            .layer = record_index,
            .cull = parent.cull and !separate,
        };
    }

    pub fn pop(self: *Canvas) void {
        std.debug.assert(self.depth > 0);

        const state = self.states[self.depth];
        const layer = &self.layers[state.layer];

        self.record(.layer_end, state.layer);
        self.depth -= 1;

        const parent = &self.states[self.depth];
        if (!layer.separate) {
            parent.bounds = unite(parent.bounds, state.bounds);

            return;
        }

        const how = &layer.how;
        how.region = self.regionOf(layer.*, state.bounds);

        if (isEmpty(how.region)) return;

        const shown = how.bounds(overlap(how.region, how.clip));
        parent.bounds = unite(parent.bounds, overlap(shown, how.outer_clip));
    }

    fn regionOf(
        self: *Canvas,
        layer: LayerRecord,
        bounds: [4]f32,
    ) [4]f32 {
        const frame = self.states[0].clip.bounds;
        const effects = layer.effects[0..layer.effect_count];
        // A shader can put a color anywhere.
        if (runsShader(effects)) return frame;
        if (isEmpty(bounds)) return nowhere;

        var spread: f32 = 0;
        var grid: f32 = 1;

        for (effects) |pass| {
            const sigma = pass.blur.sigma;
            spread += sigma * 3;

            const gathered: f32 = @floatFromInt(blur_plan.grid(sigma));
            grid = @max(grid, gathered);
        }

        // A blur gathers a grid of pixels into one, so the region starts on the
        // grid. Otherwise the blur flickers as the region moves.
        return overlap(frame, .{
            @floor((bounds[0] - spread) / grid) * grid,
            @floor((bounds[1] - spread) / grid) * grid,
            @ceil((bounds[2] + spread) / grid) * grid,
            @ceil((bounds[3] + spread) / grid) * grid,
        });
    }

    // Before drawing into the layer of the innermost `push`.
    pub fn effect(self: *Canvas, added: Effect) void {
        std.debug.assert(self.depth > 0);

        const state = &self.states[self.depth];
        const layer = &self.layers[state.layer];
        std.debug.assert(layer.effect_count < max_effects);
        layer.effects[layer.effect_count] = switch (added.shader) {
            .blur => |options| .{
                .blur = .{ .sigma = options.sigma * self.scale },
            },
            .custom => |handle| shader: {
                std.debug.assert(self.shaders.items[@backingInt(handle)] != 0);

                var params: [max_shader_params][4]f32 = @splat(.{
                    0,
                    0,
                    0,
                    0,
                });
                const count = @min(added.params.len, params.len);

                @memcpy(params[0..count], added.params[0..count]);

                break :shader .{
                    .shader = .{
                        .shader = handle,
                        .params = params,
                    },
                };
            },
        };
        layer.effect_count += 1;

        layer.separate = true;
        state.clip = self.states[0].clip;
        state.cull = false;
    }

    fn record(self: *Canvas, kind: Command.Kind, index: usize) void {
        self.commands[self.command_count] = .{
            .kind = kind,
            .index = index,
            .at = self.instance_count,
        };
        self.command_count += 1;
    }
};

fn fit(picture: Picture, slot: ImageRecord, box: *Bounds, uv: *[4]f32) void {
    const image_width: f32 = @floatFromInt(slot.width);
    const image_height: f32 = @floatFromInt(slot.height);
    const image_ratio = image_width / image_height;
    const box_ratio = picture.width / picture.height;

    switch (picture.fit) {
        .fill => {},
        .contain => if (image_ratio > box_ratio) {
            box.height = picture.width / image_ratio;
            box.y += (picture.height - box.height) / 2;
        } else {
            box.width = picture.height * image_ratio;
            box.x += (picture.width - box.width) / 2;
        },
        .cover => if (image_ratio > box_ratio) {
            const shown = box_ratio / image_ratio;
            uv[0] = (1 - shown) / 2;
            uv[2] = 1 - uv[0];
        } else {
            const shown = image_ratio / box_ratio;
            uv[1] = (1 - shown) / 2;
            uv[3] = 1 - uv[1];
        },
    }
}

fn unite(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @min(a[0], b[0]),
        @min(a[1], b[1]),
        @max(a[2], b[2]),
        @max(a[3], b[3]),
    };
}

fn overlap(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @max(a[0], b[0]),
        @max(a[1], b[1]),
        @min(a[2], b[2]),
        @min(a[3], b[3]),
    };
}

fn isEmpty(bounds: [4]f32) bool {
    return bounds[2] <= bounds[0] or bounds[3] <= bounds[1];
}

fn runsShader(effects: []const Pass) bool {
    for (effects) |pass|
        if (pass == .shader) return true;

    return false;
}

fn vector(color: Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(color.r)) / 255.0,
        @as(f32, @floatFromInt(color.g)) / 255.0,
        @as(f32, @floatFromInt(color.b)) / 255.0,
        @as(f32, @floatFromInt(color.a)) / 255.0,
    };
}
