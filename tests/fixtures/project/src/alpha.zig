const beta = @import("beta.zig");

pub fn start() void {
    helper();
    beta.run();
}

fn helper() void {}

// Exported but never called anywhere: a dead export.
pub fn deadExport() void {}

fn testAlpha() void {
    start();
}
