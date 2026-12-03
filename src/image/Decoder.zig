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

pub const DecodeFirstError = InitError || error{NoPicture};

/// The first picture of an image file in memory, such as an upload, decoded on the
/// calling thread: one frame needs no stages. Its `media.Orientation` still applies;
/// `converter.Pixel.initUpright` turns it. The caller frees it with `media.stage.free`.
pub fn decodeFirst(bytes: []const u8) DecodeFirstError!*av.Frame {
    var memory: Demuxer.Memory = .init(bytes);
    var demuxer: Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const stream_index = try demuxer.bestStream(.VIDEO);
    const stream = demuxer.stream(stream_index);

    var decoder: Decoder = try .init(.{ .stream = stream, .threading = .default });
    defer decoder.deinit();

    while (true) {
        const maybe_packet = try demuxer.readPacketOf(stream_index);
        try media.codec.sendPacket(decoder.codec_context, maybe_packet);
        if (try media.codec.receiveFrame(decoder.codec_context, stream.time_base, .memory)) |frame| {
            return frame;
        }
        if (maybe_packet == null) {
            return error.NoPicture;
        }
    }
}

/// Decodes each image packet of `input` into a frame sent to `output`.
/// Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, self.codec_context, self.options.stream.time_base, .memory, input, output);
}

test "decodes a png to its size and pixel format" {
    const frame = try decodeFirst(conformance.sample_png);

    try testing.expectEqual(1250, frame.width);
    try testing.expectEqual(833, frame.height);
    try testing.expectEqual(av.PixelFormat.RGB24, frame.format.pixel);

    stage.free(frame);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "a few bytes claiming a huge picture are refused" {
    if (decodeFirst(conformance.claims_huge_png)) |frame| {
        stage.free(frame);
        return error.TestExpectedError;
    } else |_| {}
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "finding no picture is an error" {
    const wav_header_only = "RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x00\x00\x00\x00";
    try testing.expectError(error.StreamNotFound, decodeFirst(wav_header_only));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "rejects data that is not an image" {
    var input: Io.Reader = .fixed("definitely not an image, just a sentence");
    try testing.expectError(error.InvalidData, Demuxer.init(&input, .autodetect));
}
