//! Turns LaTeX into pieces of the font atlas.
//!
//! The Rust library in `native/math` does the layout. This rasterizes the
//! result with the same faces, settings and atlas as the rest of the text,
//! so formulas are drawn by the text shader and look like text next to it.
//!
//! This belongs to a SharedGrid and is protected by its lock.
const Math = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const z2d = @import("z2d");
const build_config = @import("../build_config.zig");
const global = @import("../global.zig");
const font = @import("main.zig");
const Canvas = font.sprite.Canvas;

const log = std.log.scoped(.font_math);

/// Whether this build can typeset math.
pub const enabled = build_config.math;

faces: std.AutoHashMapUnmanaged(FaceKey, font.Face) = .empty,
glyphs: std.AutoHashMapUnmanaged(GlyphKey, font.Glyph) = .empty,
paths: std.AutoHashMapUnmanaged(u64, Mask) = .empty,

/// Font files by index, with the terminator that faces want. Faces refer to
/// this data rather than copying it.
files: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,

/// An opaque region the size of one cell, for rules.
solid: ?font.Atlas.Region = null,

/// A rectangle of the atlas to draw at a pixel position, relative to the top
/// left of the formula's box.
pub const Quad = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    atlas_x: u32,
    atlas_y: u32,
    /// Every pixel is opaque, so any part of the region is as good as any
    /// other and `width` and `height` can be larger than it.
    solid: bool = false,
    color_atlas: bool = false,
    /// Null for the cell's foreground color.
    color: ?[4]u8 = null,
};

pub const Options = struct {
    cols: u32,
    rows: u32,
    display: bool,
    thicken: bool = false,
    thicken_strength: u8 = 255,
};

/// One em is this many cells wide. This is part of the math protocol.
const em_cells = 2;

/// Horizontal glyph positions are rounded to this fraction of a pixel.
const subpixels = 4;

/// The most quads a formula may produce.
const max_quads = 32 * 1024;

const FaceKey = struct { font: u32, size: u32 };

const GlyphKey = struct {
    face: FaceKey,
    codepoint: u32,
    subpixel: u8,
    thicken: bool,
    thicken_strength: u8,
};

/// A rasterized path. The offset is from the whole pixel its origin is in.
const Mask = struct {
    region: font.Atlas.Region,
    x: i32,
    y: i32,
};

/// The interface of `native/math/src/lib.rs`.
const c = struct {
    const Kind = enum(u32) { glyph, line, dashed_line, rect, fill, stroke, _ };

    const Item = extern struct {
        kind: Kind,
        font: u32,
        codepoint: u32,
        rgba: u32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        path_start: u32,
        path_len: u32,
    };

    const Path = extern struct {
        verb: u32,
        p: [6]f32,
    };

    const Layout = extern struct {
        width: f32,
        height: f32,
        depth: f32,
        items: [*]const Item,
        items_len: usize,
        paths: [*]const Path,
        paths_len: usize,
    };

    const font_fallback = std.math.maxInt(u32);

    extern fn ghostty_math_layout(src: [*]const u8, len: usize, display: bool) ?*Layout;
    extern fn ghostty_math_free(layout: *Layout) void;
    extern fn ghostty_math_font(index: u32, len: *usize) ?[*]const u8;
};

pub fn deinit(self: *Math, alloc: Allocator) void {
    var it = self.faces.valueIterator();
    while (it.next()) |face| face.deinit();
    self.faces.deinit(alloc);
    self.glyphs.deinit(alloc);
    self.paths.deinit(alloc);
    var files = self.files.valueIterator();
    while (files.next()) |file| alloc.free(file.*);
    self.files.deinit(alloc);
    self.* = undefined;
}

/// Lay out and rasterize a formula. The caller owns the returned quads,
/// which are in drawing order.
pub fn render(
    grid: *font.SharedGrid,
    alloc: Allocator,
    source: []const u8,
    opts: Options,
) ![]Quad {
    if (comptime !enabled) return error.MathDisabled;

    const layout = c.ghostty_math_layout(
        source.ptr,
        source.len,
        opts.display,
    ) orelse return error.InvalidMath;
    defer c.ghostty_math_free(layout);

    const metrics = grid.metrics;
    const cell_width: f64 = @floatFromInt(metrics.cell_width);
    const cell_height: f64 = @floatFromInt(metrics.cell_height);
    const box_width = cell_width * @as(f64, @floatFromInt(opts.cols));
    const box_height = cell_height * @as(f64, @floatFromInt(opts.rows));

    // Shrink to fit, but never enlarge.
    const natural = cell_width * em_cells;
    const height = @max(layout.height, 0);
    const depth = @max(layout.depth, 0);
    const em = natural * @min(
        1,
        box_width / @max(1, layout.width * natural),
        box_height / @max(1, (height + depth) * natural),
    );

    var self: Renderer = .{
        .grid = grid,
        .alloc = alloc,
        .opts = opts,
        .em = em,
        .left = (box_width - layout.width * em) / 2,
        .top = top: {
            // On one row, share the baseline of the text around it if there
            // is room above and below.
            const below: f64 = @floatFromInt(metrics.cell_baseline);
            const above = cell_height - below;
            if (opts.rows == 1 and height * em <= above and depth * em <= below)
                break :top above - height * em;
            break :top (box_height - (height + depth) * em) / 2;
        },
    };
    errdefer self.quads.deinit(alloc);

    for (layout.items[0..layout.items_len]) |*item| {
        if (self.quads.items.len > max_quads) return error.InvalidMath;
        const color: ?[4]u8 = if (item.rgba == 0) null else .{
            @truncate(item.rgba >> 24),
            @truncate(item.rgba >> 16),
            @truncate(item.rgba >> 8),
            @truncate(item.rgba),
        };
        switch (item.kind) {
            .glyph => try self.glyph(item, color),
            .line, .dashed_line => try self.line(item, color),
            .rect => try self.rect(
                self.px(item.x, .left),
                self.px(item.y, .top),
                item.w * em,
                item.h * em,
                color,
            ),
            .fill, .stroke => try self.path(
                item,
                layout.paths[item.path_start..][0..item.path_len],
                color,
            ),
            _ => {},
        }
    }

    return try self.quads.toOwnedSlice(alloc);
}

const Renderer = struct {
    grid: *font.SharedGrid,
    alloc: Allocator,
    opts: Options,
    /// Pixels per em, and where the formula starts in its box.
    em: f64,
    left: f64,
    top: f64,
    quads: std.ArrayList(Quad) = .empty,

    fn px(self: *const Renderer, v: f32, origin: enum { left, top }) f64 {
        return v * self.em + switch (origin) {
            .left => self.left,
            .top => self.top,
        };
    }

    fn lock(self: *Renderer) void {
        self.grid.lock.lockUncancelable(global.io());
    }

    fn unlock(self: *Renderer) void {
        self.grid.lock.unlock(global.io());
    }

    fn glyph(self: *Renderer, item: *const c.Item, color: ?[4]u8) !void {
        const x = self.px(item.x, .left);
        const baseline: i32 = @intFromFloat(@round(self.px(item.y, .top)));

        // Text KaTeX has no font for uses the terminal's own fonts, which
        // are always at the terminal's own size.
        if (item.font == c.font_fallback) {
            const render_ = try self.grid.renderCodepoint(
                self.alloc,
                item.codepoint,
                .regular,
                null,
                .{
                    .grid_metrics = self.grid.metrics,
                    .thicken = self.opts.thicken,
                    .thicken_strength = self.opts.thicken_strength,
                },
            ) orelse return;
            try self.addGlyph(
                render_.glyph,
                @intFromFloat(@round(x)),
                baseline + @as(i32, @intCast(self.grid.metrics.cell_baseline)),
                render_.presentation == .emoji,
                color,
            );
            return;
        }

        // Split the position into whole pixels and a rounded remainder that
        // is rasterized into the glyph.
        const steps: i64 = @intFromFloat(@round(x * subpixels));
        const whole: i32 = @intCast(@divFloor(steps, subpixels));
        const subpixel: u8 = @intCast(@mod(steps, subpixels));

        // Sizes are in 1/64 pixel, which is what font rasterizers use.
        const size: u32 = @intFromFloat(@round(item.w * self.em * 64));
        if (size == 0) return;
        const key: GlyphKey = .{
            .face = .{ .font = item.font, .size = size },
            .codepoint = item.codepoint,
            .subpixel = subpixel,
            .thicken = self.opts.thicken,
            .thicken_strength = self.opts.thicken_strength,
        };

        self.lock();
        defer self.unlock();
        const cache = &self.grid.math;
        const g = cache.glyphs.get(key) orelse g: {
            const f = try self.face(key.face);
            const index = f.glyphIndex(item.codepoint) orelse return;

            // Faces center glyphs in the cell by half of the difference
            // between these widths, which is a way to place them at a
            // fraction of a pixel. A baseline of zero makes offsets relative
            // to the baseline.
            var metrics = self.grid.metrics;
            metrics.cell_baseline = 0;
            metrics.face_width = @as(f64, @floatFromInt(metrics.cell_width)) -
                2 * @as(f64, @floatFromInt(subpixel)) / subpixels;

            const atlas = &self.grid.atlas_grayscale;
            const render_opts: font.Glyph.RenderOptions = .{
                .grid_metrics = metrics,
                .thicken = self.opts.thicken,
                .thicken_strength = self.opts.thicken_strength,
            };
            const g = f.renderGlyph(self.alloc, atlas, index, render_opts) catch |err| switch (err) {
                error.AtlasFull => retry: {
                    try atlas.grow(self.alloc, atlas.size * 2);
                    break :retry try f.renderGlyph(self.alloc, atlas, index, render_opts);
                },
                else => return err,
            };
            try cache.glyphs.put(self.alloc, key, g);
            break :g g;
        };
        try self.addGlyph(g, whole, baseline, false, color);
    }

    fn addGlyph(
        self: *Renderer,
        g: font.Glyph,
        x: i32,
        baseline: i32,
        color_atlas: bool,
        color: ?[4]u8,
    ) !void {
        if (g.width == 0 or g.height == 0) return;
        try self.quads.append(self.alloc, .{
            .x = x + g.offset_x,
            .y = baseline - g.offset_y,
            .width = g.width,
            .height = g.height,
            .atlas_x = g.atlas_x,
            .atlas_y = g.atlas_y,
            .color_atlas = color_atlas,
            .color = color,
        });
    }

    /// The lock must be held.
    fn face(self: *Renderer, key: FaceKey) !*font.Face {
        const faces = &self.grid.math.faces;
        if (faces.getPtr(key)) |f| return f;

        const files = &self.grid.math.files;
        const data = files.get(key.font) orelse data: {
            var len: usize = 0;
            const ptr = c.ghostty_math_font(key.font, &len) orelse
                return error.InvalidMath;
            const data = try self.alloc.dupeSentinel(u8, ptr[0..len], 0);
            errdefer self.alloc.free(data);
            try files.put(self.alloc, key.font, data);
            break :data data;
        };
        const load = self.grid.resolver.collection.load_options.?;
        // At 72 DPI, points are pixels.
        var f: font.Face = try .init(load.library, data, .{
            .size = .{
                .points = @as(f32, @floatFromInt(key.size)) / 64,
                .xdpi = 72,
                .ydpi = 72,
            },
            .freetype_load_flags = load.freetype_load_flags,
        });
        errdefer f.deinit();
        try faces.put(self.alloc, key, f);
        return faces.getPtr(key).?;
    }

    fn line(self: *Renderer, item: *const c.Item, color: ?[4]u8) !void {
        const x = self.px(item.x, .left);
        const thickness = @max(1, @round(item.h * self.em));
        const y = self.px(item.y, .top) - thickness / 2;
        const width = item.w * self.em;
        if (item.kind == .line) return try self.rect(x, y, width, thickness, color);

        const dash = 4 * thickness;
        var offset: f64 = 0;
        while (offset < width) : (offset += 2 * dash) {
            if (self.quads.items.len > max_quads) return error.InvalidMath;
            try self.rect(x + offset, y, @min(dash, width - offset), thickness, color);
        }
    }

    /// Rules land on whole pixels so they are sharp and equally thick.
    fn rect(
        self: *Renderer,
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        color: ?[4]u8,
    ) !void {
        if (width <= 0 or height <= 0) return;

        const region = region: {
            self.lock();
            defer self.unlock();
            if (self.grid.math.solid) |r| break :region r;

            const w = self.grid.metrics.cell_width;
            const h = self.grid.metrics.cell_height;
            const data = try self.alloc.alloc(u8, @as(usize, w) * h);
            defer self.alloc.free(data);
            @memset(data, 0xFF);

            const atlas = &self.grid.atlas_grayscale;
            const r = atlas.reserve(self.alloc, w, h) catch |err| switch (err) {
                error.AtlasFull => retry: {
                    try atlas.grow(self.alloc, atlas.size * 2);
                    break :retry try atlas.reserve(self.alloc, w, h);
                },
                else => return err,
            };
            atlas.set(r, data);
            self.grid.math.solid = r;
            break :region r;
        };

        const left: i32 = @intFromFloat(@round(x));
        const right: i32 = @intFromFloat(@round(x + width));
        try self.quads.append(self.alloc, .{
            .x = left,
            .y = @intFromFloat(@round(y)),
            .width = @intCast(@max(1, right - left)),
            .height = @max(1, @as(u32, @intFromFloat(@round(height)))),
            .atlas_x = region.x,
            .atlas_y = region.y,
            .solid = true,
            .color = color,
        });
    }

    /// Roots, stretchy delimiters, and arrows.
    fn path(
        self: *Renderer,
        item: *const c.Item,
        cmds: []const c.Path,
        color: ?[4]u8,
    ) !void {
        if (cmds.len == 0) return;
        const x = self.px(item.x, .left);
        const y = self.px(item.y, .top);
        const origin_x: i32 = @intFromFloat(@floor(x));
        const origin_y: i32 = @intFromFloat(@floor(y));

        // The same shape at the same fraction of a pixel is the same mask.
        const fx = @round((x - @floor(x)) * subpixels) / subpixels;
        const fy = @round((y - @floor(y)) * subpixels) / subpixels;
        const key = key: {
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(std.mem.asBytes(&[_]f64{ self.em, fx, fy }));
            hasher.update(std.mem.asBytes(&item.kind));
            hasher.update(std.mem.sliceAsBytes(cmds));
            break :key hasher.final();
        };

        self.lock();
        defer self.unlock();
        const cache = &self.grid.math;
        const mask = cache.paths.get(key) orelse mask: {
            const m = try self.rasterize(item.kind, cmds, fx, fy);
            try cache.paths.put(self.alloc, key, m);
            break :mask m;
        };
        if (mask.region.width == 0 or mask.region.height == 0) return;
        try self.quads.append(self.alloc, .{
            .x = origin_x + mask.x,
            .y = origin_y + mask.y,
            .width = mask.region.width,
            .height = mask.region.height,
            .atlas_x = mask.region.x,
            .atlas_y = mask.region.y,
            .color = color,
        });
    }

    fn rasterize(
        self: *Renderer,
        kind: c.Kind,
        cmds: []const c.Path,
        fx: f64,
        fy: f64,
    ) !Mask {
        const stroke_width = @max(1, 0.05 * self.em);

        // Control points contain their curve, so their bounds do too.
        var min: [2]f64 = @splat(std.math.inf(f64));
        var max: [2]f64 = @splat(-std.math.inf(f64));
        for (cmds) |cmd| {
            const coords: usize = switch (cmd.verb) {
                0, 1 => 2,
                2 => 4,
                3 => 6,
                else => 0,
            };
            for (cmd.p[0..coords], 0..) |v, i| {
                min[i % 2] = @min(min[i % 2], v * self.em);
                max[i % 2] = @max(max[i % 2], v * self.em);
            }
        }
        const empty: Mask = .{
            .region = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
            .x = 0,
            .y = 0,
        };
        if (!(min[0] <= max[0] and min[1] <= max[1])) return empty;

        const pad = stroke_width;
        const left = @floor(min[0] + fx - pad);
        const top = @floor(min[1] + fy - pad);
        const width = @ceil(max[0] + fx + pad) - left;
        const height = @ceil(max[1] + fy + pad) - top;
        // Larger than any box, so not something layout should produce.
        if (width > 16384 or height > 16384 or width * height > 16 << 20)
            return error.InvalidMath;

        var canvas: Canvas = try .init(
            self.alloc,
            @intFromFloat(width),
            @intFromFloat(height),
            0,
            0,
        );
        defer canvas.deinit();

        // Each subpath is filled on its own because they can overlap with
        // opposite windings.
        var start: usize = 0;
        while (start < cmds.len) {
            var end = start + 1;
            while (end < cmds.len and cmds[end].verb != 0) end += 1;
            defer start = end;

            var p: z2d.Path = .empty;
            defer p.deinit(self.alloc);
            const T = struct {
                em: f64,
                dx: f64,
                dy: f64,
                fn x(t: @This(), v: f32) f64 {
                    return v * t.em + t.dx;
                }
                fn y(t: @This(), v: f32) f64 {
                    return v * t.em + t.dy;
                }
            };
            const t: T = .{ .em = self.em, .dx = fx - left, .dy = fy - top };
            var last: [2]f64 = .{ 0, 0 };
            var open = false;
            for (cmds[start..end]) |cmd| {
                const v = cmd.p;
                switch (cmd.verb) {
                    0 => {
                        last = .{ t.x(v[0]), t.y(v[1]) };
                        try p.moveTo(self.alloc, last[0], last[1]);
                        open = false;
                    },
                    1 => {
                        last = .{ t.x(v[0]), t.y(v[1]) };
                        try p.lineTo(self.alloc, last[0], last[1]);
                        open = true;
                    },
                    2 => {
                        // The equivalent cubic.
                        const q: [2]f64 = .{ t.x(v[0]), t.y(v[1]) };
                        const to: [2]f64 = .{ t.x(v[2]), t.y(v[3]) };
                        try p.curveTo(
                            self.alloc,
                            last[0] + (q[0] - last[0]) * 2 / 3,
                            last[1] + (q[1] - last[1]) * 2 / 3,
                            to[0] + (q[0] - to[0]) * 2 / 3,
                            to[1] + (q[1] - to[1]) * 2 / 3,
                            to[0],
                            to[1],
                        );
                        last = to;
                        open = true;
                    },
                    3 => {
                        last = .{ t.x(v[4]), t.y(v[5]) };
                        try p.curveTo(
                            self.alloc,
                            t.x(v[0]),
                            t.y(v[1]),
                            t.x(v[2]),
                            t.y(v[3]),
                            last[0],
                            last[1],
                        );
                        open = true;
                    },
                    4 => if (open) {
                        try p.close(self.alloc);
                        open = false;
                    },
                    else => {},
                }
            }

            if (kind == .fill) {
                // Filling requires a closed path.
                if (open) try p.close(self.alloc);
                try canvas.fillPath(p, .{ .fill_rule = .even_odd }, .on);
            } else {
                try canvas.strokePath(p, .{ .line_width = stroke_width }, .on);
            }
        }

        const atlas = &self.grid.atlas_grayscale;
        const region = canvas.writeAtlas(self.alloc, atlas) catch |err| switch (err) {
            error.AtlasFull => retry: {
                try atlas.grow(self.alloc, atlas.size * 2);
                break :retry try canvas.writeAtlas(self.alloc, atlas);
            },
            else => return err,
        };
        return .{
            .region = region,
            .x = @as(i32, @intFromFloat(left)) + @as(i32, @intCast(canvas.clip_left)),
            .y = @as(i32, @intFromFloat(top)) + @as(i32, @intCast(canvas.clip_top)),
        };
    }
};

const testing = std.testing;

fn testGrid(alloc: Allocator, lib: font.Library) !font.SharedGrid {
    var collection: font.Collection = .init();
    collection.load_options = .{ .library = lib, .size = .{
        .points = 14,
        .xdpi = 144,
        .ydpi = 144,
    } };
    _ = try collection.add(alloc, try .init(
        lib,
        font.embedded.regular,
        .{ .size = collection.load_options.?.size },
    ), .{
        .style = .regular,
        .fallback = false,
        .size_adjustment = .none,
    });
    var resolver: font.CodepointResolver = .{ .collection = collection };
    errdefer resolver.deinit(alloc);
    return try .init(alloc, resolver);
}

/// The formula as one bitmap, drawn from the atlas like the renderer does.
fn testDraw(alloc: Allocator, grid: *const font.SharedGrid, quads: []const Quad, width: u32, height: u32) ![]u8 {
    const out = try alloc.alloc(u8, width * height);
    @memset(out, 0);
    const atlas = &grid.atlas_grayscale;
    for (quads) |q| for (0..q.height) |dy| for (0..q.width) |dx| {
        const x = q.x + @as(i32, @intCast(dx));
        const y = q.y + @as(i32, @intCast(dy));
        if (x < 0 or y < 0 or x >= width or y >= height) continue;
        const ax = q.atlas_x + if (q.solid) 0 else dx;
        const ay = q.atlas_y + if (q.solid) 0 else dy;
        const o = &out[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))];
        o.* = @max(o.*, atlas.data[ay * atlas.size + ax]);
    };
    return out;
}

test "math renders into the atlas" {
    if (comptime !enabled) return error.SkipZigTest;
    const alloc = testing.allocator;
    var lib = try font.Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(alloc, lib);
    defer grid.deinit(alloc);

    // Glyphs, a rule, a root, a tall delimiter, and a color.
    const source =
        \\\left(\frac{a}{\sqrt{b^2+1}}\right)\begin{cases}1\\\color{red}{2}\\3\end{cases}
    ;
    const opts: Options = .{ .cols = 24, .rows = 5, .display = true };
    const quads = try render(&grid, alloc, source, opts);
    defer alloc.free(quads);
    try testing.expect(quads.len > 8);
    var solid = false;
    var colored = false;
    for (quads) |q| {
        solid = solid or q.solid;
        if (q.color) |v| colored = colored or std.mem.eql(u8, &v, &.{ 255, 0, 0, 255 });
        // Everything stays in its box, give or take antialiasing.
        try testing.expect(q.x >= -4 and q.y >= -4);
        try testing.expect(q.x + @as(i32, @intCast(q.width)) <= opts.cols * grid.metrics.cell_width + 4);
        try testing.expect(q.y + @as(i32, @intCast(q.height)) <= opts.rows * grid.metrics.cell_height + 4);
    }
    try testing.expect(solid and colored);

    // Doing it again reuses everything.
    const modified = grid.atlas_grayscale.modified.load(.monotonic);
    const again = try render(&grid, alloc, source, opts);
    defer alloc.free(again);
    try testing.expectEqualDeep(quads, again);
    try testing.expectEqual(modified, grid.atlas_grayscale.modified.load(.monotonic));

    const width = opts.cols * grid.metrics.cell_width;
    const height = opts.rows * grid.metrics.cell_height;
    const pixels = try testDraw(alloc, &grid, quads, width, height);
    defer alloc.free(pixels);
    var ink: usize = 0;
    for (pixels) |v| ink += @intFromBool(v > 128);
    try testing.expect(ink > 500 and ink < pixels.len / 4);
}

test "math on one row sits on the text baseline" {
    if (comptime !enabled) return error.SkipZigTest;
    const alloc = testing.allocator;
    var lib = try font.Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(alloc, lib);
    defer grid.deinit(alloc);

    const quads = try render(&grid, alloc, "x", .{ .cols = 2, .rows = 1, .display = false });
    defer alloc.free(quads);
    try testing.expectEqual(1, quads.len);
    const bottom = quads[0].y + @as(i32, @intCast(quads[0].height));
    const baseline: i32 = @intCast(grid.metrics.cell_height - grid.metrics.cell_baseline);
    try testing.expect(@abs(bottom - baseline) <= 1);
}

test "math rejects bad input" {
    if (comptime !enabled) return error.SkipZigTest;
    const alloc = testing.allocator;
    var lib = try font.Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(alloc, lib);
    defer grid.deinit(alloc);
    try testing.expectError(error.InvalidMath, render(&grid, alloc, "\\frac{", .{
        .cols = 2,
        .rows = 1,
        .display = false,
    }));
}
