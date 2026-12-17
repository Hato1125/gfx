const std = @import("std");
const vk = @import("vulkan");

const gpu_zig = @import("gpu.zig");
const Gpu = gpu_zig.Gpu;
const Instance = @import("../../instance.zig").Instance;

pub const Error = gpu_zig.Error ||
    vk.DeviceProxy.CreateBufferError ||
    vk.DeviceProxy.BindBufferMemoryError ||
    vk.DeviceProxy.MapMemoryError ||
    vk.DeviceProxy.CreateCommandPoolError ||
    vk.DeviceProxy.AllocateCommandBuffersError ||
    vk.DeviceProxy.CreateFenceError ||
    vk.DeviceProxy.CreateSemaphoreError ||
    error{Overflow};

const first_capacity = 64 * 1024;
const least_spill = 16 * 1024;
const patience = 120;

// No longer drawn with, but maybe still in use by a frame that the GPU has
// not finished.
pub const Retired = struct {
    pipeline: vk.Pipeline = .null,
    view: vk.ImageView = .null,
    image: vk.Image = .null,
    buffer: vk.Buffer = .null,
    memory: vk.DeviceMemory = .null,

    pub fn destroy(self: Retired, gpu: *Gpu) void {
        gpu.device.destroyPipeline(self.pipeline, null);
        gpu.device.destroyImageView(self.view, null);
        gpu.device.destroyImage(self.image, null);
        gpu.device.destroyBuffer(self.buffer, null);
        gpu.device.freeMemory(self.memory, null);
    }
};

const Block = struct {
    buffer: vk.Buffer = .null,
    memory: vk.DeviceMemory = .null,
    bytes: []u8 = &.{},

    fn create(gpu: *Gpu, capacity: usize) Error!Block {
        var self: Block = .{};
        errdefer self.retired().destroy(gpu);

        self.buffer = try gpu.device.createBuffer(&.{
            .size = capacity,
            .usage = .{
                .vertex_buffer = true,
                .uniform_buffer = true,
            },
            .sharing_mode = .exclusive,
        }, null);
        self.memory = try gpu.allocate(
            gpu.device.getBufferMemoryRequirements(self.buffer),
            .{
                .host_visible = true,
                .host_coherent = true,
            },
            .{ .buffer = self.buffer },
        );
        try gpu.device.bindBufferMemory(self.buffer, self.memory, 0);

        const whole = vk.WHOLE_SIZE;
        const mapped = try gpu.device.mapMemory(self.memory, 0, whole, .{});

        self.bytes = @as([*]u8, @ptrCast(mapped.?))[0..capacity];

        return self;
    }

    fn retired(self: Block) Retired {
        return .{
            .buffer = self.buffer,
            .memory = self.memory,
        };
    }
};

pub const Slice = struct {
    buffer: vk.Buffer,
    offset: usize,
    bytes: []u8,
};

pub const Slot = struct {
    pool: vk.CommandPool = .null,
    commands: vk.CommandBuffer = undefined,
    done: vk.Fence = .null,
    acquired: vk.Semaphore = .null,

    // Holds the instances of the frame, then its uniform blocks.
    block: Block = .{},
    spill: Block = .{},
    used: usize = 0,
    spilled: usize = 0,
    wanted: usize = 0,
    roomy: u32 = 0,

    retired: std.ArrayList(Retired) = .empty,
    // The frame being recorded can no longer be submitted.
    poisoned: bool = false,

    pub fn init(gpu: *Gpu) Error!Slot {
        var self: Slot = .{};
        errdefer self.deinit(gpu);

        self.pool = try gpu.device.createCommandPool(&.{
            .queue_family_index = gpu.family,
        }, null);
        try gpu.device.allocateCommandBuffers(&.{
            .command_pool = self.pool,
            .level = .primary,
            .command_buffer_count = 1,
        }, @ptrCast(&self.commands));
        self.done = try gpu.device.createFence(&.{
            .flags = .{ .signaled = true },
        }, null);
        self.acquired = try gpu.device.createSemaphore(&.{}, null);
        self.block = try .create(gpu, first_capacity);

        return self;
    }

    // Only once the GPU is idle.
    pub fn deinit(self: *Slot, gpu: *Gpu) void {
        for (self.retired.items) |item| item.destroy(gpu);
        self.retired.deinit(gpu.allocator);
        self.block.retired().destroy(gpu);
        gpu.device.destroySemaphore(self.acquired, null);
        gpu.device.destroyFence(self.done, null);
        gpu.device.destroyCommandPool(self.pool, null);
    }

    pub fn begin(self: *Slot, gpu: *Gpu) void {
        const forever = std.math.maxInt(u64);

        _ = gpu.device.waitForFences(&.{self.done}, .true, forever) catch {
            // A lost device shows again when the frame is submitted.
        };

        for (self.retired.items) |item| item.destroy(gpu);
        self.retired.clearRetainingCapacity();
        gpu.device.resetCommandPool(self.pool, .{}) catch {
            // A lost device shows again when the frame is submitted.
        };

        // Grown at once, and halved only once the frames have been small
        // for a while.
        const capacity = self.block.bytes.len;
        self.roomy = if (self.wanted * 4 <= capacity) self.roomy + 1 else 0;

        if (self.wanted > capacity) {
            self.resize(gpu, self.wanted) catch {
                // The frame then spills its uniform blocks again.
            };
        } else if (self.roomy > patience and capacity > first_capacity) {
            self.resize(gpu, capacity / 2) catch {
                // The larger block serves as well.
            };
            self.roomy = 0;
        }

        self.spill = .{};
        self.used = 0;
        self.spilled = 0;
        self.wanted = 0;
        self.poisoned = false;
    }

    pub fn instances(self: *Slot) []Instance {
        const count = self.block.bytes.len / @sizeOf(Instance);
        const first: [*]Instance = @ptrCast(@alignCast(self.block.bytes.ptr));

        return first[0..count];
    }

    // Before anything of the frame is recorded.
    pub fn growInstances(
        self: *Slot,
        gpu: *Gpu,
        kept: usize,
    ) Error![]Instance {
        const bytes = kept * @sizeOf(Instance);
        const held = self.block;

        self.block = try .create(gpu, held.bytes.len * 2);
        @memcpy(self.block.bytes[0..bytes], held.bytes[0..bytes]);
        held.retired().destroy(gpu);

        return self.instances();
    }

    fn resize(self: *Slot, gpu: *Gpu, least: usize) Error!void {
        const capacity = try std.math.ceilPowerOfTwo(usize, least);
        const larger: Block = try .create(gpu, capacity);

        self.block.retired().destroy(gpu);
        self.block = larger;
    }

    pub fn seal(self: *Slot, count: usize) void {
        self.used = count * @sizeOf(Instance);
        self.wanted = self.used;
    }

    pub fn allocate(self: *Slot, gpu: *Gpu, size: usize) Error!Slice {
        const alignment = @max(gpu.uniform_alignment, 16);
        const padded = std.mem.alignForward(usize, size, alignment);
        const reserved = std.mem.alignForward(usize, self.wanted, alignment);

        self.wanted = reserved + padded;

        const start = std.mem.alignForward(usize, self.used, alignment);
        if (start + padded <= self.block.bytes.len) {
            self.used = start + padded;

            return slice(self.block, start, size);
        }

        if (self.spilled + padded > self.spill.bytes.len) {
            try self.retired.ensureUnusedCapacity(gpu.allocator, 1);
            self.spill = try .create(gpu, @max(padded, least_spill));
            self.spilled = 0;
            self.retired.appendAssumeCapacity(self.spill.retired());
        }

        const at = self.spilled;

        self.spilled += padded;

        return slice(self.spill, at, size);
    }

    pub fn retire(self: *Slot, gpu: *Gpu, item: Retired) void {
        self.retired.append(gpu.allocator, item) catch {
            // With nowhere to remember it, it goes once the GPU is idle,
            // and the frame being recorded, which may use it, is dropped.
            gpu.device.deviceWaitIdle() catch {
                // A lost device is idle as well.
            };
            item.destroy(gpu);
            self.poisoned = true;
        };
    }
};

fn slice(block: Block, offset: usize, size: usize) Slice {
    return .{
        .buffer = block.buffer,
        .offset = offset,
        .bytes = block.bytes[offset..][0..size],
    };
}
