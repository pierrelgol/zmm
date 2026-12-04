//! Decodes audio packets into frames of samples.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const converter = @import("converter");

const Demuxer = media.Demuxer;
const stage = media.stage;
const audio_testing = @import("testing.zig");
const raw = @import("raw.zig");

const Decoder = @This();

options: Options,
codec_context: *av.Codec.Context,

pub const Error = media.codec.DecodeError;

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

pub const DecodeIntoError = InitError || converter.Sample.ConvertError || Io.Writer.Error;

/// Decodes the best audio stream of a file in memory, such as an upload, to `target`
/// (16 kHz mono f32 for Whisper-style encoders, say) and writes the samples to `output`
/// interleaved, so the caller decides where they land. Runs on the calling thread.
/// Nothing caps the length: a few MB of compressed silence decode to hundreds of MB, so
/// for uploads pass a bounded writer, such as `Io.Writer.fixed` sized for the longest
/// clip to accept, which fails with `error.WriteFailed` past it.
pub fn decodeInto(bytes: []const u8, target: converter.Sample.Format, output: *Io.Writer) DecodeIntoError!void {
    var memory: Demuxer.Memory = .init(bytes);
    var demuxer: Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const stream_index = try demuxer.bestStream(.AUDIO);
    const stream = demuxer.stream(stream_index);

    var decoder: Decoder = try .init(.{ .stream = stream, .threading = .default });
    defer decoder.deinit();

    var sample_converter: converter.Sample = try .init(target);
    defer sample_converter.deinit();

    while (true) {
        const maybe_packet = try demuxer.readPacketOf(stream_index);
        try media.codec.sendPacket(decoder.codec_context, maybe_packet);

        while (try media.codec.receiveFrame(decoder.codec_context, stream.time_base, .memory)) |frame| {
            const converted = try sample_converter.convert(frame) orelse continue;
            defer stage.free(converted);

            try raw.writeFrame(output, converted);
        }
        if (maybe_packet == null) {
            break;
        }
    }

    const last = try sample_converter.flush() orelse return;
    defer stage.free(last);

    try raw.writeFrame(output, last);
}

/// Decodes the packets of `input` into frames sent to `output`, with `pts` in the
/// stream's time base. Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, &self.codec_context, null, self.options.stream.time_base, .memory, input, output);
}

test "decodes a wav to 16 kHz mono f32 as ffmpeg resamples it" {
    var decoded: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded.deinit();

    try decodeInto(conformance.sample_wav, .{ .sample_rate = 16_000, .channel_count = 1, .sample_format = .FLT }, &decoded.writer);

    const reference_samples = std.mem.bytesAsSlice(f32, conformance.sample_wav_16k_mono_f32le);
    const decoded_samples = std.mem.bytesAsSlice(f32, decoded.written());
    try testing.expectEqual(reference_samples.len, decoded_samples.len);
    // Exact on arm64; x86_64's SIMD resampler sums in another order (5.96e-8 measured).
    for (reference_samples, decoded_samples) |reference_sample, decoded_sample| {
        try testing.expectApproxEqAbs(reference_sample, decoded_sample, std.math.floatEps(f32));
    }
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "decoding in one call trims the encoder padding as the stages do" {
    var hash_buffer: [64 * 1024]u8 = undefined;
    var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);

    try decodeInto(conformance.earth_mp4, .{ .sample_rate = 48_000, .channel_count = 2, .sample_format = .FLT }, &hashing.writer);
    try hashing.writer.flush();

    const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
    try testing.expectEqualStrings(conformance.earth_audio_f32le_sha256, &digest);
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
