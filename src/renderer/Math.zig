//! The renderer's copy of the formulas registered with the math protocol,
//! and what they look like at the current font size.
const Math = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const font = @import("../font/main.zig");
const terminal = @import("../terminal/main.zig");
const protocol = terminal.apc.math;

const log = std.log.scoped(.renderer_math);

pub const enabled = font.Math.enabled;

formulas: std.AutoHashMapUnmanaged(u16, Formula) = .empty,
generation: u64 = 0,

const Formula = struct {
    source: []const u8,
    cols: u8,
    rows: u8,
    display: bool,
    generation: u64,
    seen: bool = true,

    /// Null until first drawn. Empty if it can't be drawn.
    quads: ?[]const font.Math.Quad = null,

    fn deinit(self: Formula, alloc: Allocator) void {
        alloc.free(self.source);
        if (self.quads) |v| alloc.free(v);
    }
};

pub fn deinit(self: *Math, alloc: Allocator) void {
    var it = self.formulas.valueIterator();
    while (it.next()) |f| f.deinit(alloc);
    self.formulas.deinit(alloc);
    self.* = undefined;
}

/// Copy what changed. The terminal must be locked.
pub fn sync(
    self: *Math,
    alloc: Allocator,
    registry: *const protocol.Registry,
) Allocator.Error!void {
    if (self.generation == registry.generation) return;

    var values = self.formulas.valueIterator();
    while (values.next()) |f| f.seen = false;

    for (registry.map.keys(), registry.map.values()) |id, new| {
        const gop = try self.formulas.getOrPut(alloc, id);
        if (gop.found_existing) {
            if (gop.value_ptr.generation == new.generation) {
                gop.value_ptr.seen = true;
                continue;
            }
        }
        const source = alloc.dupe(u8, new.source) catch |err| {
            if (!gop.found_existing) self.formulas.removeByPtr(gop.key_ptr);
            return err;
        };
        if (gop.found_existing) gop.value_ptr.deinit(alloc);
        gop.value_ptr.* = .{
            .source = source,
            .cols = new.cols,
            .rows = new.rows,
            .display = new.display,
            .generation = new.generation,
        };
    }

    // Removing invalidates the iterator, so start over after each one. This
    // is rare: formulas are only forgotten when there are very many.
    outer: while (true) {
        var it = self.formulas.iterator();
        while (it.next()) |entry| if (!entry.value_ptr.seen) {
            entry.value_ptr.deinit(alloc);
            self.formulas.removeByPtr(entry.key_ptr);
            continue :outer;
        };
        break;
    }

    self.generation = registry.generation;
}

/// Forget how formulas look, because the font or its settings changed.
pub fn invalidate(self: *Math, alloc: Allocator) void {
    var it = self.formulas.valueIterator();
    while (it.next()) |f| if (f.quads) |v| {
        alloc.free(v);
        f.quads = null;
    };
}

/// The quads of a formula, empty if it's unknown or can't be drawn.
pub fn quads(
    self: *Math,
    alloc: Allocator,
    grid: *font.SharedGrid,
    id: u16,
    thicken: bool,
    thicken_strength: u8,
) []const font.Math.Quad {
    const f = self.formulas.getPtr(id) orelse return &.{};
    if (f.quads) |v| return v;
    f.quads = font.Math.render(grid, alloc, f.source, .{
        .cols = f.cols,
        .rows = f.rows,
        .display = f.display,
        .thicken = thicken,
        .thicken_strength = thicken_strength,
    }) catch |err| err: {
        // Remember the failure so it isn't retried on every frame.
        log.warn("error typesetting math id={} err={}", .{ id, err });
        break :err &.{};
    };
    return f.quads.?;
}

/// The part of a quad that is inside of one tile, or null if none is.
/// Cropping by whole pixels is exact because quads are drawn unscaled.
pub fn crop(
    quad: font.Math.Quad,
    tile: protocol.Tile,
    cell_width: u32,
    cell_height: u32,
) ?struct {
    /// Position relative to the top left of the tile.
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    atlas_x: u32,
    atlas_y: u32,
} {
    const left: i32 = @intCast(@as(u32, tile.col) * cell_width);
    const top: i32 = @intCast(@as(u32, tile.row) * cell_height);
    const x0 = @max(quad.x, left);
    const y0 = @max(quad.y, top);
    const x1 = @min(quad.x + @as(i32, @intCast(quad.width)), left + @as(i32, @intCast(cell_width)));
    const y1 = @min(quad.y + @as(i32, @intCast(quad.height)), top + @as(i32, @intCast(cell_height)));
    if (x0 >= x1 or y0 >= y1) return null;
    return .{
        .x = @intCast(x0 - left),
        .y = @intCast(y0 - top),
        .width = @intCast(x1 - x0),
        .height = @intCast(y1 - y0),
        .atlas_x = quad.atlas_x + if (quad.solid) 0 else @as(u32, @intCast(x0 - quad.x)),
        .atlas_y = quad.atlas_y + if (quad.solid) 0 else @as(u32, @intCast(y0 - quad.y)),
    };
}

test "math sync follows the registry" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var registry: protocol.Registry = .empty;
    defer registry.deinit(alloc);
    var math: Math = .{};
    defer math.deinit(alloc);

    for ([_]u16{ 1, 2, 3 }) |id| _ = try registry.execute(alloc, &.{ .register = .{
        .id = id,
        .cols = 1,
        .rows = 1,
        .display = false,
        .source = "x",
    } });
    try math.sync(alloc, &registry);
    try testing.expectEqual(3, math.formulas.count());

    _ = try registry.execute(alloc, &.{ .clear = 1 });
    _ = try registry.execute(alloc, &.{ .clear = 3 });
    _ = try registry.execute(alloc, &.{ .register = .{
        .id = 2,
        .cols = 1,
        .rows = 1,
        .display = false,
        .source = "y",
    } });
    try math.sync(alloc, &registry);
    try testing.expectEqual(1, math.formulas.count());
    try testing.expectEqualStrings("y", math.formulas.get(2).?.source);
}

test "math crop covers a quad exactly once" {
    const testing = std.testing;
    const quad: font.Math.Quad = .{
        .x = -3,
        .y = 7,
        .width = 40,
        .height = 25,
        .atlas_x = 100,
        .atlas_y = 200,
    };
    var area: u32 = 0;
    for (0..3) |row| for (0..5) |col| {
        const part = crop(quad, .{
            .id = 1,
            .row = @intCast(row),
            .col = @intCast(col),
        }, 10, 20) orelse continue;
        area += part.width * part.height;
        try testing.expect(part.x + part.width <= 10);
        try testing.expect(part.y + part.height <= 20);
        // The same pixel of the quad, whichever tile draws it.
        try testing.expectEqual(
            @as(i32, @intCast(col * 10 + part.x)) - quad.x,
            @as(i32, @intCast(part.atlas_x - quad.atlas_x)),
        );
        try testing.expectEqual(
            @as(i32, @intCast(row * 20 + part.y)) - quad.y,
            @as(i32, @intCast(part.atlas_y - quad.atlas_y)),
        );
    };
    // Everything but the three columns left of the box.
    try testing.expectEqual(37 * 25, area);
}
