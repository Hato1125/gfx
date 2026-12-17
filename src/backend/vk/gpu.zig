const builtin = @import("builtin");
const std = @import("std");
const vk = @import("vulkan");

const Surface = @import("../../surface.zig").Surface;

pub const Error = std.mem.Allocator.Error ||
    vk.BaseWrapper.EnumerateInstanceExtensionPropertiesAllocError ||
    vk.BaseWrapper.CreateInstanceError ||
    vk.InstanceProxy.CreateWaylandSurfaceKHRError ||
    vk.InstanceProxy.CreateWin32SurfaceKHRError ||
    vk.InstanceProxy.EnumeratePhysicalDevicesAllocError ||
    vk.InstanceProxy.EnumerateDeviceExtensionPropertiesAllocError ||
    vk.InstanceProxy.GetPhysicalDeviceSurfaceSupportKHRError ||
    vk.InstanceProxy.CreateDeviceError ||
    vk.DeviceProxy.AllocateMemoryError ||
    error{
        NoMemoryType,
        NoSuitableDevice,
        UnsupportedSurface,
        VulkanLibrary,
        VulkanLoader,
    };

const library_names: []const [:0]const u8 = switch (builtin.os.tag) {
    .windows => &.{"vulkan-1.dll"},
    else => &.{
        "libvulkan.so.1",
        "libvulkan.so",
    },
};

const surface_extensions = [_][*:0]const u8{
    vk.instance_extensions.khr_surface.name,
    switch (builtin.os.tag) {
        .windows => vk.instance_extensions.khr_win_32_surface.name,
        else => vk.instance_extensions.khr_wayland_surface.name,
    },
};

const surface_maintenance_extensions = [_][*:0]const u8{
    vk.instance_extensions.khr_get_surface_capabilities_2.name,
    vk.instance_extensions.ext_surface_maintenance_1.name,
};

const required_extensions = [_][:0]const u8{
    vk.device_extensions.khr_swapchain.name,
    vk.device_extensions.khr_push_descriptor.name,
};

const host_copy_extension = vk.device_extensions.ext_host_image_copy.name;
const swapchain_maintenance =
    vk.device_extensions.ext_swapchain_maintenance_1.name;

const max_extensions = required_extensions.len + 2;

// Lives on the heap, because the proxies point at the wrappers inside it.
pub const Gpu = struct {
    allocator: std.mem.Allocator,
    library: std.DynLib,
    instance_wrapper: vk.InstanceWrapper,
    device_wrapper: vk.DeviceWrapper,
    instance: vk.InstanceProxy,
    device: vk.DeviceProxy,
    physical: vk.PhysicalDevice,
    surface: vk.SurfaceKHR,
    queue: vk.Queue,
    family: u32,
    memory: vk.PhysicalDeviceMemoryProperties,
    uniform_alignment: usize,
    host_copy: bool,
    surface_maintenance: bool,
    deferred_swapchain: bool,

    pub fn create(allocator: std.mem.Allocator, surface: Surface) Error!*Gpu {
        const self = try allocator.create(Gpu);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        self.library = try openLibrary();
        errdefer self.library.close();

        const loader = self.library.lookup(
            vk.PfnGetInstanceProcAddr,
            "vkGetInstanceProcAddr",
        ) orelse return error.VulkanLoader;
        const base = vk.BaseWrapper.load(loader);

        try self.createInstance(base, loader);
        errdefer self.instance.destroyInstance(null);

        self.surface = try self.createSurface(surface);
        errdefer self.instance.destroySurfaceKHR(self.surface, null);

        const chosen = try self.choosePhysicalDevice();
        self.physical = chosen.physical;
        self.family = chosen.family;
        self.uniform_alignment = chosen.uniform_alignment;

        try self.createDevice(chosen);
        errdefer self.device.destroyDevice(null);

        self.queue = self.device.getDeviceQueue(self.family, 0);
        self.memory = self.instance.getPhysicalDeviceMemoryProperties(
            self.physical,
        );
        if (self.host_copy) self.host_copy = self.hostCopyIsCheap();

        return self;
    }

    pub fn destroy(self: *Gpu) void {
        self.device.destroyDevice(null);
        self.instance.destroySurfaceKHR(self.surface, null);
        self.instance.destroyInstance(null);
        self.library.close();
        self.allocator.destroy(self);
    }

    pub fn allocate(
        self: *Gpu,
        requirements: vk.MemoryRequirements,
        wanted: vk.MemoryPropertyFlags,
        owner: vk.MemoryDedicatedAllocateInfo,
    ) Error!vk.DeviceMemory {
        const count = self.memory.memory_type_count;
        for (self.memory.memory_types[0..count], 0..) |kind, index| {
            const bit = @as(u32, 1) << @intCast(index);
            const usable = requirements.memory_type_bits & bit != 0;
            if (!usable or !kind.property_flags.contains(wanted)) continue;

            return self.device.allocateMemory(&.{
                .p_next = &owner,
                .allocation_size = requirements.size,
                .memory_type_index = @intCast(index),
            }, null);
        }

        return error.NoMemoryType;
    }

    fn createInstance(
        self: *Gpu,
        base: vk.BaseWrapper,
        loader: vk.PfnGetInstanceProcAddr,
    ) Error!void {
        const available = try base.enumerateInstanceExtensionPropertiesAlloc(
            null,
            self.allocator,
        );
        defer self.allocator.free(available);

        self.surface_maintenance = true;

        for (surface_maintenance_extensions) |name| {
            if (!supports(available, std.mem.span(name)))
                self.surface_maintenance = false;
        }

        const names = surface_extensions ++ surface_maintenance_extensions;
        const count: u32 = if (self.surface_maintenance)
            names.len
        else
            surface_extensions.len;

        const instance = try base.createInstance(&.{
            .p_application_info = &.{
                .application_version = 0,
                .p_engine_name = "gfx",
                .engine_version = 0,
                .api_version = vk.API_VERSION_1_3.toU32(),
            },
            .enabled_extension_count = count,
            .pp_enabled_extension_names = &names,
        }, null);

        self.instance_wrapper = .load(instance, loader);
        self.instance = .init(instance, &self.instance_wrapper);
    }

    fn createSurface(self: *Gpu, surface: Surface) Error!vk.SurfaceKHR {
        return switch (surface) {
            .wayland => |wayland| {
                if (builtin.os.tag == .windows)
                    return error.UnsupportedSurface;

                return self.instance.createWaylandSurfaceKHR(&.{
                    .display = @ptrCast(wayland.display),
                    .surface = @ptrCast(wayland.surface),
                }, null);
            },
            .windows => |windows| {
                if (builtin.os.tag != .windows)
                    return error.UnsupportedSurface;

                return self.instance.createWin32SurfaceKHR(&.{
                    .hinstance = @ptrCast(windows.instance),
                    .hwnd = @ptrCast(windows.hwnd),
                }, null);
            },
        };
    }

    const Chosen = struct {
        physical: vk.PhysicalDevice,
        family: u32,
        uniform_alignment: usize,
        host_copy: bool,
        swapchain_maintenance: bool,
    };

    // The first device that can draw to the surface is the one the system
    // prefers.
    fn choosePhysicalDevice(self: *Gpu) Error!Chosen {
        const devices = try self.instance.enumeratePhysicalDevicesAlloc(
            self.allocator,
        );
        defer self.allocator.free(devices);

        for (devices) |physical|
            if (try self.examine(physical)) |chosen| return chosen;

        return error.NoSuitableDevice;
    }

    fn examine(self: *Gpu, physical: vk.PhysicalDevice) Error!?Chosen {
        const instance = self.instance;
        var found: vk.PhysicalDeviceProperties2 = .{ .properties = undefined };

        instance.getPhysicalDeviceProperties2(physical, &found);

        const properties = found.properties;
        if (properties.api_version < vk.API_VERSION_1_3.toU32()) return null;

        const extensions = try instance.enumerateDeviceExtensionPropertiesAlloc(
            physical,
            null,
            self.allocator,
        );
        defer self.allocator.free(extensions);

        for (required_extensions) |name|
            if (!supports(extensions, name)) return null;

        var host_copy: vk.PhysicalDeviceHostImageCopyFeatures = .{};
        var swapchain: vk.PhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{
            .p_next = &host_copy,
        };
        var core: vk.PhysicalDeviceVulkan13Features = .{
            .p_next = &swapchain,
        };
        var features: vk.PhysicalDeviceFeatures2 = .{
            .p_next = &core,
            .features = .{},
        };

        instance.getPhysicalDeviceFeatures2(physical, &features);

        const draws = core.dynamic_rendering == .true and
            core.synchronization_2 == .true;
        if (!draws) return null;

        const family = try self.chooseFamily(physical) orelse return null;
        const alignment = properties.limits.min_uniform_buffer_offset_alignment;
        const copies = host_copy.host_image_copy == .true;
        const maintains = swapchain.swapchain_maintenance_1 == .true;

        return .{
            .physical = physical,
            .family = family,
            .uniform_alignment = @intCast(alignment),
            .host_copy = copies and supports(extensions, host_copy_extension),
            .swapchain_maintenance = maintains and
                supports(extensions, swapchain_maintenance),
        };
    }

    fn chooseFamily(self: *Gpu, physical: vk.PhysicalDevice) Error!?u32 {
        const instance = self.instance;
        const families = try instance
            .getPhysicalDeviceQueueFamilyPropertiesAlloc(
            physical,
            self.allocator,
        );
        defer self.allocator.free(families);

        for (families, 0..) |family, index| {
            if (!family.queue_flags.graphics) continue;

            const presents = try instance.getPhysicalDeviceSurfaceSupportKHR(
                physical,
                @intCast(index),
                self.surface,
            );
            if (presents == .true) return @intCast(index);
        }

        return null;
    }

    fn createDevice(self: *Gpu, chosen: Chosen) Error!void {
        self.host_copy = chosen.host_copy;
        self.deferred_swapchain = chosen.swapchain_maintenance and
            self.surface_maintenance;

        var names: [max_extensions][*:0]const u8 = undefined;
        var count: usize = 0;

        for (required_extensions) |name| {
            names[count] = name;
            count += 1;
        }

        var core: vk.PhysicalDeviceVulkan13Features = .{
            .dynamic_rendering = .true,
            .synchronization_2 = .true,
        };
        var host_copy: vk.PhysicalDeviceHostImageCopyFeatures = .{
            .host_image_copy = .true,
        };
        var maintenance: vk.PhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{
            .swapchain_maintenance_1 = .true,
        };

        if (self.host_copy) {
            names[count] = host_copy_extension;
            count += 1;
            host_copy.p_next = core.p_next;
            core.p_next = &host_copy;
        }

        if (self.deferred_swapchain) {
            names[count] = swapchain_maintenance;
            count += 1;
            maintenance.p_next = core.p_next;
            core.p_next = &maintenance;
        }

        const device = try self.instance.createDevice(self.physical, &.{
            .p_next = &core,
            .queue_create_info_count = 1,
            .p_queue_create_infos = &.{.{
                .queue_family_index = self.family,
                .queue_count = 1,
                .p_queue_priorities = &.{1},
            }},
            .enabled_extension_count = @intCast(count),
            .pp_enabled_extension_names = &names,
        }, null);

        self.device_wrapper = .load(
            device,
            self.instance_wrapper.dispatch.vkGetDeviceProcAddr.?,
        );
        self.device = .init(device, &self.device_wrapper);
    }

    fn hostCopyIsCheap(self: *Gpu) bool {
        var layouts: [64]vk.ImageLayout = undefined;
        var copy: vk.PhysicalDeviceHostImageCopyProperties = .{
            .copy_dst_layout_count = layouts.len,
            .p_copy_dst_layouts = &layouts,
            .optimal_tiling_layout_uuid = undefined,
            .identical_memory_type_requirements = .false,
        };
        var properties: vk.PhysicalDeviceProperties2 = .{
            .p_next = &copy,
            .properties = undefined,
        };

        self.instance.getPhysicalDeviceProperties2(self.physical, &properties);

        const drawn_from = std.mem.findScalar(
            vk.ImageLayout,
            layouts[0..copy.copy_dst_layout_count],
            .shader_read_only_optimal,
        );
        if (drawn_from == null) return false;

        const formats = [_]vk.Format{
            .r8_unorm,
            .r8g8b8a8_unorm,
        };
        for (formats) |format| {
            var query: vk.HostImageCopyDevicePerformanceQuery = .{
                .optimal_device_access = .false,
                .identical_memory_layout = .false,
            };
            var found: vk.ImageFormatProperties2 = .{
                .p_next = &query,
                .image_format_properties = undefined,
            };

            self.instance.getPhysicalDeviceImageFormatProperties2(
                self.physical,
                &.{
                    .format = format,
                    .type = .@"2d",
                    .tiling = .optimal,
                    .usage = .{
                        .sampled = true,
                        .host_transfer = true,
                    },
                },
                &found,
            ) catch return false;

            if (query.optimal_device_access == .false) return false;
        }

        return true;
    }
};

fn openLibrary() Error!std.DynLib {
    for (library_names) |name| {
        const library = std.DynLib.open(name) catch continue;

        return library;
    }

    return error.VulkanLibrary;
}

fn supports(
    available: []const vk.ExtensionProperties,
    name: [:0]const u8,
) bool {
    for (available) |extension| {
        const held = std.mem.sliceTo(&extension.extension_name, 0);
        if (std.mem.eql(u8, held, name)) return true;
    }

    return false;
}
