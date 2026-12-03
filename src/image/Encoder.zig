const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const stage = media.stage;
const image_testing = @import("testing.zig");
const converter = @import("converter");

const Encoder = @This();

options: Options,
codec_context: *av.Codec.Context,

pub const Error = media.codec.EncodeError;

pub const InitError = av.Error || error{FrameSizeUnknown};

pub const Options = struct {
    /// Codec (such as PNG, MJPEG or PPM), size and pixel format of the images to encode.
    stream: media.Stream,
    /// Such as `compression_level` for PNG, or `flags=+qscale` with `global_quality`
    /// for JPEG quality. Fails `init` with `error.OptionNotFound` when the encoder does not know one.
    codec_options: []const media.Option,
};

pub fn init(options: Options) InitError!Encoder {
    const identity = options.stream;
    if (identity.width == 0 or identity.height == 0) {
        return error.FrameSizeUnknown;
    }

    const codec = try av.Codec.find_encoder(identity.codec_id);

    const codec_context = try av.Codec.Context.alloc(codec);
    errdefer codec_context.free();

    codec_context.width = @intCast(identity.width);
    codec_context.height = @intCast(identity.height);
    codec_context.pix_fmt = media.codec.supportedFormat(av.PixelFormat, try codec.supported_config(av.PixelFormat, .PIX_FORMAT), identity.pixel_format);
    codec_context.time_base = timeBase(identity);

    try media.codec.open(codec_context, codec, options.codec_options);

    return .{
        .options = options,
        .codec_context = codec_context,
    };
}

pub fn deinit(self: *Encoder) void {
    self.codec_context.free();
}

/// Pixel format the frames must have: the requested one when the encoder takes it,
/// otherwise the encoder's preferred one. A `converter.Pixel` produces it from any other.
pub fn pixelFormat(self: *const Encoder) av.PixelFormat {
    return self.codec_context.pix_fmt;
}

/// Encodes each frame of `input` into a packet sent to `output`; each packet is a
/// complete image file. Returns early when the next stage stops.
pub fn run(self: *Encoder, io: Io, input: *stage.FrameQueue, output: *stage.PacketQueue) Error!void {
    return media.codec.encode(io, self.codec_context, input, output);
}

/// Images carry no timing, but encoders need a time base to stamp their packets.
fn timeBase(identity: media.Stream) av.Rational {
    if (identity.time_base.num > 0 and identity.time_base.den > 0) {
        return identity.time_base;
    }

    return .{ .num = 1, .den = 1 };
}

test "png round trip is lossless" {
    try image_testing.losslessRoundTrip(conformance.sample_png, .PNG);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "ppm round trip is lossless" {
    try image_testing.losslessRoundTrip(conformance.sample_ppm, .PPM);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "jpeg encodes converted frames close to the original" {
    try testJpegRoundTrip();
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

fn testJpegRoundTrip() !void {
    const original = try image_testing.decoding.first(conformance.sample_ppm);

    var pixel_converter: converter.Pixel = converter.Pixel.init(.{
        .width = @intCast(original.width),
        .height = @intCast(original.height),
        .pixel_format = .YUVJ420P,
    }) catch |err| {
        stage.free(original);
        return err;
    };
    defer pixel_converter.deinit();

    const converted = try pixel_converter.convert(original);
    const converted_raw = image_testing.rawBytes(converted) catch |err| {
        stage.free(converted);
        return err;
    };
    defer testing.allocator.free(converted_raw);

    var encoder: Encoder = Encoder.init(.{
        .stream = image_testing.stream(.MJPEG, converted),
        .codec_options = &.{
            .{ .key = "flags", .value = "+qscale" },
            // qscale 2, the best JPEG quality, in ffmpeg's lambda units (2 * FF_QP2LAMBDA).
            .{ .key = "global_quality", .value = "236" },
        },
    }) catch |err| {
        stage.free(converted);
        return err;
    };
    defer encoder.deinit();
    try testing.expectEqual(av.PixelFormat.YUVJ420P, encoder.pixelFormat());

    const encoded = try image_testing.encode(&encoder, converted);
    defer testing.allocator.free(encoded);

    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xD8 }, encoded[0..2]);

    const decoded = try image_testing.decoding.first(encoded);
    defer stage.free(decoded);

    const decoded_raw = try image_testing.rawBytes(decoded);
    defer testing.allocator.free(decoded_raw);

    try testing.expectEqual(converted_raw.len, decoded_raw.len);

    // JPEG is lossy; at its best quality the average error should stay around one level.
    try testing.expect(media.testing.meanDifference(converted_raw, decoded_raw) < 2.0);
}

test "a frame of another size is rejected, not read past its planes" {
    const original = try image_testing.decoding.first(conformance.sample_png);
    defer stage.free(original);

    var encoder: Encoder = try .init(.{ .stream = image_testing.stream(.PNG, original), .codec_options = &.{} });
    defer encoder.deinit();

    const smaller = try converter.testing.videoFrame(64, 48, original.format.pixel);
    try testing.expectError(error.FrameFormatMismatch, image_testing.encode(&encoder, smaller));
    try testing.expectEqual(1, stage.live_items.load(.monotonic));
}

test "unknown options are rejected" {
    const original = try image_testing.decoding.first(conformance.sample_png);
    defer stage.free(original);

    try testing.expectError(error.OptionNotFound, Encoder.init(.{
        .stream = image_testing.stream(.PNG, original),
        .codec_options = &.{.{ .key = "no_such_option", .value = "1" }},
    }));
}
