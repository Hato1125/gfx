const std = @import("std");

pub const Kind = enum {
    // Premultiplied alpha.
    color,
    mask,
};

pub const Update = struct {
    kind: Kind,
    pixels: []const u8,
    width: u32,
    height: u32,
    first_row: u32,
    end_row: u32,
};

pub const Slot = struct {
    x: u32,
    y: u32,
};

// Shelf packing wastes little here: glyphs of one size are close in height.
pub const Atlas = struct {
    allocator: std.mem.Allocator,
    kind: Kind,
    pixels: []u8,
    width: u32,
    height: u32,
    max_height: u32,

    shelf_x: u32 = gap,
    shelf_y: u32 = gap,
    shelf_height: u32 = 0,

    dirty_first: u32 = std.math.maxInt(u32),
    dirty_end: u32 = 0,

    // Sampling just outside one image never reads its neighbour.
    const gap = 1;

    pub const Options = struct {
        kind: Kind,
        width: u32,
        height: u32,
        max_height: u32,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        options: Options,
    ) std.mem.Allocator.Error!Atlas {
        const size = options.width * options.height * stride(options.kind);
        const pixels = try allocator.alloc(u8, size);

        @memset(pixels, 0);

        return .{
            .allocator = allocator,
            .kind = options.kind,
            .pixels = pixels,
            .width = options.width,
            .height = options.height,
            .max_height = options.max_height,
        };
    }

    pub fn deinit(self: *Atlas) void {
        self.allocator.free(self.pixels);
    }

    pub fn add(
        self: *Atlas,
        source: [*]const u8,
        width: u32,
        rows: u32,
        pitch: usize,
    ) ?Slot {
        if (width + gap * 2 > self.width) return null;

        if (self.shelf_x + width + gap > self.width) {
            self.shelf_y += self.shelf_height + gap;
            self.shelf_x = gap;
            self.shelf_height = 0;
        }

        while (self.shelf_y + rows + gap > self.height)
            if (!self.grow()) return null;

        const bytes = stride(self.kind);
        const slot: Slot = .{
            .x = self.shelf_x,
            .y = self.shelf_y,
        };

        for (0..rows) |row| {
            const from = source[row * pitch ..][0 .. width * bytes];
            const start = ((slot.y + row) * self.width + slot.x) * bytes;

            @memcpy(self.pixels[start..][0 .. width * bytes], from);
        }

        self.shelf_x += width + gap;
        self.shelf_height = @max(self.shelf_height, rows);
        self.dirty_first = @min(self.dirty_first, slot.y);
        self.dirty_end = @max(self.dirty_end, slot.y + rows);

        return slot;
    }

    // Every slot handed out before is void.
    pub fn clear(self: *Atlas) void {
        @memset(self.pixels, 0);
        self.shelf_x = gap;
        self.shelf_y = gap;
        self.shelf_height = 0;
        self.invalidate();
    }

    pub fn invalidate(self: *Atlas) void {
        self.dirty_first = 0;
        self.dirty_end = self.height;
    }

    pub fn takeUpdate(self: *Atlas) ?Update {
        if (self.dirty_end <= self.dirty_first) return null;
        defer {
            self.dirty_first = std.math.maxInt(u32);
            self.dirty_end = 0;
        }

        return .{
            .kind = self.kind,
            .pixels = self.pixels,
            .width = self.width,
            .height = self.height,
            .first_row = self.dirty_first,
            .end_row = self.dirty_end,
        };
    }

    // Only the height grows, so the slots handed out before stay where
    // they are.
    fn grow(self: *Atlas) bool {
        if (self.height >= self.max_height) return false;

        const height = @min(self.height * 2, self.max_height);
        const bytes = self.width * stride(self.kind);
        const pixels = self.allocator.realloc(
            self.pixels,
            height * bytes,
        ) catch return false;

        @memset(pixels[self.height * bytes ..], 0);
        self.pixels = pixels;
        self.height = height;

        return true;
    }
};

pub fn stride(kind: Kind) u32 {
    return switch (kind) {
        .color => 4,
        .mask => 1,
    };
}
