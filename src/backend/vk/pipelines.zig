const std = @import("std");
const vk = @import("vulkan");

const Gpu = @import("gpu.zig").Gpu;
const Instance = @import("../../instance.zig").Instance;

pub const Error = vk.DeviceProxy.CreateSamplerError ||
    vk.DeviceProxy.CreateDescriptorSetLayoutError ||
    vk.DeviceProxy.CreatePipelineLayoutError ||
    vk.DeviceProxy.CreateShaderModuleError ||
    vk.DeviceProxy.CreateGraphicsPipelinesError;

const rect_spirv align(@alignOf(u32)) = @embedFile("rect.spv").*;
const blur_spirv align(@alignOf(u32)) = @embedFile("blur.spv").*;
const composite_spirv align(@alignOf(u32)) = @embedFile("composite.spv").*;
const quad_spirv align(@alignOf(u32)) = @embedFile("quad.spv").*;

pub const rect_binding = struct {
    pub const mask_atlas = 0;
    pub const color_atlas = 1;
    pub const picture = 2;
    pub const sampler = 3;
    pub const frame = 4;
};

// The bindings of the set that every other shader reads, the ones given to
// the canvas among them.
pub const pass_binding = struct {
    pub const source = 0;
    pub const sampler = 1;
    pub const params = 2;
};

pub const Blend = enum {
    // Mixed with what was there by the alpha of the blend constants.
    constant,
    none,
    over,
};

pub const Custom = enum {
    effect,
    material,
};

const Stage = struct {
    code: []const u32,
    entry: [*:0]const u8,
};

pub const Pipelines = struct {
    format: vk.Format,
    sampler: vk.Sampler = .null,
    rect_set: vk.DescriptorSetLayout = .null,
    pass_set: vk.DescriptorSetLayout = .null,
    rect_layout: vk.PipelineLayout = .null,
    pass_layout: vk.PipelineLayout = .null,
    rect: vk.Pipeline = .null,
    blur: vk.Pipeline = .null,
    composite: vk.Pipeline = .null,

    pub fn init(gpu: *Gpu, format: vk.Format) Error!Pipelines {
        var self: Pipelines = .{ .format = format };
        errdefer self.deinit(gpu);

        // One sampler serves everything: images without smaller copies
        // have only the one level to take.
        self.sampler = try gpu.device.createSampler(&.{
            .mag_filter = .linear,
            .min_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .mip_lod_bias = 0,
            .anisotropy_enable = .false,
            .max_anisotropy = 1,
            .compare_enable = .false,
            .compare_op = .never,
            .min_lod = 0,
            .max_lod = vk.LOD_CLAMP_NONE,
            .border_color = .float_transparent_black,
            .unnormalized_coordinates = .false,
        }, null);

        const both: vk.ShaderStageFlags = .{
            .vertex = true,
            .fragment = true,
        };
        const fragment: vk.ShaderStageFlags = .{ .fragment = true };

        self.rect_set = try createSet(gpu, &.{
            binding(rect_binding.mask_atlas, .sampled_image, both),
            binding(rect_binding.color_atlas, .sampled_image, both),
            binding(rect_binding.picture, .sampled_image, fragment),
            binding(rect_binding.sampler, .sampler, fragment),
            binding(rect_binding.frame, .uniform_buffer, .{ .vertex = true }),
        });
        self.pass_set = try createSet(gpu, &.{
            binding(pass_binding.source, .sampled_image, fragment),
            binding(pass_binding.sampler, .sampler, fragment),
            binding(pass_binding.params, .uniform_buffer, both),
        });
        self.rect_layout = try createLayout(gpu, self.rect_set);
        self.pass_layout = try createLayout(gpu, self.pass_set);

        const rect = words(&rect_spirv);

        self.rect = try self.build(gpu, .{
            .vertex = .{
                .code = rect,
                .entry = "vertex",
            },
            .fragment = .{
                .code = rect,
                .entry = "fragment",
            },
            .layout = self.rect_layout,
            .blend = .over,
            .instanced = true,
        });

        return self;
    }

    pub fn deinit(self: *Pipelines, gpu: *Gpu) void {
        gpu.device.destroyPipeline(self.composite, null);
        gpu.device.destroyPipeline(self.blur, null);
        gpu.device.destroyPipeline(self.rect, null);
        gpu.device.destroyPipelineLayout(self.pass_layout, null);
        gpu.device.destroyPipelineLayout(self.rect_layout, null);
        gpu.device.destroyDescriptorSetLayout(self.pass_set, null);
        gpu.device.destroyDescriptorSetLayout(self.rect_set, null);
        gpu.device.destroySampler(self.sampler, null);
    }

    pub fn getBlur(self: *Pipelines, gpu: *Gpu) Error!vk.Pipeline {
        if (self.blur != .null) return self.blur;

        const code = words(&blur_spirv);

        self.blur = try self.build(gpu, .{
            .vertex = .{
                .code = code,
                .entry = "vertex",
            },
            .fragment = .{
                .code = code,
                .entry = "fragment",
            },
            .layout = self.pass_layout,
            .blend = .constant,
        });

        return self.blur;
    }

    pub fn getComposite(self: *Pipelines, gpu: *Gpu) Error!vk.Pipeline {
        if (self.composite != .null) return self.composite;

        const code = words(&composite_spirv);

        self.composite = try self.build(gpu, .{
            .vertex = .{
                .code = code,
                .entry = "vertex",
            },
            .fragment = .{
                .code = code,
                .entry = "fragment",
            },
            .layout = self.pass_layout,
            .blend = .over,
        });

        return self.composite;
    }

    pub fn createCustom(
        self: *Pipelines,
        gpu: *Gpu,
        kind: Custom,
        code: []const u32,
        entry: [:0]const u8,
    ) Error!vk.Pipeline {
        return self.build(gpu, .{
            .vertex = .{
                .code = words(&quad_spirv),
                .entry = @tagName(kind),
            },
            .fragment = .{
                .code = code,
                .entry = entry,
            },
            .layout = self.pass_layout,
            .blend = switch (kind) {
                .effect => .none,
                .material => .over,
            },
        });
    }

    fn createSet(
        gpu: *Gpu,
        bindings: []const vk.DescriptorSetLayoutBinding,
    ) Error!vk.DescriptorSetLayout {
        return gpu.device.createDescriptorSetLayout(&.{
            .flags = .{ .push_descriptor = true },
            .binding_count = @intCast(bindings.len),
            .p_bindings = bindings.ptr,
        }, null);
    }

    const Recipe = struct {
        vertex: Stage,
        fragment: Stage,
        layout: vk.PipelineLayout,
        blend: Blend,
        instanced: bool = false,
    };

    fn build(
        self: *const Pipelines,
        gpu: *Gpu,
        recipe: Recipe,
    ) Error!vk.Pipeline {
        const device = gpu.device;
        const vertex = try createModule(gpu, recipe.vertex.code);
        defer device.destroyShaderModule(vertex, null);

        const shared = recipe.vertex.code.ptr == recipe.fragment.code.ptr;
        const fragment = if (shared)
            vertex
        else
            try createModule(gpu, recipe.fragment.code);
        defer if (!shared) device.destroyShaderModule(fragment, null);

        var vertex_input: vk.PipelineVertexInputStateCreateInfo = .{};

        if (recipe.instanced) {
            vertex_input = .{
                .vertex_binding_description_count = 1,
                .p_vertex_binding_descriptions = &.{.{
                    .binding = 0,
                    .stride = @sizeOf(Instance),
                    .input_rate = .instance,
                }},
                .vertex_attribute_description_count = instance_attributes.len,
                .p_vertex_attribute_descriptions = &instance_attributes,
            };
        }

        const over = recipe.blend == .over;
        const attachment: vk.PipelineColorBlendAttachmentState = .{
            .blend_enable = .fromBool(recipe.blend != .none),
            .src_color_blend_factor = if (over) .one else .constant_alpha,
            .dst_color_blend_factor = if (over)
                .one_minus_src_alpha
            else
                .one_minus_constant_alpha,
            .color_blend_op = .add,
            .src_alpha_blend_factor = if (over) .one else .constant_alpha,
            .dst_alpha_blend_factor = if (over)
                .one_minus_src_alpha
            else
                .one_minus_constant_alpha,
            .alpha_blend_op = .add,
            .color_write_mask = .{
                .r = true,
                .g = true,
                .b = true,
                .a = true,
            },
        };
        const dynamic = [_]vk.DynamicState{
            .viewport,
            .scissor,
            .blend_constants,
        };
        const dynamic_count: u32 = if (recipe.blend == .constant) 3 else 2;

        var pipeline: vk.Pipeline = .null;

        _ = try device.createGraphicsPipelines(.null, &.{.{
            .p_next = &vk.PipelineRenderingCreateInfo{
                .view_mask = 0,
                .color_attachment_count = 1,
                .p_color_attachment_formats = &.{self.format},
                .depth_attachment_format = .undefined,
                .stencil_attachment_format = .undefined,
            },
            .stage_count = 2,
            .p_stages = &.{
                .{
                    .stage = .{ .vertex = true },
                    .module = vertex,
                    .p_name = recipe.vertex.entry,
                },
                .{
                    .stage = .{ .fragment = true },
                    .module = fragment,
                    .p_name = recipe.fragment.entry,
                },
            },
            .p_vertex_input_state = &vertex_input,
            .p_input_assembly_state = &.{
                .topology = .triangle_strip,
                .primitive_restart_enable = .false,
            },
            .p_viewport_state = &.{
                .viewport_count = 1,
                .scissor_count = 1,
            },
            .p_rasterization_state = &.{
                .depth_clamp_enable = .false,
                .rasterizer_discard_enable = .false,
                .polygon_mode = .fill,
                .cull_mode = .{},
                .front_face = .counter_clockwise,
                .depth_bias_enable = .false,
                .depth_bias_constant_factor = 0,
                .depth_bias_clamp = 0,
                .depth_bias_slope_factor = 0,
                .line_width = 1,
            },
            .p_multisample_state = &.{
                .rasterization_samples = .{ .@"1" = true },
                .sample_shading_enable = .false,
                .min_sample_shading = 0,
                .alpha_to_coverage_enable = .false,
                .alpha_to_one_enable = .false,
            },
            .p_color_blend_state = &.{
                .logic_op_enable = .false,
                .logic_op = .copy,
                .attachment_count = 1,
                .p_attachments = &.{attachment},
                .blend_constants = .{ 0, 0, 0, 0 },
            },
            .p_dynamic_state = &.{
                .dynamic_state_count = dynamic_count,
                .p_dynamic_states = &dynamic,
            },
            .layout = recipe.layout,
            .subpass = 0,
            .base_pipeline_index = 0,
        }}, null, @ptrCast(&pipeline));

        return pipeline;
    }
};

const instance_attributes = attributes: {
    const fields = .{
        .{ "rect", 4 },
        .{ "fill", 4 },
        .{ "radii", 4 },
        .{ "border_color", 4 },
        .{ "clip", 4 },
        .{ "border_width", 1 },
        .{ "uv", 4 },
        .{ "kind", 1 },
        .{ "clip_radii", 4 },
    };
    var described: [fields.len]vk.VertexInputAttributeDescription = undefined;

    for (fields, 0..) |field, location| {
        described[location] = .{
            .location = location,
            .binding = 0,
            .format = if (field[1] == 4) .r32g32b32a32_sfloat else .r32_sfloat,
            .offset = @offsetOf(Instance, field[0]),
        };
    }

    break :attributes described;
};

fn binding(
    number: u32,
    kind: vk.DescriptorType,
    stages: vk.ShaderStageFlags,
) vk.DescriptorSetLayoutBinding {
    return .{
        .binding = number,
        .descriptor_type = kind,
        .descriptor_count = 1,
        .stage_flags = stages,
    };
}

fn createLayout(
    gpu: *Gpu,
    set: vk.DescriptorSetLayout,
) Error!vk.PipelineLayout {
    return gpu.device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set},
    }, null);
}

fn createModule(gpu: *Gpu, code: []const u32) Error!vk.ShaderModule {
    return gpu.device.createShaderModule(&.{
        .code_size = code.len * @sizeOf(u32),
        .p_code = code.ptr,
    }, null);
}

fn words(bytes: []align(@alignOf(u32)) const u8) []const u32 {
    return std.mem.bytesAsSlice(u32, bytes);
}
