pub const Point = struct {
    x: f32,
    y: f32,
};

pub const Extent = struct {
    width: f32,
    height: f32,
};

pub const Bounds = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

pub const Corners = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,

    pub fn all(radius: f32) Corners {
        return .{
            .top_left = radius,
            .top_right = radius,
            .bottom_right = radius,
            .bottom_left = radius,
        };
    }
};
