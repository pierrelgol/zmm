//! Converts video frames and images to one size and pixel format, as an encoder or a
//! model needs them, and optionally turns them upright.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

const stage = media.stage;
const converter_testing = @import("testing.zig");

const Pixel = @This();

target: Format,
upright: bool,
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
        .upright = false,
        // Left uninitialized, the context sets itself up from each frame pair and adapts when they change.
        .sws_context = try av.sws.Context.alloc(),
    };
}

/// Like `init`, but also turns each frame upright by its `media.Orientation`, as
/// phones record it; `target` is the size of the upright picture.
pub fn initUpright(target: Format) error{ OutOfMemory, UnorientablePixelFormat }!Pixel {
    if (!isOrientable(target.pixel_format)) {
        return error.UnorientablePixelFormat;
    }

    var pixel_converter = try init(target);
    pixel_converter.upright = true;
    return pixel_converter;
}

/// How scaling resamples: CLIP and Qwen2-VL processors resize bicubic, SigLIP and
/// Gemma 3 bilinear. Close to PIL's resampling of the same name, not exactly equal.
pub const Filter = enum {
    bilinear,
    bicubic,
    lanczos,
    area,
};

/// Scales with `filter` from now on, instead of swscale's default, bicubic.
pub fn setFilter(self: *Pixel, filter: Filter) av.Error!void {
    const flags: av.sws.Flags = switch (filter) {
        .bilinear => .{ .BILINEAR = true },
        .bicubic => .{ .BICUBIC = true },
        .lanczos => .{ .LANCZOS = true },
        .area => .{ .AREA = true },
    };
    _ = try av.wrap(av.av_opt_set_int(self.sws_context, "sws_flags", @as(c_int, @bitCast(flags)), .{}));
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
/// A frame still on a hardware device is copied to memory first.
pub fn convert(self: *Pixel, device_or_memory_frame: *av.Frame) av.Error!*av.Frame {
    const frame = try media.codec.toMemory(device_or_memory_frame);
    const orientation = self.orientationOf(frame);
    const stored_width, const stored_height = orientation.turnedSize(self.target.width, self.target.height);

    if (orientation.isUpright()) {
        if (self.matches(frame, stored_width, stored_height)) {
            return frame;
        }
        defer stage.free(frame);

        return self.scale(frame, stored_width, stored_height);
    }
    defer stage.free(frame);

    if (self.matches(frame, stored_width, stored_height)) {
        return turnUpright(frame, orientation);
    }

    const scaled = try self.scale(frame, stored_width, stored_height);
    defer stage.free(scaled);

    return turnUpright(scaled, orientation);
}

fn orientationOf(self: *const Pixel, frame: *const av.Frame) media.Orientation {
    if (!self.upright) {
        return .upright;
    }

    return .ofFrame(frame);
}

fn matches(self: *const Pixel, frame: *const av.Frame, width: u32, height: u32) bool {
    return frame.width == width and
        frame.height == height and
        frame.format.pixel == self.target.pixel_format;
}

fn scale(self: *Pixel, frame: *const av.Frame, width: u32, height: u32) av.Error!*av.Frame {
    const scaled = try stage.allocFrame();
    errdefer stage.free(scaled);

    try scaled.copy_props(frame);
    scaled.width = @intCast(width);
    scaled.height = @intCast(height);
    scaled.format = .{ .pixel = self.target.pixel_format };
    try self.sws_context.scale_frame(scaled, frame);

    return scaled;
}

/// Formats whose planes each hold whole bytes per pixel, so turning one moves bytes
/// around, and whose chroma is subsampled alike both ways, so a quarter turn keeps it.
fn isOrientable(pixel_format: av.PixelFormat) bool {
    const descriptor = av.PixFmtDescriptor.get(pixel_format) orelse return false;
    const unorientable = av.PixFmtDescriptor.FLAG_BITSTREAM | av.PixFmtDescriptor.FLAG_HWACCEL |
        av.PixFmtDescriptor.FLAG_PAL | av.PixFmtDescriptor.FLAG_BAYER;

    return descriptor.flags & unorientable == 0 and
        descriptor.log2_chroma_w == descriptor.log2_chroma_h;
}

/// A new frame holding `stored` turned by `orientation`, without the display matrix
/// that asked for it.
fn turnUpright(stored: *const av.Frame, orientation: media.Orientation) av.Error!*av.Frame {
    const pixel_format = stored.format.pixel;
    const descriptor = av.PixFmtDescriptor.get(pixel_format) orelse unreachable;
    std.debug.assert(isOrientable(pixel_format));

    const turned = try stage.allocFrame();
    errdefer stage.free(turned);

    try turned.copy_props(stored);
    av.av_frame_remove_side_data(turned, .DISPLAYMATRIX);
    turned.format = .{ .pixel = pixel_format };
    const turned_width, const turned_height = orientation.turnedSize(@intCast(stored.width), @intCast(stored.height));
    turned.width = @intCast(turned_width);
    turned.height = @intCast(turned_height);
    try turned.get_buffer(0);

    for (0..planeCount(descriptor)) |plane_index| {
        const plane_width, const plane_height = planeSize(descriptor, plane_index, stored);
        turnPlane(.{
            .source = stored.data[plane_index],
            .source_stride = @intCast(stored.linesize[plane_index]),
            .destination = turned.data[plane_index],
            .destination_stride = @intCast(turned.linesize[plane_index]),
            .width = plane_width,
            .height = plane_height,
            .bytes_per_pixel = bytesPerPixel(descriptor, plane_index),
        }, orientation);
    }

    return turned;
}

fn planeCount(descriptor: *const av.PixFmtDescriptor) usize {
    var count: usize = 0;
    for (descriptor.comp[0..descriptor.nb_components]) |component| {
        count = @max(count, @as(usize, @intCast(component.plane)) + 1);
    }
    return count;
}

/// Chroma planes are 1 and 2; luma and alpha keep the picture's size.
fn planeSize(descriptor: *const av.PixFmtDescriptor, plane_index: usize, frame: *const av.Frame) struct { usize, usize } {
    const width: usize = @intCast(frame.width);
    const height: usize = @intCast(frame.height);
    if (plane_index != 1 and plane_index != 2) {
        return .{ width, height };
    }

    return .{
        std.math.divCeil(usize, width, @as(usize, 1) << @intCast(descriptor.log2_chroma_w)) catch unreachable,
        std.math.divCeil(usize, height, @as(usize, 1) << @intCast(descriptor.log2_chroma_h)) catch unreachable,
    };
}

fn bytesPerPixel(descriptor: *const av.PixFmtDescriptor, plane_index: usize) usize {
    var step: usize = 0;
    for (descriptor.comp[0..descriptor.nb_components]) |component| {
        if (component.plane == plane_index) {
            step = @max(step, @as(usize, @intCast(component.step)));
        }
    }
    std.debug.assert(step > 0);
    return step;
}

const Plane = struct {
    source: [*]const u8,
    source_stride: usize,
    destination: [*]u8,
    destination_stride: usize,
    width: usize,
    height: usize,
    bytes_per_pixel: usize,
};

fn turnPlane(plane: Plane, orientation: media.Orientation) void {
    for (0..plane.height) |y| {
        const source_row = plane.source + y * plane.source_stride;
        for (0..plane.width) |x| {
            const destination_x, const destination_y = orientation.destination(x, y, plane.width, plane.height);
            const destination_pixel = plane.destination + destination_y * plane.destination_stride + destination_x * plane.bytes_per_pixel;
            @memcpy(destination_pixel[0..plane.bytes_per_pixel], source_row[x * plane.bytes_per_pixel ..][0..plane.bytes_per_pixel]);
        }
    }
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

test "upright conversion rejects formats that cannot turn" {
    try testing.expectError(error.UnorientablePixelFormat, Pixel.initUpright(.{ .width = 4, .height = 4, .pixel_format = .YUV422P }));
    try testing.expectError(error.UnorientablePixelFormat, Pixel.initUpright(.{ .width = 4, .height = 4, .pixel_format = .PAL8 }));
}
