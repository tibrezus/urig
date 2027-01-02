const alpha = @import("alpha.zig");
const shapes = @import("shapes.zig");

pub fn callBoth() void {
    alpha.helper();
    shapes.Point.init(1, 2);
    shapes.useShapes();
}

test "calls" {
    callBoth();
}
