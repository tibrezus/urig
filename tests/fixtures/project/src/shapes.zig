pub const Color = enum { color_red, color_green, color_blue };

pub const Point = struct {
    coord_x: i32,
    coord_y: i32,

    pub fn init(coord_x: i32, coord_y: i32) Point {
        return .{ .coord_x = coord_x, .coord_y = coord_y };
    }

    pub fn move(self: Point, dx: i32, dy: i32) Point {
        return Point.init(self.coord_x + dx, self.coord_y + dy);
    }
};

pub fn useShapes() void {
    const p = Point.init(1, 2);
    const q = p.move(3, 4);
    _ = q;
}

pub fn helper() void {}

pub fn orphan() void {}

test "use shapes" {
    useShapes();
}
