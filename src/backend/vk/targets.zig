const std = @import("std");
const vk = @import("vulkan");

const blur = @import("../../blur.zig");
const frame = @import("frame.zig");
const Slot = frame.Slot;
const Gpu = @import("gpu.zig").Gpu;
const image_zig = @import("image.zig");
const Image = image_zig.Image;

pub const Error = image_zig.Error || error{TooManyLayers};

pub const patience = 120;
const max_pooled = 64;
// Images of about the same size can stand in for each other.
const grain = 64;

const usage: vk.ImageUsageFlags = .{
    .color_attachment = true,
    .sampled = true,
};

pub const Target = struct {
    image: Image = .{},
    used: u32 = 0,
    busy: bool = false,

    pub fn release(self: *Target) void {
        self.busy = false;
    }
};

pub const Pool = struct {
    format: vk.Format,
    targets: [max_pooled]Target = @splat(.{}),

    pub const Request = struct {
        width: u32,
        height: u32,
        frame_width: u32,
        frame_height: u32,
        exact: bool = false,
    };

    pub fn acquire(
        self: *Pool,
        gpu: *Gpu,
        slot: *Slot,
        now: u32,
        request: Request,
    ) Error!*Target {
        const width = if (request.exact)
            request.width
        else
            bucket(request.width, request.frame_width);
        const height = if (request.exact)
            request.height
        else
            bucket(request.height, request.frame_height);
        const area = @as(u64, width) * height;

        var fitting: ?*Target = null;
        var fitting_area: u64 = std.math.maxInt(u64);
        var vacant: ?*Target = null;
        var oldest: ?*Target = null;

        for (&self.targets) |*target| {
            if (target.busy) continue;

            const held = target.image;
            if (held.handle == .null) {
                if (vacant == null) vacant = target;
                continue;
            }

            if (oldest == null or target.used < oldest.?.used) oldest = target;

            const held_area = @as(u64, held.width) * held.height;
            const same = held.width == width and held.height == height;
            const holds = held.width >= width and held.height >= height;
            const fits = if (request.exact)
                same
            else
                holds and held_area <= area * 2;
            if (!fits or held_area >= fitting_area) continue;

            fitting = target;
            fitting_area = held_area;
        }

        const target = fitting orelse made: {
            const target = vacant orelse
                oldest orelse
                return error.TooManyLayers;

            retire(slot, gpu, &target.image);
            target.image = try .create(gpu, .{
                .width = width,
                .height = height,
                .format = self.format,
                .usage = usage,
            });

            break :made target;
        };
        target.busy = true;
        target.used = now;

        return target;
    }

    pub fn trim(
        self: *Pool,
        gpu: *Gpu,
        slot: *Slot,
        now: u32,
        all: bool,
    ) void {
        for (&self.targets) |*target| {
            target.busy = false;

            const stale = now -% target.used > patience;
            if (all or stale) retire(slot, gpu, &target.image);
        }
    }

    // Only once the GPU is idle.
    pub fn deinit(self: *Pool, gpu: *Gpu) void {
        for (&self.targets) |*target| target.image.destroy(gpu);
    }
};

// One image for every blur, each level half the one before. A blur uses
// the top left of as many levels as it has passes.
pub const Pyramid = struct {
    format: vk.Format,
    handle: vk.Image = .null,
    memory: vk.DeviceMemory = .null,
    levels: [blur.max_passes]Image = @splat(.{}),
    used: u32 = 0,
    // The largest size asked for since `since`, so that one large blur
    // does not keep the image large for good.
    peak: [2]u32 = .{ 0, 0 },
    since: u32 = 0,

    pub fn reserve(
        self: *Pyramid,
        gpu: *Gpu,
        slot: *Slot,
        now: u32,
        extent: vk.Extent2D,
    ) Error!void {
        const width = extent.width;
        const height = extent.height;

        self.used = now;
        self.peak = .{
            @max(self.peak[0], width),
            @max(self.peak[1], height),
        };

        const first = self.levels[0];
        const holds = first.width >= width and first.height >= height;
        if (self.handle != .null and holds) return;

        const new_width = rounded(@max(first.width, self.peak[0]));
        const new_height = rounded(@max(first.height, self.peak[1]));

        self.retire(gpu, slot);
        errdefer self.retire(gpu, slot);

        const count = @min(
            blur.max_passes,
            image_zig.levelCount(new_width, new_height),
        );

        self.handle = try gpu.device.createImage(&.{
            .image_type = .@"2d",
            .format = self.format,
            .extent = .{
                .width = new_width,
                .height = new_height,
                .depth = 1,
            },
            .mip_levels = count,
            .array_layers = 1,
            .samples = .{ .@"1" = true },
            .tiling = .optimal,
            .usage = usage,
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null);
        self.memory = try gpu.allocate(
            gpu.device.getImageMemoryRequirements(self.handle),
            .{ .device_local = true },
            .{ .image = self.handle },
        );
        try gpu.device.bindImageMemory(self.handle, self.memory, 0);

        for (self.levels[0..count], 0..) |*level, index| {
            const number: u32 = @intCast(index);

            level.* = .{
                .handle = self.handle,
                .view = try image_zig.createView(
                    gpu,
                    self.handle,
                    self.format,
                    number,
                    1,
                ),
                .width = image_zig.levelSize(new_width, number),
                .height = image_zig.levelSize(new_height, number),
                .level = number,
            };
        }
    }

    pub fn trim(self: *Pyramid, gpu: *Gpu, slot: *Slot, now: u32) void {
        if (now -% self.since <= patience) return;

        const first = self.levels[0];
        const oversized = first.width > rounded(self.peak[0]) or
            first.height > rounded(self.peak[1]);
        if (oversized) self.retire(gpu, slot);
        self.peak = .{ 0, 0 };
        self.since = now;
    }

    // Only once the GPU is idle.
    pub fn deinit(self: *Pyramid, gpu: *Gpu) void {
        for (self.levels) |level| gpu.device.destroyImageView(level.view, null);
        gpu.device.destroyImage(self.handle, null);
        gpu.device.freeMemory(self.memory, null);
    }

    fn retire(self: *Pyramid, gpu: *Gpu, slot: *Slot) void {
        for (self.levels) |level|
            if (level.view != .null) slot.retire(gpu, .{ .view = level.view });

        if (self.handle != .null) {
            slot.retire(gpu, .{
                .image = self.handle,
                .memory = self.memory,
            });
        }

        self.handle = .null;
        self.memory = .null;
        self.levels = @splat(.{});
    }
};

fn retire(slot: *Slot, gpu: *Gpu, image: *Image) void {
    if (image.handle == .null) return;

    slot.retire(gpu, .{
        .view = image.view,
        .image = image.handle,
        .memory = image.memory,
    });
    image.* = .{};
}

fn bucket(side: u32, limit: u32) u32 {
    return @min(rounded(side), @max(limit, side));
}

fn rounded(side: u32) u32 {
    return std.mem.alignForward(u32, side, grain);
}
