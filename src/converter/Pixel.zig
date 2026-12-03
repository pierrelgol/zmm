//! Converts video frames and images to one size and pixel format, as an encoder needs them.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

const stage = media.stage;
const converter_testing = @import("testing.zig");

const Pixel = @This();

target: Format,
sws_context: *av.sws.Context,

pub const Error = av.Error || Io.Cancelable;

pub const Format = struct {
    width: u32,
    height: u32,
    pixel_format: av.PixelFormat,
};

pub fn init(target: Format) error{OutOfMemory}!Pixel {
    std.debug.assert(target.width > 0 and target.height > 0);

    return .{
        .target = target,
        // Left uninitialized, the context sets itself up from each frame pair and adapts when they change.
        .sws_context = try av.sws.Context.alloc(),
    };
}

pub fn deinit(self: *Pixel) void {
    self.sws_context.free();
}

/// Sends every frame of `input` to `output` in the target format; frames already
/// in it pass through untouched. Returns early when the next stage stops.
pub fn run(self: *Pixel, io: Io, input: *stage.FrameQueue, output: *stage.FrameQueue) Error!void {
    defer output.close(io);
    defer stage.closeInput(io, input);

    while (try stage.receive(*av.Frame, io, input)) |frame| {
        const converted = try self.convert(frame);
        if (!try stage.send(io, output, converted)) {
            return;
        }
    }
}

/// Takes ownership of `frame` and returns it, or the converted frame that replaces it.
pub fn convert(self: *Pixel, frame: *av.Frame) av.Error!*av.Frame {
    if (self.matches(frame)) {
        return frame;
    }
    defer stage.free(frame);

    const converted = try stage.allocFrame();
    errdefer stage.free(converted);

    try converted.copy_props(frame);
    converted.width = @intCast(self.target.width);
    converted.height = @intCast(self.target.height);
    converted.format = .{ .pixel = self.target.pixel_format };
    try self.sws_context.scale_frame(converted, frame);

    return converted;
}

fn matches(self: *const Pixel, frame: *const av.Frame) bool {
    return frame.width == self.target.width and
        frame.height == self.target.height and
        frame.format.pixel == self.target.pixel_format;
}


test "frames already in the target format pass through" {
    var pixel_converter: Pixel = try .init(.{ .width = 64, .height = 48, .pixel_format = .YUV420P });
    defer pixel_converter.deinit();

    const frame = try converter_testing.videoFrame(64, 48, .YUV420P);
    const converted = try pixel_converter.convert(frame);
    defer stage.free(converted);

    try testing.expectEqual(frame, converted);
}

test "converts pixel format and size, keeping timestamps" {
    var pixel_converter: Pixel = try .init(.{ .width = 32, .height = 24, .pixel_format = .YUV420P });
    defer pixel_converter.deinit();

    const frame = try converter_testing.videoFrame(64, 48, .NV12);
    frame.pts = 42;
    frame.time_base = .{ .num = 1, .den = 1000 };

    const converted = try pixel_converter.convert(frame);
    defer stage.free(converted);

    try testing.expectEqual(32, converted.width);
    try testing.expectEqual(24, converted.height);
    try testing.expectEqual(av.PixelFormat.YUV420P, converted.format.pixel);
    try testing.expectEqual(42, converted.pts);
    try testing.expectEqual(av.Rational{ .num = 1, .den = 1000 }, converted.time_base);
}
