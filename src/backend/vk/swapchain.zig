const std = @import("std");
const vk = @import("vulkan");

const gpu_zig = @import("gpu.zig");
const Gpu = gpu_zig.Gpu;
const image_zig = @import("image.zig");
const Image = image_zig.Image;

pub const Error = gpu_zig.Error ||
    vk.DeviceProxy.CreateImageViewError ||
    vk.InstanceProxy.GetPhysicalDeviceSurfaceFormatsAllocKHRError ||
    vk.InstanceProxy.GetPhysicalDeviceSurfaceCapabilitiesKHRError ||
    vk.InstanceProxy.GetPhysicalDeviceSurfacePresentModesAllocKHRError ||
    vk.InstanceProxy.GetPhysicalDeviceSurfaceCapabilities2KHRError ||
    vk.DeviceProxy.DeviceWaitIdleError ||
    vk.DeviceProxy.CreateSwapchainKHRError ||
    vk.DeviceProxy.GetSwapchainImagesAllocKHRError ||
    vk.DeviceProxy.CreateSemaphoreError ||
    vk.DeviceProxy.AcquireNextImageKHRError ||
    vk.DeviceProxy.QueuePresentKHRError ||
    error{
        SurfaceFormat,
        SurfaceUsage,
    };

pub const Swapchain = struct {
    handle: vk.SwapchainKHR = .null,
    format: vk.SurfaceFormatKHR,
    images: []Image = &.{},
    rendered: []vk.Semaphore = &.{},
    width: u32 = 0,
    height: u32 = 0,
    vsync: bool = true,
    stale: bool = true,
    transparent: bool,

    pub fn init(gpu: *Gpu, transparent: bool) Error!Swapchain {
        const instance = gpu.instance;
        const formats = try instance.getPhysicalDeviceSurfaceFormatsAllocKHR(
            gpu.physical,
            gpu.surface,
            gpu.allocator,
        );
        defer gpu.allocator.free(formats);
        if (formats.len == 0) return error.SurfaceFormat;

        // Colors are blended as they are stored, so not an sRGB format,
        // which would blend them as light.
        const preferred = [_]vk.Format{
            .b8g8r8a8_unorm,
            .r8g8b8a8_unorm,
        };
        for (preferred) |format| {
            for (formats) |offered| {
                const matches = offered.format == format and
                    offered.color_space == .srgb_nonlinear_khr;
                if (matches) {
                    return .{
                        .format = offered,
                        .transparent = transparent,
                    };
                }
            }
        }

        return .{
            .format = formats[0],
            .transparent = transparent,
        };
    }

    pub fn deinit(self: *Swapchain, gpu: *Gpu) void {
        self.release(gpu);
        gpu.device.destroySwapchainKHR(self.handle, null);
        self.handle = .null;
    }

    pub fn fits(
        self: *const Swapchain,
        width: u32,
        height: u32,
        vsync: bool,
    ) bool {
        return !self.stale and
            self.width == width and
            self.height == height and
            self.vsync == vsync;
    }

    pub fn resize(
        self: *Swapchain,
        gpu: *Gpu,
        width: u32,
        height: u32,
        vsync: bool,
    ) Error!bool {
        const device = gpu.device;
        const instance = gpu.instance;
        const found = try instance.getPhysicalDeviceSurfaceCapabilitiesKHR(
            gpu.physical,
            gpu.surface,
        );
        if (!found.supported_usage_flags.sampled) return error.SurfaceUsage;

        // Some window systems take the size from the swapchain and report
        // none of their own.
        const sized = found.current_extent.width != std.math.maxInt(u32);
        const least = found.min_image_extent;
        const most = found.max_image_extent;
        const extent: vk.Extent2D = if (sized) found.current_extent else .{
            .width = std.math.clamp(width, least.width, most.width),
            .height = std.math.clamp(height, least.height, most.height),
        };
        if (extent.width == 0 or extent.height == 0) return false;

        const mode = try presentMode(gpu, vsync);
        const count = try imageCount(gpu, mode, found);

        try device.deviceWaitIdle();
        self.release(gpu);

        const old = self.handle;

        self.handle = try device.createSwapchainKHR(&.{
            .flags = .{
                .deferred_memory_allocation_khr = gpu.deferred_swapchain,
            },
            .surface = gpu.surface,
            .min_image_count = count,
            .image_format = self.format.format,
            .image_color_space = self.format.color_space,
            .image_extent = extent,
            .image_array_layers = 1,
            .image_usage = .{
                .color_attachment = true,
                .sampled = true,
            },
            .image_sharing_mode = .exclusive,
            .pre_transform = found.current_transform,
            .composite_alpha = compositeAlpha(
                found.supported_composite_alpha,
                self.transparent,
            ),
            .present_mode = mode,
            .clipped = .true,
            .old_swapchain = old,
        }, null);
        device.destroySwapchainKHR(old, null);

        const handles = try device.getSwapchainImagesAllocKHR(
            self.handle,
            gpu.allocator,
        );
        defer gpu.allocator.free(handles);
        self.images = try gpu.allocator.alloc(Image, handles.len);

        for (self.images, handles) |*image, handle| {
            image.* = .{
                .handle = handle,
                .width = extent.width,
                .height = extent.height,
            };
        }

        self.rendered = try gpu.allocator.alloc(vk.Semaphore, handles.len);
        @memset(self.rendered, .null);

        for (self.rendered) |*signal|
            signal.* = try device.createSemaphore(&.{}, null);

        self.width = width;
        self.height = height;
        self.vsync = vsync;
        self.stale = false;

        return true;
    }

    pub fn acquire(
        self: *Swapchain,
        gpu: *Gpu,
        signal: vk.Semaphore,
    ) Error!?*Image {
        const acquired = gpu.device.acquireNextImageKHR(
            self.handle,
            std.math.maxInt(u64),
            signal,
            .null,
        ) catch |err| switch (err) {
            error.OutOfDateKHR => {
                self.stale = true;

                return null;
            },
            else => return err,
        };
        if (acquired.result == .suboptimal_khr) self.stale = true;

        // An image that is allocated late has no memory to view before
        // it is first acquired.
        const image = &self.images[acquired.image_index];
        if (image.view == .null) {
            image.view = try image_zig.createView(
                gpu,
                image.handle,
                self.format.format,
                0,
                1,
            );
        }

        image.layout = .undefined;

        return image;
    }

    pub fn semaphore(
        self: *const Swapchain,
        image: *const Image,
    ) vk.Semaphore {
        return self.rendered[self.indexOf(image)];
    }

    pub fn present(
        self: *Swapchain,
        gpu: *Gpu,
        image: *const Image,
    ) Error!void {
        const index: u32 = @intCast(self.indexOf(image));
        const result = gpu.device.queuePresentKHR(gpu.queue, &.{
            .wait_semaphore_count = 1,
            .p_wait_semaphores = &.{self.rendered[index]},
            .swapchain_count = 1,
            .p_swapchains = &.{self.handle},
            .p_image_indices = &.{index},
        }) catch |err| switch (err) {
            error.OutOfDateKHR => .suboptimal_khr,
            else => return err,
        };
        if (result == .suboptimal_khr) self.stale = true;
    }

    fn indexOf(self: *const Swapchain, image: *const Image) usize {
        return image - self.images.ptr;
    }

    fn release(self: *Swapchain, gpu: *Gpu) void {
        for (self.images) |image| gpu.device.destroyImageView(image.view, null);
        for (self.rendered) |held| gpu.device.destroySemaphore(held, null);
        gpu.allocator.free(self.images);
        gpu.allocator.free(self.rendered);
        self.images = &.{};
        self.rendered = &.{};
    }
};

fn presentMode(gpu: *Gpu, vsync: bool) Error!vk.PresentModeKHR {
    if (vsync) return .fifo_khr;

    const instance = gpu.instance;
    const offered = try instance.getPhysicalDeviceSurfacePresentModesAllocKHR(
        gpu.physical,
        gpu.surface,
        gpu.allocator,
    );
    defer gpu.allocator.free(offered);

    const unthrottled = [_]vk.PresentModeKHR{
        .immediate_khr,
        .mailbox_khr,
    };
    for (unthrottled) |mode| {
        const found = std.mem.findScalar(vk.PresentModeKHR, offered, mode);
        if (found != null) return mode;
    }

    return .fifo_khr;
}

// The fewest images that `mode` can do with, which can be fewer than the
// surface asks for when it does not know the mode.
fn imageCount(
    gpu: *Gpu,
    mode: vk.PresentModeKHR,
    capabilities: vk.SurfaceCapabilitiesKHR,
) Error!u32 {
    if (!gpu.surface_maintenance) return capabilities.min_image_count;

    var wanted: vk.SurfacePresentModeKHR = .{ .present_mode = mode };
    var found: vk.SurfaceCapabilities2KHR = .{ .surface_capabilities = undefined };

    try gpu.instance.getPhysicalDeviceSurfaceCapabilities2KHR(gpu.physical, &.{
        .p_next = &wanted,
        .surface = gpu.surface,
    }, &found);

    return found.surface_capabilities.min_image_count;
}

fn compositeAlpha(
    supported: vk.CompositeAlphaFlagsKHR,
    transparent: bool,
) vk.CompositeAlphaFlagsKHR {
    if (transparent and supported.pre_multiplied_khr)
        return .{ .pre_multiplied_khr = true };
    if (supported.opaque_khr) return .{ .opaque_khr = true };
    if (supported.inherit_khr) return .{ .inherit_khr = true };
    if (supported.pre_multiplied_khr) return .{ .pre_multiplied_khr = true };

    return .{ .post_multiplied_khr = true };
}
