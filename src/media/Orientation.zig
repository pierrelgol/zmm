//! How to turn a decoded picture so it shows upright: phones store pictures as the sensor
//! saw them and record the turn as EXIF orientation (JPEG) or a display matrix (MP4, MOV),
//! which ffmpeg attaches to each decoded frame.

const std = @import("std");
const av = @import("av");
const testing = std.testing;

const Orientation = @This();

/// Flipped left to right before turning.
mirrored: bool,
/// Clockwise quarter turns, applied after `mirrored`.
quarter_turns_clockwise: u2,

pub const upright: Orientation = .{ .mirrored = false, .quarter_turns_clockwise = 0 };

/// The orientation `frame`'s display matrix asks for, or `upright` without one.
pub fn ofFrame(frame: *const av.Frame) Orientation {
    const side_data = av.av_frame_get_side_data(frame, .DISPLAYMATRIX) orelse return upright;
    std.debug.assert(side_data.size >= 9 * @sizeOf(i32));

    const matrix: *align(1) const [9]i32 = @ptrCast(side_data.data);
    return ofDisplayMatrix(matrix.*);
}

/// Reads the turn and flip of an ffmpeg display matrix, whose first two rows are
/// `[a b u] [c d v]` in 16.16 fixed point; matrices that are not a quarter turn,
/// possibly flipped, as any camera writes, count as `upright`.
pub fn ofDisplayMatrix(matrix: [9]i32) Orientation {
    const mirrored = determinantSign(matrix) < 0;

    // ffmpeg flips a matrix by negating its first column, so undoing that leaves the turn.
    var cosine = std.math.sign(matrix[0]);
    var sine = std.math.sign(matrix[3]);
    if (mirrored) {
        cosine = -cosine;
        sine = -sine;
    }

    const counterclockwise_turns = counterclockwiseTurns(cosine, sine) orelse return upright;
    return .{
        .mirrored = mirrored,
        .quarter_turns_clockwise = clockwiseTurns(counterclockwise_turns, mirrored),
    };
}

pub fn isUpright(self: Orientation) bool {
    return !self.mirrored and self.quarter_turns_clockwise == 0;
}

/// Whether the upright picture is as wide as the stored one is tall.
pub fn swapsDimensions(self: Orientation) bool {
    return self.quarter_turns_clockwise % 2 == 1;
}

/// The size of a `width` x `height` picture once turned, which is also the size to
/// store for it to come out `width` x `height` upright: a quarter turn swaps both ways.
pub fn turnedSize(self: Orientation, width: u32, height: u32) struct { u32, u32 } {
    if (self.swapsDimensions()) {
        return .{ height, width };
    }

    return .{ width, height };
}

/// Where the pixel at column `x`, row `y` of a `width` x `height` picture lands
/// once the picture is upright.
pub fn destination(self: Orientation, x: usize, y: usize, width: usize, height: usize) struct { usize, usize } {
    std.debug.assert(x < width and y < height);

    var column = x;
    if (self.mirrored) {
        column = width - 1 - x;
    }

    return switch (self.quarter_turns_clockwise) {
        0 => .{ column, y },
        1 => .{ height - 1 - y, column },
        2 => .{ width - 1 - column, height - 1 - y },
        3 => .{ y, width - 1 - column },
    };
}

fn determinantSign(matrix: [9]i32) i64 {
    const determinant = @as(i64, matrix[0]) * matrix[4] - @as(i64, matrix[1]) * matrix[3];
    return std.math.sign(determinant);
}

fn counterclockwiseTurns(cosine: i32, sine: i32) ?u2 {
    if (cosine == 1 and sine == 0) {
        return 0;
    }
    if (cosine == 0 and sine == 1) {
        return 1;
    }
    if (cosine == -1 and sine == 0) {
        return 2;
    }
    if (cosine == 0 and sine == -1) {
        return 3;
    }

    return null;
}

/// A counterclockwise turn of a flipped picture is the clockwise one of the picture
/// before the flip, so mirroring first keeps the turn as is.
fn clockwiseTurns(counterclockwise_turns: u2, mirrored: bool) u2 {
    if (mirrored) {
        return counterclockwise_turns;
    }

    return 0 -% counterclockwise_turns;
}

test "a picture without a display matrix is upright" {
    const frame = try av.Frame.alloc();
    defer frame.free();

    try testing.expect(ofFrame(frame).isUpright());
}

test "destination turns a 3x2 picture" {
    const turned: Orientation = .{ .mirrored = false, .quarter_turns_clockwise = 1 };
    try testing.expectEqual(.{ 1, 0 }, turned.destination(0, 0, 3, 2));
    try testing.expectEqual(.{ 0, 2 }, turned.destination(2, 1, 3, 2));

    const mirrored: Orientation = .{ .mirrored = true, .quarter_turns_clockwise = 0 };
    try testing.expectEqual(.{ 2, 0 }, mirrored.destination(0, 0, 3, 2));
}
