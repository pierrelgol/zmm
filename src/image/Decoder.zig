//! Decodes image files, such as PNG, JPEG or PPM, into frames.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Demuxer = media.Demuxer;
const stage = media.stage;
const image_testing = @import("testing.zig");

const Decoder = @This();

options: Options,
codec_context: *av.Codec.Context,

pub const Error = media.codec.Error;

pub const InitError = media.codec.OpenDecoderError;

pub const Options = struct {
    /// The stream as the demuxer describes it; its codec parameters carry what the
    /// container stored out of band, such as H.264's SPS and PPS in MP4.
    stream: media.Stream,
    threading: media.Threading,
};

pub fn init(options: Options) InitError!Decoder {
    return .{
        .options = options,
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading, null),
    };
}

pub fn deinit(self: *Decoder) void {
    self.codec_context.free();
}

/// Decodes each image packet of `input` into a frame sent to `output`.
/// Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, self.codec_context, self.options.stream.time_base, input, output);
}

test "decodes a png to its size and pixel format" {
    const frame = try image_testing.decoding.first(conformance.sample_png);
    defer stage.free(frame);

    try testing.expectEqual(1250, frame.width);
    try testing.expectEqual(833, frame.height);
    try testing.expectEqual(av.PixelFormat.RGB24, frame.format.pixel);
}

test "rejects data that is not an image" {
    var input: Io.Reader = .fixed("definitely not an image, just a sentence");
    try testing.expectError(error.InvalidData, Demuxer.init(&input, .autodetect));
}
