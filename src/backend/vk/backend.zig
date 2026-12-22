const std = @import("std");
const vk = @import("vulkan");

const atlas = @import("../../atlas.zig");
const blur = @import("../../blur.zig");
const effect = @import("../../effect.zig");
const max_shader_params = effect.max_shader_params;
const Pass = effect.Pass;
const ShaderSource = effect.ShaderSource;
const frame_zig = @import("frame.zig");
const Slice = frame_zig.Slice;
const Slot = frame_zig.Slot;
const Gpu = @import("gpu.zig").Gpu;
const image_zig = @import("image.zig");
const Image = image_zig.Image;
const Instance = @import("../../instance.zig").Instance;
const layer_zig = @import("../../layer.zig");
const Composite = layer_zig.Composite;
const max_depth = layer_zig.max_depth;
const material_zig = @import("../../material.zig");
const MaterialPass = material_zig.MaterialPass;
const MaterialSource = material_zig.MaterialSource;
const pipelines_zig = @import("pipelines.zig");
const pass_binding = pipelines_zig.pass_binding;
const Pipelines = pipelines_zig.Pipelines;
const rect_binding = pipelines_zig.rect_binding;
const Surface = @import("../../surface.zig").Surface;
const swapchain_zig = @import("swapchain.zig");
const Swapchain = swapchain_zig.Swapchain;
const targets = @import("targets.zig");
const Target = targets.Target;

pub const Error = frame_zig.Error ||
    image_zig.Error ||
    pipelines_zig.Error ||
    swapchain_zig.Error ||
    targets.Error ||
    vk.DeviceProxy.BeginCommandBufferError ||
    vk.DeviceProxy.EndCommandBufferError ||
    vk.DeviceProxy.ResetFencesError ||
    vk.DeviceProxy.QueueSubmit2Error ||
    error{OutOfMemory};

// The uniform blocks, each laid out as the shader that reads it has it.
const FrameBlock = extern struct {
    size: [2]f32,
    padding: [2]f32 = .{ 0, 0 },
};

const BlurBlock = extern struct {
    scale: [2]f32,
    offset: [2]f32,
    low: [2]f32,
    high: [2]f32,
    spread: [2]f32,
    mode: BlurMode,
    padding: u32 = 0,
};

const Filter = struct {
    mode: BlurMode,
    offset: f32 = 0,
    mix: f32 = 1,
};

const BlurMode = enum(u32) {
    copy,
    downsample,
    upsample,
};

const CompositeBlock = extern struct {
    inverse: [4]f32,
    origin: [2]f32,
    size: [2]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    outer_clip: [4]f32,
    outer_clip_radii: [4]f32,
    scale: [2]f32,
    offset: [2]f32,
    low: [2]f32,
    high: [2]f32,
    opacity: f32,
    padding: [3]f32 = .{ 0, 0, 0 },
};

const EffectBlock = extern struct {
    params: [max_shader_params][4]f32,
    size: [2]f32,
    time: f32,
    padding: f32 = 0,
};

const MaterialBlock = extern struct {
    params: [max_shader_params][4]f32,
    region: [4]f32,
    shape: [4]f32,
    radii: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    size: [2]f32,
    time: f32,
    scale: f32,
};

const Area = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    fn around(bounds: [4]f32) Area {
        return .{
            .left = whole(@floor(bounds[0])),
            .top = whole(@floor(bounds[1])),
            .right = whole(@ceil(bounds[2])),
            .bottom = whole(@ceil(bounds[3])),
        };
    }

    fn whole(edge: f32) i32 {
        const limit = 1 << 24;

        return @intFromFloat(std.math.clamp(edge, -limit, limit));
    }

    fn intersect(self: Area, other: Area) Area {
        return .{
            .left = @max(self.left, other.left),
            .top = @max(self.top, other.top),
            .right = @min(self.right, other.right),
            .bottom = @min(self.bottom, other.bottom),
        };
    }

    fn isEmpty(self: Area) bool {
        return self.right <= self.left or self.bottom <= self.top;
    }

    fn width(self: Area) u32 {
        return @intCast(self.right - self.left);
    }

    fn height(self: Area) u32 {
        return @intCast(self.bottom - self.top);
    }

    fn floats(self: Area) [4]f32 {
        return .{
            @floatFromInt(self.left),
            @floatFromInt(self.top),
            @floatFromInt(self.right),
            @floatFromInt(self.bottom),
        };
    }
};

const Sheet = struct {
    image: *Image,
    area: Area,

    fn extent(self: Sheet) vk.Rect2D {
        return rectangle(0, 0, self.area.width(), self.area.height());
    }
};

const Part = struct {
    image: *Image,
    rect: vk.Rect2D,

    fn whole(image: *Image) vk.Rect2D {
        return rectangle(0, 0, image.width, image.height);
    }

    fn covered(self: Part, coverage: Coverage) vk.Rect2D {
        return switch (coverage) {
            .part => self.rect,
            .whole => whole(self.image),
        };
    }
};

// Drawing over the whole image repeats the edge of the part out to the
// border of the image.
const Coverage = enum {
    part,
    whole,
};

const Sizing = enum {
    at_least,
    exact,
};

const Bindings = enum {
    all,
    picture,
};

pub const FrameSettings = struct {
    width: u32,
    height: u32,
    background: [4]f32,
    time: f32,
    vsync: bool,
};

const Open = struct {
    target: *Target,
    sheet: Sheet,
    how: Composite,
};

const Load = enum {
    clear,
    // What was there is not read, and all of it is drawn over.
    discard,
    keep,
};

const Bound = enum {
    nothing,
    other,
    rect,
};

const everywhere: [4]f32 = .{ -1e9, -1e9, 1e9, 1e9 };

pub const Backend = struct {
    gpu: *Gpu,
    swapchain: Swapchain,
    pipelines: Pipelines,
    slots: [2]Slot,
    turn: usize = 0,
    pool: targets.Pool,
    pyramid: targets.Pyramid,

    blank: Image,
    // In the order of `atlas.Kind`.
    atlases: [2]Image = @splat(.{}),
    // By handle minus one. A free slot holds no image.
    images: std.ArrayList(Image) = .empty,
    // By handle minus one. A free slot holds no pipeline.
    shaders: std.ArrayList(vk.Pipeline) = .empty,

    width: u32 = 0,
    height: u32 = 0,
    background: [4]f32 = .{ 0, 0, 0, 0 },
    time: f32 = 0,
    vsync: bool = true,
    frame: u32 = 0,

    recording: bool = false,
    commands: vk.CommandBuffer = undefined,
    screen: *Image = undefined,
    cleared: bool = false,
    frame_block: Slice = undefined,
    rendering: ?*Image = null,
    rendering_area: vk.Rect2D = undefined,
    bound: Bound = .nothing,
    picture: u32 = 0,
    open: usize = 0,
    layers: [max_depth]Open = undefined,

    pub fn init(
        allocator: std.mem.Allocator,
        surface: Surface,
        transparent: bool,
    ) Error!Backend {
        const gpu = try Gpu.create(allocator, surface);
        errdefer gpu.destroy();

        const swapchain: Swapchain = try .init(gpu, transparent);
        var pipelines: Pipelines = try .init(gpu, swapchain.format.format);
        errdefer pipelines.deinit(gpu);

        var slots: [2]Slot = @splat(.{});
        errdefer for (&slots) |*slot| slot.deinit(gpu);
        for (&slots) |*slot| slot.* = try .init(gpu);

        var blank: Image = try .create(gpu, .{
            .width = 1,
            .height = 1,
            .format = .r8g8b8a8_unorm,
            .usage = textureUsage(gpu),
        });
        errdefer blank.destroy(gpu);
        try image_zig.upload(gpu, &blank, &.{.{
            .width = 1,
            .height = 1,
            .row_length = 1,
            .pixels = &[4]u8{ 0, 0, 0, 0 },
        }}, 4);

        return .{
            .gpu = gpu,
            .swapchain = swapchain,
            .pipelines = pipelines,
            .slots = slots,
            .pool = .{ .format = swapchain.format.format },
            .pyramid = .{ .format = swapchain.format.format },
            .blank = blank,
        };
    }

    pub fn deinit(self: *Backend) void {
        const gpu = self.gpu;

        gpu.device.deviceWaitIdle() catch {
            // A lost device is idle as well.
        };

        for (self.shaders.items) |pipeline|
            gpu.device.destroyPipeline(pipeline, null);

        self.shaders.deinit(gpu.allocator);
        for (self.images.items) |*image| image.destroy(gpu);
        self.images.deinit(gpu.allocator);
        for (&self.atlases) |*mirror| mirror.destroy(gpu);
        self.blank.destroy(gpu);
        self.pyramid.deinit(gpu);
        self.pool.deinit(gpu);
        for (&self.slots) |*slot| slot.deinit(gpu);
        self.pipelines.deinit(gpu);
        self.swapchain.deinit(gpu);
        gpu.destroy();
    }

    pub fn beginFrame(self: *Backend, settings: FrameSettings) []Instance {
        const width = settings.width;
        const height = settings.height;

        self.turn = (self.turn + 1) % self.slots.len;

        const slot = self.current();
        slot.begin(self.gpu);

        self.frame +%= 1;

        const resized = width != self.width or height != self.height;
        self.pool.trim(self.gpu, slot, self.frame, resized);
        self.pyramid.trim(self.gpu, slot, self.frame);

        self.width = width;
        self.height = height;
        self.background = settings.background;
        self.time = settings.time;
        self.vsync = settings.vsync;

        return slot.instances();
    }

    pub fn growInstances(self: *Backend, kept: usize) ?[]Instance {
        return self.current().growInstances(self.gpu, kept) catch null;
    }

    pub fn updateAtlas(self: *Backend, update: atlas.Update) Error!void {
        const gpu = self.gpu;
        const mirror = &self.atlases[@backingInt(update.kind)];
        const stride: u32, const format: vk.Format = switch (update.kind) {
            .mask => .{ 1, .r8_unorm },
            .color => .{ 4, .r8g8b8a8_unorm },
        };

        var first = update.first_row;
        var end = update.end_row;
        const resized = mirror.width != update.width or
            mirror.height != update.height;
        if (resized) {
            self.retire(mirror);
            mirror.* = try .create(gpu, .{
                .width = update.width,
                .height = update.height,
                .format = format,
                .usage = textureUsage(gpu),
            });
            first = 0;
            end = update.height;
        } else if (first == 0 and end == update.height) {
            // The frames still being drawn read the glyphs that this
            // replaces.
            try gpu.device.deviceWaitIdle();
        }

        try image_zig.upload(gpu, mirror, &.{.{
            .y = first,
            .width = update.width,
            .height = end - first,
            .row_length = update.width,
            .pixels = update.pixels[first * update.width * stride ..].ptr,
        }}, stride);
    }

    pub fn createImage(
        self: *Backend,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) Error!u32 {
        const gpu = self.gpu;
        const count = image_zig.levelCount(width, height);
        var image: Image = try .create(gpu, .{
            .width = width,
            .height = height,
            .format = .r8g8b8a8_unorm,
            .usage = textureUsage(gpu),
            .levels = count,
        });
        errdefer image.destroy(gpu);

        // Smaller copies, so that an image shown small does not shimmer.
        var total: usize = 0;
        for (1..count) |index|
            total += levelBytes(width, height, @intCast(index));

        const smaller = try gpu.allocator.alloc(u8, total);
        defer gpu.allocator.free(smaller);

        var patches: [32]image_zig.Patch = undefined;
        patches[0] = .{
            .width = width,
            .height = height,
            .row_length = width,
            .pixels = pixels.ptr,
        };

        var source = pixels;
        var used: usize = 0;

        for (1..count) |index| {
            const number: u32 = @intCast(index);
            const level_width = image_zig.levelSize(width, number);
            const level_height = image_zig.levelSize(height, number);
            const bytes = levelBytes(width, height, number);
            const halved = smaller[used..][0..bytes];

            image_zig.halve(
                source,
                image_zig.levelSize(width, number - 1),
                image_zig.levelSize(height, number - 1),
                halved,
            );
            patches[index] = .{
                .level = number,
                .width = level_width,
                .height = level_height,
                .row_length = level_width,
                .pixels = halved.ptr,
            };
            source = halved;
            used += halved.len;
        }

        try image_zig.upload(gpu, &image, patches[0..count], 4);

        for (self.images.items, 0..) |*slot, index| {
            if (slot.handle != .null) continue;

            slot.* = image;

            return @intCast(index + 1);
        }
        try self.images.append(gpu.allocator, image);

        return @intCast(self.images.items.len);
    }

    pub fn destroyImage(self: *Backend, handle: u32) void {
        self.retire(&self.images.items[handle - 1]);
    }

    pub fn createShader(self: *Backend, source: ShaderSource) Error!u32 {
        const pipeline = try self.pipelines.createCustom(
            self.gpu,
            .effect,
            source.spirv,
            source.entry,
        );

        return self.keepShader(pipeline);
    }

    pub fn createMaterial(
        self: *Backend,
        source: MaterialSource,
    ) Error!u32 {
        const pipeline = try self.pipelines.createCustom(
            self.gpu,
            .material,
            source.spirv,
            source.entry,
        );

        return self.keepShader(pipeline);
    }

    pub fn destroyShader(self: *Backend, handle: u32) void {
        const pipeline = &self.shaders.items[handle - 1];
        self.current().retire(self.gpu, .{ .pipeline = pipeline.* });
        pipeline.* = .null;
    }

    pub fn start(self: *Backend, instance_count: usize) Error!bool {
        const gpu = self.gpu;
        const slot = self.current();

        if (self.width == 0 or self.height == 0) return false;

        const swapchain = &self.swapchain;
        if (!swapchain.fits(self.width, self.height, self.vsync))
            if (!try self.resize()) return false;

        const acquired = try swapchain.acquire(gpu, slot.acquired);

        self.screen = acquired orelse again: {
            if (!try self.resize()) return false;

            const retried = try swapchain.acquire(gpu, slot.acquired);

            break :again retried orelse return false;
        };
        self.recording = true;
        errdefer self.abandon();

        self.commands = slot.commands;
        try gpu.device.beginCommandBuffer(self.commands, &.{
            .flags = .{ .one_time_submit = true },
        });
        gpu.device.cmdBindVertexBuffers(
            self.commands,
            0,
            &.{slot.block.buffer},
            &.{0},
        );

        slot.seal(instance_count);
        self.frame_block = try self.uniform(FrameBlock{ .size = self.size() });
        self.cleared = false;
        self.rendering = null;
        self.bound = .nothing;
        self.open = 0;

        return true;
    }

    pub fn finish(self: *Backend) Error!void {
        const gpu = self.gpu;
        const slot = self.current();

        const screen = self.screenSheet();
        self.enter(screen.image, screen.extent(), .keep, &.{});
        self.leave();
        self.screen.use(gpu, self.commands, .present);
        errdefer self.abandon();
        try gpu.device.endCommandBuffer(self.commands);

        if (slot.poisoned) return error.OutOfMemory;

        try gpu.device.resetFences(&.{slot.done});
        gpu.device.queueSubmit2(gpu.queue, &.{.{
            .wait_semaphore_info_count = 1,
            .p_wait_semaphore_infos = &.{.{
                .semaphore = slot.acquired,
                .value = 0,
                .stage_mask = .{ .color_attachment_output = true },
                .device_index = 0,
            }},
            .command_buffer_info_count = 1,
            .p_command_buffer_infos = &.{.{
                .command_buffer = self.commands,
                .device_mask = 0,
            }},
            .signal_semaphore_info_count = 1,
            .p_signal_semaphore_infos = &.{.{
                .semaphore = self.swapchain.semaphore(self.screen),
                .value = 0,
                .device_index = 0,
            }},
        }}, slot.done) catch |err| {
            // Nothing will signal the fence now, and the next frame of
            // the slot waits for it.
            gpu.device.destroyFence(slot.done, null);
            slot.done = gpu.device.createFence(&.{
                .flags = .{ .signaled = true },
            }, null) catch .null;

            return err;
        };

        self.recording = false;
        self.swapchain.present(gpu, self.screen) catch |err| {
            self.swapchain.stale = true;

            return err;
        };
    }

    pub fn abandon(self: *Backend) void {
        const gpu = self.gpu;
        const slot = self.current();

        if (!self.recording) return;

        self.recording = false;

        // The image of the swapchain stays acquired and the semaphore
        // signaled, so both are made anew.
        self.swapchain.stale = true;
        gpu.device.deviceWaitIdle() catch {
            // A lost device is idle as well.
        };
        gpu.device.destroySemaphore(slot.acquired, null);
        slot.acquired = gpu.device.createSemaphore(&.{}, null) catch .null;
        self.rendering = null;
    }

    pub fn draw(self: *Backend, first: usize, count: usize, image: u32) void {
        if (count == 0) return;

        const device = self.gpu.device;
        const sheet = self.innermost();

        self.enter(sheet.image, sheet.extent(), .keep, &.{});

        if (self.bound != .rect) {
            self.bind(self.pipelines.rect);
            self.pushRect(image, .all);
            self.bound = .rect;
        } else if (self.picture != image) {
            self.pushRect(image, .picture);
        }

        self.picture = image;

        if (!self.viewFrame(sheet, sheet.area)) return;

        device.cmdDraw(self.commands, 4, @intCast(count), 0, @intCast(first));
    }

    pub fn beginLayer(
        self: *Backend,
        how: Composite,
        exact: bool,
    ) Error!void {
        std.debug.assert(self.open < max_depth);

        const area = Area.around(how.region);
        const target = try self.acquire(
            area.width(),
            area.height(),
            if (exact) .exact else .at_least,
        );
        const sheet: Sheet = .{
            .image = &target.image,
            .area = area,
        };

        self.layers[self.open] = .{
            .target = target,
            .sheet = sheet,
            .how = how,
        };
        self.open += 1;

        self.enter(sheet.image, sheet.extent(), .clear, &.{});
    }

    pub fn endLayer(
        self: *Backend,
        effects: []const Pass,
        shaders: []const u32,
    ) Error!void {
        self.open -= 1;

        const layer = self.layers[self.open];
        const area = layer.sheet.area;

        // A shader cannot read what it writes, so each one goes from one image
        // to the other.
        var shown = layer.target;
        var other: ?*Target = null;
        defer if (other) |target| target.release();
        defer shown.release();

        for (effects) |pass| switch (pass) {
            .blur => |blurred| {
                const part: Part = .{
                    .image = &shown.image,
                    .rect = layer.sheet.extent(),
                };

                try self.blurPart(part, part, .part, blurred.sigma);
            },
            .shader => |run| {
                const next = other orelse
                    try self.acquire(area.width(), area.height(), .exact);
                const handle = shaders[@backingInt(run.shader)];
                const pipeline = self.shaders.items[handle - 1];

                try self.runShader(shown, next, pipeline, run.params);
                other = shown;
                shown = next;
            },
        };

        const result: Sheet = .{
            .image = &shown.image,
            .area = area,
        };

        try self.composite(result, self.innermost(), layer.how);
    }

    pub fn material(
        self: *Backend,
        pass: MaterialPass,
        handle: u32,
        sigma: f32,
    ) Error!void {
        const area = Area.around(pass.region);
        if (area.isEmpty()) return;

        const backdrop = try self.acquire(
            area.width(),
            area.height(),
            .at_least,
        );
        defer backdrop.release();
        try self.capture(area, backdrop, sigma);

        const block = try self.uniform(MaterialBlock{
            .params = pass.params,
            .region = .{
                pass.region[0],
                pass.region[1],
                @floatFromInt(backdrop.image.width),
                @floatFromInt(backdrop.image.height),
            },
            .shape = .{
                (pass.rect[0] + pass.rect[2]) / 2,
                (pass.rect[1] + pass.rect[3]) / 2,
                (pass.rect[2] - pass.rect[0]) / 2,
                (pass.rect[3] - pass.rect[1]) / 2,
            },
            .radii = pass.radii,
            .clip = pass.clip,
            .clip_radii = pass.clip_radii,
            .size = self.size(),
            .time = self.time,
            .scale = pass.scale,
        });

        const sheet = self.innermost();
        self.enter(sheet.image, sheet.extent(), .keep, &.{&backdrop.image});
        self.bind(self.shaders.items[handle - 1]);

        if (!self.viewFrame(sheet, area)) return;

        self.pushPass(&backdrop.image, block);
        self.gpu.device.cmdDraw(self.commands, 4, 1, 0, 0);
    }

    fn capture(
        self: *Backend,
        area: Area,
        backdrop: *Target,
        sigma: f32,
    ) Error!void {
        const part: Part = .{
            .image = &backdrop.image,
            .rect = rectangle(0, 0, area.width(), area.height()),
        };
        if (self.open == 0)
            return self.blurPart(self.screenPart(area), part, .whole, sigma);

        const plan = blur.plan(sigma, @min(area.width(), area.height()));
        if (plan.passes > 0) {
            const coverage: Coverage = if (plan.mix < 1) .whole else .part;
            try self.gather(self.open, area, part, coverage);

            return self.blurPart(part, part, .whole, sigma);
        }

        const sharp = try self.acquire(area.width(), area.height(), .at_least);
        defer sharp.release();

        const gathered: Part = .{
            .image = &sharp.image,
            .rect = part.rect,
        };

        try self.gather(self.open, area, gathered, .part);

        const whole = Part.whole(part.image);
        try self.filter(gathered, part, whole, .{ .mode = .copy });
    }

    fn gather(
        self: *Backend,
        depth: usize,
        area: Area,
        into: Part,
        coverage: Coverage,
    ) Error!void {
        const drawn = into.covered(coverage);

        if (depth == 0) {
            const screen = self.screenPart(area);

            return self.filter(screen, into, drawn, .{ .mode = .copy });
        }

        // The layer is shown scaled and turned about `origin`, so the part of
        // the parent under it is the area transformed the same way.
        const layer = self.layers[depth - 1];
        const how = layer.how;
        const frame: Area = .{
            .left = 0,
            .top = 0,
            .right = @intCast(self.width),
            .bottom = @intCast(self.height),
        };
        const held = Area.around(how.bounds(area.floats())).intersect(frame);
        if (held.isEmpty()) {
            self.enter(into.image, drawn, .clear, &.{});
        } else if (how.scale == 1 and how.rotation == 0) {
            try self.gather(depth - 1, area, into, coverage);
        } else {
            const under = try self.acquire(
                held.width(),
                held.height(),
                .at_least,
            );
            defer under.release();

            const part: Part = .{
                .image = &under.image,
                .rect = rectangle(0, 0, held.width(), held.height()),
            };

            try self.gather(depth - 1, held, part, .part);
            try self.filter(part, into, drawn, .{ .mode = .copy });
        }

        const destination: Sheet = .{
            .image = into.image,
            .area = area,
        };

        try self.composite(layer.sheet, destination, .{
            .region = everywhere,
            .clip = everywhere,
            .clip_radii = .{ 0, 0, 0, 0 },
            .outer_clip = everywhere,
            .outer_clip_radii = .{ 0, 0, 0, 0 },
            .opacity = 1,
            .scale = 1,
            .rotation = 0,
            .origin = .{ 0, 0 },
        });
    }

    fn runShader(
        self: *Backend,
        source: *Target,
        destination: *Target,
        pipeline: vk.Pipeline,
        params: [max_shader_params][4]f32,
    ) Error!void {
        const block = try self.uniform(EffectBlock{
            .params = params,
            .size = self.size(),
            .time = self.time,
        });

        const whole = Part.whole(&destination.image);
        self.enter(&destination.image, whole, .discard, &.{&source.image});
        self.bind(pipeline);
        self.view(whole, whole);
        self.pushPass(&source.image, block);
        self.gpu.device.cmdDraw(self.commands, 4, 1, 0, 0);
    }

    fn composite(
        self: *Backend,
        source: Sheet,
        destination: Sheet,
        how: Composite,
    ) Error!void {
        const shown = Area.around(how.bounds(source.area.floats()));
        const cut = shown
            .intersect(Area.around(how.outer_clip))
            .intersect(destination.area);
        if (cut.isEmpty()) return;

        const cos = @cos(how.rotation) / how.scale;
        const sin = @sin(how.rotation) / how.scale;
        const width: f32 = @floatFromInt(source.image.width);
        const height: f32 = @floatFromInt(source.image.height);
        const held_width: f32 = @floatFromInt(source.area.width());
        const held_height: f32 = @floatFromInt(source.area.height());
        const left: f32 = @floatFromInt(source.area.left);
        const top: f32 = @floatFromInt(source.area.top);
        const block = try self.uniform(CompositeBlock{
            .inverse = .{
                cos,
                sin,
                -sin,
                cos,
            },
            .origin = how.origin,
            .size = self.size(),
            .clip = how.clip,
            .clip_radii = how.clip_radii,
            .outer_clip = how.outer_clip,
            .outer_clip_radii = how.outer_clip_radii,
            .scale = .{
                1 / width,
                1 / height,
            },
            .offset = .{
                -left / width,
                -top / height,
            },
            .low = .{
                0.5 / width,
                0.5 / height,
            },
            .high = .{
                (held_width - 0.5) / width,
                (held_height - 0.5) / height,
            },
            .opacity = how.opacity,
        });
        const pipeline = try self.pipelines.getComposite(self.gpu);

        const whole = destination.extent();
        self.enter(destination.image, whole, .keep, &.{source.image});
        self.bind(pipeline);

        if (!self.viewFrame(destination, cut)) return;

        self.pushPass(source.image, block);
        self.gpu.device.cmdDraw(self.commands, 4, 1, 0, 0);
    }

    fn blurPart(
        self: *Backend,
        source: Part,
        destination: Part,
        coverage: Coverage,
        sigma: f32,
    ) Error!void {
        const width = source.rect.extent.width;
        const height = source.rect.extent.height;
        const drawn = destination.covered(coverage);
        const in_place = source.image == destination.image;

        const plan = blur.plan(sigma, @min(width, height));
        const sharp_first = plan.passes == 0 or plan.mix < 1;
        if (sharp_first and !in_place)
            try self.filter(source, destination, drawn, .{ .mode = .copy });

        if (plan.passes == 0) return;

        try self.pyramid.reserve(
            self.gpu,
            self.current(),
            self.frame,
            .{
                .width = image_zig.levelSize(width + 1, 1),
                .height = image_zig.levelSize(height + 1, 1),
            },
        );

        const offset = plan.offset;
        var from = source;

        for (0..plan.passes) |index| {
            const half = self.levelPart(index, width, height);

            try self.filter(from, half, half.rect, .{
                .mode = .downsample,
                .offset = offset,
            });
            from = half;
        }

        var index = plan.passes - 1;
        while (index > 0) : (index -= 1) {
            const double = self.levelPart(index - 1, width, height);

            try self.filter(from, double, double.rect, .{
                .mode = .upsample,
                .offset = offset,
            });
            from = double;
        }

        try self.filter(from, destination, drawn, .{
            .mode = .upsample,
            .offset = offset,
            .mix = plan.mix,
        });
    }

    fn levelPart(self: *Backend, index: usize, width: u32, height: u32) Part {
        const number: u32 = @intCast(index + 1);

        return .{
            .image = &self.pyramid.levels[index],
            .rect = rectangle(
                0,
                0,
                image_zig.levelSize(width, number),
                image_zig.levelSize(height, number),
            ),
        };
    }

    fn filter(
        self: *Backend,
        source: Part,
        destination: Part,
        drawn: vk.Rect2D,
        how: Filter,
    ) Error!void {
        const from = floats(source.rect);
        const to = floats(destination.rect);
        const over = floats(drawn);
        const width: f32 = @floatFromInt(source.image.width);
        const height: f32 = @floatFromInt(source.image.height);
        const block = try self.uniform(BlurBlock{
            .scale = .{
                over[2] / to[2] * from[2] / width,
                over[3] / to[3] * from[3] / height,
            },
            .offset = .{
                ((over[0] - to[0]) / to[2] * from[2] + from[0]) / width,
                ((over[1] - to[1]) / to[3] * from[3] + from[1]) / height,
            },
            .low = .{
                (from[0] + 0.5) / width,
                (from[1] + 0.5) / height,
            },
            .high = .{
                (from[0] + from[2] - 0.5) / width,
                (from[1] + from[3] - 0.5) / height,
            },
            .spread = .{
                0.5 * how.offset / width,
                0.5 * how.offset / height,
            },
            .mode = how.mode,
        });
        const pipeline = try self.pipelines.getBlur(self.gpu);

        const load: Load = if (how.mix < 1) .keep else .discard;
        self.enter(destination.image, drawn, load, &.{source.image});
        self.bind(pipeline);

        const constants: [4]f32 = .{ 0, 0, 0, how.mix };
        self.gpu.device.cmdSetBlendConstants(self.commands, &constants);
        self.view(drawn, drawn);
        self.pushPass(source.image, block);
        self.gpu.device.cmdDraw(self.commands, 4, 1, 0, 0);
    }

    fn enter(
        self: *Backend,
        image: *Image,
        area: vk.Rect2D,
        load: Load,
        sources: []const *Image,
    ) void {
        var ready = self.rendering == image and load == .keep and
            std.meta.eql(self.rendering_area, area);

        for (sources) |source| {
            if (source.layout != .sampled) ready = false;
        }

        if (ready) return;

        self.leave();
        for (sources) |source| source.use(self.gpu, self.commands, .sampled);
        image.use(self.gpu, self.commands, .attachment);

        const first = image == self.screen and !self.cleared;
        if (first) self.cleared = true;

        const color: [4]f32 = if (first) self.background else .{ 0, 0, 0, 0 };

        self.rendering_area = area;
        self.gpu.device.cmdBeginRendering(self.commands, &.{
            .render_area = area,
            .layer_count = 1,
            .view_mask = 0,
            .color_attachment_count = 1,
            .p_color_attachments = &.{.{
                .image_view = image.view,
                .image_layout = .color_attachment_optimal,
                .resolve_mode = .{},
                .resolve_image_layout = .undefined,
                .load_op = if (first or load == .clear)
                    .clear
                else if (load == .discard)
                    .dont_care
                else
                    .load,
                .store_op = .store,
                .clear_value = .{ .color = .{ .float_32 = color } },
            }},
        });
        self.rendering = image;
    }

    fn leave(self: *Backend) void {
        if (self.rendering == null) return;

        self.gpu.device.cmdEndRendering(self.commands);
        self.rendering = null;
    }

    fn bind(self: *Backend, pipeline: vk.Pipeline) void {
        self.gpu.device.cmdBindPipeline(self.commands, .graphics, pipeline);
        self.bound = .other;
    }

    fn viewFrame(self: *Backend, sheet: Sheet, cut: Area) bool {
        const shown = cut.intersect(sheet.area);
        if (shown.isEmpty()) return false;

        self.gpu.device.cmdSetViewport(self.commands, 0, &.{.{
            .x = @floatFromInt(-sheet.area.left),
            .y = @floatFromInt(-sheet.area.top),
            .width = @floatFromInt(self.width),
            .height = @floatFromInt(self.height),
            .min_depth = 0,
            .max_depth = 1,
        }});
        self.gpu.device.cmdSetScissor(self.commands, 0, &.{rectangle(
            shown.left - sheet.area.left,
            shown.top - sheet.area.top,
            shown.width(),
            shown.height(),
        )});

        return true;
    }

    fn view(self: *Backend, onto: vk.Rect2D, cut: vk.Rect2D) void {
        const bounds = floats(onto);

        self.gpu.device.cmdSetViewport(self.commands, 0, &.{.{
            .x = bounds[0],
            .y = bounds[1],
            .width = bounds[2],
            .height = bounds[3],
            .min_depth = 0,
            .max_depth = 1,
        }});
        self.gpu.device.cmdSetScissor(self.commands, 0, &.{cut});
    }

    fn pushRect(self: *Backend, image: u32, bindings: Bindings) void {
        const picture = if (image == 0)
            self.blank
        else
            self.images.items[image - 1];
        const views = [_]vk.DescriptorImageInfo{
            read(picture.view),
            read(self.atlasView(.mask)),
            read(self.atlasView(.color)),
            self.sampler(),
        };
        const frame = range(self.frame_block);
        const writes = [_]vk.WriteDescriptorSet{
            write(rect_binding.picture, .sampled_image, &views[0], null),
            write(rect_binding.mask_atlas, .sampled_image, &views[1], null),
            write(rect_binding.color_atlas, .sampled_image, &views[2], null),
            write(rect_binding.sampler, .sampler, &views[3], null),
            write(rect_binding.frame, .uniform_buffer, null, &frame),
        };

        self.gpu.device.cmdPushDescriptorSetKHR(
            self.commands,
            .graphics,
            self.pipelines.rect_layout,
            0,
            writes[0..if (bindings == .all) writes.len else 1],
        );
    }

    fn pushPass(self: *Backend, source: *const Image, params: Slice) void {
        const views = [_]vk.DescriptorImageInfo{
            read(source.view),
            self.sampler(),
        };
        const held = range(params);

        self.gpu.device.cmdPushDescriptorSetKHR(
            self.commands,
            .graphics,
            self.pipelines.pass_layout,
            0,
            &.{
                write(pass_binding.source, .sampled_image, &views[0], null),
                write(pass_binding.sampler, .sampler, &views[1], null),
                write(pass_binding.params, .uniform_buffer, null, &held),
            },
        );
    }

    fn sampler(self: *const Backend) vk.DescriptorImageInfo {
        return .{
            .sampler = self.pipelines.sampler,
            .image_view = .null,
            .image_layout = .undefined,
        };
    }

    fn atlasView(
        self: *const Backend,
        kind: atlas.Kind,
    ) vk.ImageView {
        const mirror = self.atlases[@backingInt(kind)];

        return if (mirror.handle == .null) self.blank.view else mirror.view;
    }

    fn uniform(self: *Backend, value: anytype) Error!Slice {
        const size_of = @sizeOf(@TypeOf(value));
        const slice = try self.current().allocate(self.gpu, size_of);

        @memcpy(slice.bytes, std.mem.asBytes(&value));

        return slice;
    }

    fn acquire(
        self: *Backend,
        width: u32,
        height: u32,
        sizing: Sizing,
    ) Error!*Target {
        return self.pool.acquire(self.gpu, self.current(), self.frame, .{
            .width = width,
            .height = height,
            .frame_width = self.width,
            .frame_height = self.height,
            .exact = sizing == .exact,
        });
    }

    fn retire(self: *Backend, image: *Image) void {
        if (image.handle == .null) return;

        self.current().retire(self.gpu, .{
            .view = image.view,
            .image = image.handle,
            .memory = image.memory,
        });
        image.* = .{};
    }

    fn keepShader(self: *Backend, pipeline: vk.Pipeline) Error!u32 {
        errdefer self.gpu.device.destroyPipeline(pipeline, null);

        for (self.shaders.items, 0..) |*slot, index| {
            if (slot.* != .null) continue;

            slot.* = pipeline;

            return @intCast(index + 1);
        }
        try self.shaders.append(self.gpu.allocator, pipeline);

        return @intCast(self.shaders.items.len);
    }

    fn resize(self: *Backend) Error!bool {
        return self.swapchain.resize(
            self.gpu,
            self.width,
            self.height,
            self.vsync,
        );
    }

    fn current(self: *Backend) *Slot {
        return &self.slots[self.turn];
    }

    fn innermost(self: *Backend) Sheet {
        if (self.open == 0) return self.screenSheet();

        return self.layers[self.open - 1].sheet;
    }

    fn screenSheet(self: *Backend) Sheet {
        return .{
            .image = self.screen,
            .area = .{
                .left = 0,
                .top = 0,
                .right = @intCast(self.screen.width),
                .bottom = @intCast(self.screen.height),
            },
        };
    }

    fn screenPart(self: *Backend, area: Area) Part {
        const screen = self.screenSheet();
        if (!self.cleared)
            self.enter(screen.image, screen.extent(), .keep, &.{});

        return .{
            .image = self.screen,
            .rect = rectangle(area.left, area.top, area.width(), area.height()),
        };
    }

    fn size(self: *const Backend) [2]f32 {
        return .{
            @floatFromInt(self.width),
            @floatFromInt(self.height),
        };
    }
};

fn textureUsage(gpu: *const Gpu) vk.ImageUsageFlags {
    return .{
        .sampled = true,
        .host_transfer = gpu.host_copy,
        .transfer_dst = !gpu.host_copy,
    };
}

fn levelBytes(width: u32, height: u32, number: u32) usize {
    const level_width: usize = image_zig.levelSize(width, number);

    return level_width * image_zig.levelSize(height, number) * 4;
}

fn rectangle(x: i32, y: i32, width: u32, height: u32) vk.Rect2D {
    return .{
        .offset = .{
            .x = x,
            .y = y,
        },
        .extent = .{
            .width = width,
            .height = height,
        },
    };
}

fn floats(rect: vk.Rect2D) [4]f32 {
    return .{
        @floatFromInt(rect.offset.x),
        @floatFromInt(rect.offset.y),
        @floatFromInt(rect.extent.width),
        @floatFromInt(rect.extent.height),
    };
}

fn read(image_view: vk.ImageView) vk.DescriptorImageInfo {
    return .{
        .sampler = .null,
        .image_view = image_view,
        .image_layout = .shader_read_only_optimal,
    };
}

fn range(slice: Slice) vk.DescriptorBufferInfo {
    return .{
        .buffer = slice.buffer,
        .offset = slice.offset,
        .range = slice.bytes.len,
    };
}

fn write(
    binding: u32,
    kind: vk.DescriptorType,
    image: ?*const vk.DescriptorImageInfo,
    buffer: ?*const vk.DescriptorBufferInfo,
) vk.WriteDescriptorSet {
    return .{
        .dst_set = .null,
        .dst_binding = binding,
        .dst_array_element = 0,
        .descriptor_count = 1,
        .descriptor_type = kind,
        .p_image_info = @ptrCast(image),
        .p_buffer_info = @ptrCast(buffer),
    };
}
