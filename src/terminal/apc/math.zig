//! # Math Protocol
//!
//! Lets applications show LaTeX math that the terminal typesets itself. The
//! application registers a formula's source under an ID, then prints ordinary
//! cells that each say which tile of which formula they show. Because the
//! tiles are text, everything that moves, clips, or erases text does the
//! same to formulas without knowing about them, and the terminal can draw
//! them at its own font size, in the cell's own colors.
//!
//! ## Transport
//!
//! Messages use APC framing, identified by `2211` (U+2211 N-ARY SUMMATION):
//!
//!   `ESC _ 2211 ; <verb> [ ; key=value ]* [ ; <payload> ] ESC \`
//!
//! Terminals that don't implement the protocol ignore it.
//!
//! ## Support (`s`)
//!
//!   Request:  `ESC _ 2211 ; s ESC \`
//!   Response: `ESC _ 2211 ; s ; v=1 ESC \`
//!
//! ## Register (`r`)
//!
//!   `ESC _ 2211 ; r ; id=<n> ; c=<cols> ; r=<rows> [; d=1] ; <base64> ESC \`
//!
//!   - `id` is 1 to 57599. Registering an ID again replaces its formula.
//!   - `c` and `r` are the size of the box the formula is drawn in, 1 to 240
//!     cells each.
//!   - `d=1` uses display style rather than inline style.
//!   - the payload is the UTF-8 LaTeX source, without delimiters.
//!
//! There is no response. The terminal keeps a limited number of formulas and
//! forgets the oldest first, so applications should register a formula again
//! when they show it after a long time.
//!
//! ## Clear (`c`)
//!
//!   `ESC _ 2211 ; c [; id=<n>] ESC \` forgets one formula, or all of them.
//!
//! ## Tiles
//!
//! A tile is one cell holding U+102211 followed by four combining characters
//! from U+E0100, each encoding a number 0 to 239 as U+E0100 + n:
//! row, column, ID modulo 240, ID divided by 240.
//!
//! ## Size
//!
//! One em is two cells wide, at every font size, so a formula W em wide needs
//! ceil(2W) columns. Formulas that don't fit their box are scaled down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../../quirks.zig").inlineAssert;

/// APC identifier for the math protocol.
pub const identifier = "2211";

/// The base character of every tile.
pub const placeholder: u21 = 0x102211;

/// Combining characters encode numbers relative to this.
const digit_base: u21 = 0xE0100;
const digit_count = 240;

/// The most columns or rows a formula can have.
pub const max_cells = digit_count;
pub const max_id = digit_count * digit_count - 1;

/// The longest LaTeX source, in bytes.
pub const max_source = 4096;

/// The response to a support query.
pub const support_response = "\x1b_" ++ identifier ++ ";s;v=1\x1b\\";

/// One cell of a formula.
pub const Tile = struct {
    id: u16,
    row: u8,
    col: u8,

    /// Decode the codepoints that follow the placeholder in its cell.
    pub fn decode(grapheme: []const u21) ?Tile {
        if (grapheme.len < 4) return null;
        var digits: [4]u8 = undefined;
        for (&digits, grapheme[0..4]) |*d, cp| {
            if (cp < digit_base or cp >= digit_base + digit_count) return null;
            d.* = @intCast(cp - digit_base);
        }
        return .{
            .row = digits[0],
            .col = digits[1],
            .id = @as(u16, digits[3]) * digit_count + digits[2],
        };
    }
};

pub const Request = union(enum) {
    support,
    register: Register,
    clear: ?u16,

    pub const Register = struct {
        id: u16,
        cols: u8,
        rows: u8,
        display: bool,
        source: []const u8,
    };

    pub fn deinit(self: *Request, alloc: Allocator) void {
        switch (self.*) {
            .register => |v| alloc.free(v.source),
            .support, .clear => {},
        }
    }
};

/// Collects one command, after the identifier and its separator.
pub const CommandParser = struct {
    alloc: Allocator,
    data: std.ArrayList(u8) = .empty,
    max_bytes: usize,

    pub fn init(alloc: Allocator, max_bytes: usize) CommandParser {
        return .{ .alloc = alloc, .max_bytes = max_bytes };
    }

    pub fn deinit(self: *CommandParser) void {
        self.data.deinit(self.alloc);
    }

    pub fn feed(self: *CommandParser, byte: u8) !void {
        try self.feedSlice(&.{byte});
    }

    pub fn feedSlice(self: *CommandParser, bytes: []const u8) !void {
        if (bytes.len > self.max_bytes - self.data.items.len) return error.TooLong;
        try self.data.appendSlice(self.alloc, bytes);
    }

    /// The caller owns the returned request.
    pub fn complete(self: *CommandParser, alloc: Allocator) !Request {
        var it = std.mem.splitScalar(u8, self.data.items, ';');
        const verb = it.first();
        if (std.mem.eql(u8, verb, "s")) return .support;

        const clear = std.mem.eql(u8, verb, "c");
        if (!clear and !std.mem.eql(u8, verb, "r")) return error.UnknownVerb;

        var id: ?u16 = null;
        var cols: ?u8 = null;
        var rows: ?u8 = null;
        var display = false;
        while (it.next()) |field| {
            // The payload is always last. It can contain `=` as padding.
            if (!clear and it.peek() == null) {
                const source = try decodeSource(alloc, field);
                errdefer alloc.free(source);
                return .{ .register = .{
                    .id = id orelse return error.MissingField,
                    .cols = cols orelse return error.MissingField,
                    .rows = rows orelse return error.MissingField,
                    .display = display,
                    .source = source,
                } };
            }

            const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.InvalidField;
            const value = std.fmt.parseInt(u16, field[eq + 1 ..], 10) catch
                return error.InvalidField;
            const key = field[0..eq];
            if (std.mem.eql(u8, key, "id")) {
                if (value == 0 or value > max_id) return error.InvalidField;
                id = value;
            } else if (std.mem.eql(u8, key, "c")) {
                cols = try cellCount(value);
            } else if (std.mem.eql(u8, key, "r")) {
                rows = try cellCount(value);
            } else if (std.mem.eql(u8, key, "d")) {
                display = value != 0;
            }
            // Unknown keys are ignored so the protocol can grow.
        }

        return if (clear) .{ .clear = id } else error.MissingField;
    }

    fn cellCount(value: u16) !u8 {
        if (value == 0 or value > max_cells) return error.InvalidField;
        return @intCast(value);
    }

    fn decodeSource(alloc: Allocator, payload: []const u8) ![]const u8 {
        const decoder = std.base64.standard.Decoder;
        const len = decoder.calcSizeForSlice(payload) catch return error.InvalidPayload;
        if (len == 0 or len > max_source) return error.InvalidPayload;
        const source = try alloc.alloc(u8, len);
        errdefer alloc.free(source);
        decoder.decode(source, payload) catch return error.InvalidPayload;
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidPayload;
        return source;
    }
};

/// The formulas a terminal knows about.
pub const Registry = struct {
    map: std.AutoArrayHashMapUnmanaged(u16, Formula) = .empty,

    /// Changes whenever the formulas do.
    generation: u64 = 0,

    pub const empty: Registry = .{};

    /// How many formulas are kept. With `max_source` this bounds memory.
    pub const max_formulas = 1024;

    pub const Formula = struct {
        cols: u8,
        rows: u8,
        display: bool,
        source: []const u8,
        /// The registry generation that set this formula.
        generation: u64,

        fn eql(self: Formula, req: Request.Register) bool {
            return self.cols == req.cols and
                self.rows == req.rows and
                self.display == req.display and
                std.mem.eql(u8, self.source, req.source);
        }
    };

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        for (self.map.values()) |v| alloc.free(v.source);
        self.map.deinit(alloc);
        self.* = .empty;
    }

    pub fn get(self: *const Registry, id: u16) ?Formula {
        return self.map.get(id);
    }

    /// Apply a request. Returns true if any formula changed.
    pub fn execute(
        self: *Registry,
        alloc: Allocator,
        req: *const Request,
    ) Allocator.Error!bool {
        switch (req.*) {
            .support => return false,
            .register => |reg| return try self.register(alloc, reg),
            .clear => |id_| {
                if (id_) |id| {
                    const kv = self.map.fetchOrderedRemove(id) orelse return false;
                    alloc.free(kv.value.source);
                } else {
                    if (self.map.count() == 0) return false;
                    self.clear(alloc);
                }
                self.generation += 1;
                return true;
            },
        }
    }

    pub fn clear(self: *Registry, alloc: Allocator) void {
        for (self.map.values()) |v| alloc.free(v.source);
        self.map.clearAndFree(alloc);
        self.generation += 1;
    }

    fn register(
        self: *Registry,
        alloc: Allocator,
        reg: Request.Register,
    ) Allocator.Error!bool {
        if (self.map.get(reg.id)) |old| if (old.eql(reg)) return false;

        try self.map.ensureUnusedCapacity(alloc, 1);
        const source = try alloc.dupe(u8, reg.source);

        // Removing first keeps the map in registration order, which makes
        // the front the oldest.
        if (self.map.fetchOrderedRemove(reg.id)) |kv| {
            alloc.free(kv.value.source);
        } else if (self.map.count() >= max_formulas) {
            alloc.free(self.map.values()[0].source);
            self.map.orderedRemoveAt(0);
        }

        self.generation += 1;
        self.map.putAssumeCapacity(reg.id, .{
            .cols = reg.cols,
            .rows = reg.rows,
            .display = reg.display,
            .source = source,
            .generation = self.generation,
        });
        return true;
    }

    /// Replace the tiles in copied text with the LaTeX they show. Each
    /// formula appears once, where its first tile was, and lines that held
    /// nothing but the rest of its tiles are dropped.
    ///
    /// Returns null if the text has no tiles.
    pub fn expandText(
        self: *const Registry,
        alloc: Allocator,
        text: []const u8,
    ) Allocator.Error!?[:0]const u8 {
        const needle = comptime utf8(placeholder);
        if (std.mem.indexOf(u8, text, needle) == null) return null;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var last: ?Tile = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first_line = true;
        while (lines.next()) |line| {
            const line_start = out.items.len;
            if (!first_line) try out.append(alloc, '\n');
            const content_start = out.items.len;

            var tiles = false;
            var rest = line;
            while (std.mem.indexOf(u8, rest, needle)) |i| {
                try out.appendSlice(alloc, rest[0..i]);
                rest = rest[i + needle.len ..];

                var grapheme: [4]u21 = undefined;
                var len: usize = 0;
                while (len < grapheme.len) : (len += 1) {
                    // Every digit is a four byte sequence.
                    if (rest.len < 4) break;
                    const cp = std.unicode.utf8Decode4(rest[0..4].*) catch break;
                    if (cp < digit_base or cp >= digit_base + digit_count) break;
                    grapheme[len] = cp;
                    rest = rest[4..];
                }

                tiles = true;
                const tile = Tile.decode(grapheme[0..len]) orelse continue;
                defer last = tile;
                if (last) |l| {
                    // Still inside the formula that was already written.
                    if (l.id == tile.id and
                        (tile.row > l.row or
                            (tile.row == l.row and tile.col > l.col))) continue;
                }
                const f = self.get(tile.id) orelse continue;
                const delim: []const u8 = if (f.display) "$$" else "$";
                try out.appendSlice(alloc, delim);
                try out.appendSlice(alloc, f.source);
                try out.appendSlice(alloc, delim);
            }
            try out.appendSlice(alloc, rest);

            if (tiles) {
                const content = std.mem.trimEnd(u8, out.items[content_start..], " ");
                if (std.mem.trimStart(u8, content, " ").len == 0) {
                    out.shrinkRetainingCapacity(line_start);
                    continue;
                }
                out.shrinkRetainingCapacity(content_start + content.len);
            }
            first_line = false;
        }

        return try out.toOwnedSliceSentinel(alloc, 0);
    }
};

fn utf8(comptime cp: u21) []const u8 {
    comptime {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        const final = buf[0..len].*;
        return &final;
    }
}

const testing = std.testing;

fn testParse(data: []const u8) !Request {
    var p: CommandParser = .init(testing.allocator, 16 * 1024);
    defer p.deinit();
    try p.feedSlice(data);
    return try p.complete(testing.allocator);
}

fn testTile(buf: []u8, id: u16, row: u8, col: u8) []const u8 {
    var len: usize = 0;
    for ([_]u21{
        placeholder,
        digit_base + @as(u21, row),
        digit_base + @as(u21, col),
        digit_base + @as(u21, id % digit_count),
        digit_base + @as(u21, id / digit_count),
    }) |cp| len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
    return buf[0..len];
}

test "math parse" {
    try testing.expect(try testParse("s") == .support);
    try testing.expectEqual(@as(?u16, null), (try testParse("c")).clear);
    try testing.expectEqual(@as(?u16, 7), (try testParse("c;id=7")).clear);

    // "x^2" has no padding, "x" does.
    var req = try testParse("r;id=300;c=4;r=2;d=1;future=9;eA==");
    defer req.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 300), req.register.id);
    try testing.expectEqual(@as(u8, 4), req.register.cols);
    try testing.expectEqual(@as(u8, 2), req.register.rows);
    try testing.expect(req.register.display);
    try testing.expectEqualStrings("x", req.register.source);
}

test "math parse rejects bad input" {
    for ([_][]const u8{
        "",
        "z",
        "r",
        "r;eA==",
        "r;id=1;c=1;eA==",
        "r;id=0;c=1;r=1;eA==",
        "r;id=57600;c=1;r=1;eA==",
        "r;id=1;c=241;r=1;eA==",
        "r;id=1;c=0;r=1;eA==",
        "r;id=1;c=1;r=1;",
        "r;id=1;c=1;r=1;!!!!",
        "r;id=1;c=1;r=1;/w==",
        "r;id=x;c=1;r=1;eA==",
    }) |data| {
        if (testParse(data)) |req| {
            var r = req;
            r.deinit(testing.allocator);
            std.debug.print("accepted: {s}\n", .{data});
            return error.TestUnexpectedResult;
        } else |_| {}
    }

    var p: CommandParser = .init(testing.allocator, 4);
    defer p.deinit();
    try testing.expectError(error.TooLong, p.feedSlice("12345"));
}

test "math registry replaces, evicts, and clears" {
    const alloc = testing.allocator;
    var r: Registry = .empty;
    defer r.deinit(alloc);

    const base: Request.Register = .{
        .id = 1,
        .cols = 1,
        .rows = 1,
        .display = false,
        .source = "x",
    };
    try testing.expect(try r.execute(alloc, &.{ .register = base }));
    // The same formula again changes nothing.
    try testing.expect(!try r.execute(alloc, &.{ .register = base }));

    var other = base;
    other.source = "y";
    try testing.expect(try r.execute(alloc, &.{ .register = other }));
    try testing.expectEqualStrings("y", r.get(1).?.source);

    for (2..Registry.max_formulas + 2) |id| {
        other.id = @intCast(id);
        _ = try r.execute(alloc, &.{ .register = other });
    }
    try testing.expectEqual(Registry.max_formulas, r.map.count());
    try testing.expect(r.get(1) == null);
    try testing.expect(r.get(2) != null);

    try testing.expect(try r.execute(alloc, &.{ .clear = 2 }));
    try testing.expect(!try r.execute(alloc, &.{ .clear = 2 }));
    try testing.expect(try r.execute(alloc, &.{ .clear = null }));
    try testing.expectEqual(0, r.map.count());
}

test "math expandText" {
    const alloc = testing.allocator;
    var r: Registry = .empty;
    defer r.deinit(alloc);
    _ = try r.execute(alloc, &.{ .register = .{
        .id = 500,
        .cols = 2,
        .rows = 2,
        .display = true,
        .source = "a+b",
    } });

    try testing.expect(try r.expandText(alloc, "plain") == null);

    var bufs: [4][20]u8 = undefined;
    const t00 = testTile(&bufs[0], 500, 0, 0);
    const t01 = testTile(&bufs[1], 500, 0, 1);
    const t10 = testTile(&bufs[2], 500, 1, 0);
    const t11 = testTile(&bufs[3], 500, 1, 1);

    // The whole formula, indented, between two lines of text.
    {
        const text = try std.mem.concat(alloc, u8, &.{
            "hi\n  ", t00, t01, "  \n  ", t10, t11, "\nbye",
        });
        defer alloc.free(text);
        const got = (try r.expandText(alloc, text)).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("hi\n  $$a+b$$\nbye", got);
    }

    // A selection that starts in the middle still gets all of it, and
    // showing the same formula twice gets it twice.
    {
        const text = try std.mem.concat(alloc, u8, &.{ t11, "\n", t00, t01, "\n", t10 });
        defer alloc.free(text);
        const got = (try r.expandText(alloc, text)).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("$$a+b$$\n$$a+b$$", got);
    }

    // Unknown formulas and broken tiles don't leak private characters.
    {
        const text = try std.mem.concat(alloc, u8, &.{ "a", testTile(&bufs[0], 9, 0, 0), comptime utf8(placeholder), "b" });
        defer alloc.free(text);
        const got = (try r.expandText(alloc, text)).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("ab", got);
    }
}
