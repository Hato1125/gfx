pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const black: Color = .{};
    pub const white: Color = .{
        .r = 255,
        .g = 255,
        .b = 255,
    };
    pub const transparent: Color = .{ .a = 0 };

    pub fn rgb(hex: u24) Color {
        return .{
            .r = @truncate(hex >> 16),
            .g = @truncate(hex >> 8),
            .b = @truncate(hex),
        };
    }

    pub fn alpha(self: Color, opacity: f32) Color {
        const limited = @min(@max(opacity, 0), 1);

        return .{
            .r = self.r,
            .g = self.g,
            .b = self.b,
            .a = @intFromFloat(@round(limited * 255)),
        };
    }

    // Each color counts by its alpha, so a transparent end only fades the
    // other instead of tinting it.
    pub fn lerp(self: Color, to: Color, t: f32) Color {
        const progress = @min(@max(t, 0), 1);
        const weight_from = @as(f32, @floatFromInt(self.a)) * (1 - progress);
        const weight_to = @as(f32, @floatFromInt(to.a)) * progress;
        const total = weight_from + weight_to;
        if (total == 0) {
            return .{
                .r = to.r,
                .g = to.g,
                .b = to.b,
                .a = 0,
            };
        }

        return .{
            .r = weighted(self.r, to.r, weight_from, weight_to),
            .g = weighted(self.g, to.g, weight_from, weight_to),
            .b = weighted(self.b, to.b, weight_from, weight_to),
            .a = @intFromFloat(@round(total)),
        };
    }

    fn weighted(from: u8, to: u8, weight_from: f32, weight_to: f32) u8 {
        const sum = @as(f32, @floatFromInt(from)) * weight_from +
            @as(f32, @floatFromInt(to)) * weight_to;

        return @intFromFloat(@round(sum / (weight_from + weight_to)));
    }
};
