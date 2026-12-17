pub const Surface = union(enum) {
    wayland: Wayland,
    windows: Windows,

    pub const Wayland = struct {
        display: *anyopaque,
        surface: *anyopaque,
    };

    pub const Windows = struct {
        hwnd: *anyopaque,
        instance: *anyopaque,
    };
};
