//! Decodes audio packets into frames of samples.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Demuxer = media.Demuxer;
const stage = media.stage;
const audio_testing = @import("testing.zig");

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
        .codec_context = try media.codec.openDecoder(options.stream, .AUDIO, options.threading, null),
    };
}

pub fn deinit(self: *Decoder) void {
    self.codec_context.free();
}

/// Decodes the packets of `input` into frames sent to `output`, with `pts` in the
/// stream's time base. Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, self.codec_context, self.options.stream.time_base, input, output);
}

test "decodes aac to the samples ffmpeg produces" {
    const decoded = try audio_testing.decoding.toBytes(conformance.earth_mp4, .default);
    defer testing.allocator.free(decoded);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(decoded, &digest, .{});

    try testing.expectEqual(conformance.earth_audio_f32le_size, decoded.len);
    try testing.expectEqualStrings(conformance.earth_audio_f32le_sha256, &std.fmt.bytesToHex(digest, .lower));
}

test "probes the audio stream" {
    var input: Io.Reader = .fixed(conformance.earth_mp4);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    const audio = demuxer.stream(try demuxer.bestStream(.AUDIO));
    try testing.expectEqual(48_000, audio.sample_rate);
    try testing.expectEqual(2, audio.channel_count);
    try testing.expectEqual(av.SampleFormat.FLTP, audio.sample_format);
}

test "a stream of another media type is rejected" {
    var input: Io.Reader = .fixed(conformance.earth_mp4);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    const video_stream = demuxer.stream(try demuxer.bestStream(.VIDEO));
    try testing.expectError(error.MediaTypeMismatch, Decoder.init(.{ .stream = video_stream, .threading = .default }));
}
