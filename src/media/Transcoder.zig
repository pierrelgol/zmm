//! Re-encodes the best video stream of a container and copies its audio, each stage
//! running as its own task, connected by queues.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const testing = std.testing;
const conformance = @import("conformance");
const converter = @import("converter");
const video = @import("video");

const Demuxer = @import("Demuxer.zig");
const Muxer = @import("Muxer.zig");
const Option = @import("Option.zig");
const Threading = @import("Threading.zig");
const media_testing = @import("testing.zig");
const stage = @import("stage.zig");

const Transcoder = @This();

demuxer: *Demuxer,
video_index: usize,
maybe_audio_index: ?usize,
decoder: video.Decoder,
pixel_converter: converter.Pixel,
encoder: video.Encoder,
muxer: Muxer,

pub const Options = struct {
    codec_id: av.Codec.ID,
    /// Zero keeps the encoder's default.
    bit_rate: u64,
    codec_options: []const Option,
    /// Frames between keyframes; 0 keeps the codec's default.
    keyframe_interval: u32,
    threading: Threading,
    format_name: [*:0]const u8,
    format_options: []const Option,
    /// Copies the best audio stream, when there is one, without decoding it.
    copy_audio: bool,
};

pub const InitError = av.Error || error{
    MissingCodecParameters,
    MediaTypeMismatch,
    TooManyStreams,
    FrameSizeUnknown,
    FrameRateUnknown,
};

pub const Error = av.Error || Io.Cancelable || Io.ConcurrentError || error{WriteFailed};

/// Sets up every stage and writes the container header to `output`. `demuxer` and
/// `output` must outlive the transcoder.
pub fn init(demuxer: *Demuxer, output: *Io.Writer, options: Options) InitError!Transcoder {
    const video_index = try connectable(try demuxer.bestStream(.VIDEO));
    const maybe_audio_index = try audioIndex(demuxer, options.copy_audio);
    const input_identity = demuxer.stream(video_index);

    var decoder: video.Decoder = try .init(.{ .stream = input_identity, .threading = options.threading });
    errdefer decoder.deinit();

    var muxer: Muxer = try .init(output, options.format_name);
    errdefer muxer.deinit();

    var output_identity = input_identity;
    output_identity.codec_id = options.codec_id;
    output_identity.bit_rate = options.bit_rate;
    output_identity.maybe_parameters = null;

    var encoder: video.Encoder = try .init(.{
        .stream = output_identity,
        .threading = options.threading,
        .codec_options = options.codec_options,
        .keyframe_interval = options.keyframe_interval,
        .global_header = muxer.needsGlobalHeader(),
    });
    errdefer encoder.deinit();

    var pixel_converter: converter.Pixel = try .init(.{
        .width = output_identity.width,
        .height = output_identity.height,
        .pixel_format = encoder.pixelFormat(),
    });
    errdefer pixel_converter.deinit();

    const added_video_index = try muxer.addStream(encoder.stream());
    std.debug.assert(added_video_index == encoded_stream_index);
    if (maybe_audio_index) |audio_index| {
        const added_audio_index = try muxer.addStream(demuxer.stream(audio_index));
        std.debug.assert(added_audio_index == copied_audio_stream_index);
    }
    try muxer.writeHeader(options.format_options);

    return .{
        .demuxer = demuxer,
        .video_index = video_index,
        .maybe_audio_index = maybe_audio_index,
        .decoder = decoder,
        .pixel_converter = pixel_converter,
        .encoder = encoder,
        .muxer = muxer,
    };
}

pub fn deinit(self: *Transcoder) void {
    self.muxer.deinit();
    self.pixel_converter.deinit();
    self.encoder.deinit();
    self.decoder.deinit();
}

/// Runs every stage to the end of the input and returns the number of video packets written.
pub fn run(self: *Transcoder, io: Io) Error!usize {
    var demuxer_outputs: [Muxer.max_streams]?*stage.PacketQueue = @splat(null);
    var muxer_inputs: [2]*stage.PacketQueue = undefined;

    var video_packet_buffer: [16]*av.Packet = undefined;
    var video_packets: stage.PacketQueue = .init(&video_packet_buffer);
    var decoded_frame_buffer: [4]*av.Frame = undefined;
    var decoded_frames: stage.FrameQueue = .init(&decoded_frame_buffer);
    var converted_frame_buffer: [4]*av.Frame = undefined;
    var converted_frames: stage.FrameQueue = .init(&converted_frame_buffer);
    var encoded_packet_buffer: [16]*av.Packet = undefined;
    var encoded_packets: stage.PacketQueue = .init(&encoded_packet_buffer);
    // Holds the audio the demuxer reads ahead while the matching video is still in the decoder and encoder.
    var audio_packet_buffer: [512]*av.Packet = undefined;
    var audio_packets: stage.PacketQueue = .init(&audio_packet_buffer);

    demuxer_outputs[self.video_index] = &video_packets;
    muxer_inputs[encoded_stream_index] = &encoded_packets;
    if (self.maybe_audio_index) |audio_index| {
        demuxer_outputs[audio_index] = &audio_packets;
        muxer_inputs[copied_audio_stream_index] = &audio_packets;
    }

    const demuxer_output_count = @min(self.demuxer.streamCount(), Muxer.max_streams);
    var demuxing = try io.concurrent(Demuxer.run, .{ self.demuxer, io, demuxer_outputs[0..demuxer_output_count] });
    errdefer demuxing.cancel(io) catch {};
    var decoding = try io.concurrent(video.Decoder.run, .{ &self.decoder, io, &video_packets, &decoded_frames });
    errdefer decoding.cancel(io) catch {};
    var converting = try io.concurrent(converter.Pixel.run, .{ &self.pixel_converter, io, &decoded_frames, &converted_frames });
    errdefer converting.cancel(io) catch {};
    var encoding = try io.concurrent(video.Encoder.run, .{ &self.encoder, io, &converted_frames, &encoded_packets });

    const mux_result = self.muxer.run(io, muxer_inputs[0..self.muxer.streamCount()]);
    const encode_result = encoding.await(io);
    const convert_result = converting.await(io);
    const decode_result = decoding.await(io);
    const demux_result = demuxing.await(io);

    // A stage that fails stops the others as if the stream had ended, so the first
    // error upstream is the cause.
    try demux_result;
    try decode_result;
    try convert_result;
    try encode_result;
    try mux_result;

    return self.muxer.packetCount(encoded_stream_index);
}

const encoded_stream_index = 0;
const copied_audio_stream_index = 1;

fn audioIndex(demuxer: *Demuxer, copy_audio: bool) InitError!?usize {
    if (!copy_audio) {
        return null;
    }

    const audio_index = demuxer.bestStream(.AUDIO) catch |err| switch (err) {
        error.StreamNotFound => {
            return null;
        },
        else => {
            return err;
        },
    };
    return try connectable(audio_index);
}

/// The demuxer can only send streams below `Muxer.max_streams` to a queue.
fn connectable(stream_index: usize) error{TooManyStreams}!usize {
    if (stream_index >= Muxer.max_streams) {
        return error.TooManyStreams;
    }

    return stream_index;
}

test "an output that fails stops the pipeline without leaking or hanging" {
    var input: Io.Reader = .fixed(conformance.testsrc2_h264_yuv);
    var demuxer: Demuxer = try .init(&input, media_testing.testsrc2_raw_input);
    defer demuxer.deinit();

    var too_small: [64]u8 = undefined;
    var output: Io.Writer = .fixed(&too_small);

    var transcoder: Transcoder = try .init(&demuxer, &output, .{
        .codec_id = .H264,
        .bit_rate = 500_000,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .threading = .default,
        .format_name = "matroska",
        .format_options = &.{},
        .copy_audio = false,
    });
    defer transcoder.deinit();

    try testing.expectError(error.WriteFailed, transcoder.run(testing.io));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "frames in another pixel format are converted for the encoder" {
    // NV12 carries the same samples as YUV420P with U and V interleaved in one plane.
    var nv12: [conformance.testsrc2_h264_yuv.len]u8 = undefined;
    const luma_size = conformance.testsrc2_width * conformance.testsrc2_height;
    const chroma_size = luma_size / 4;
    var frame_start: usize = 0;
    while (frame_start < nv12.len) : (frame_start += conformance.testsrc2_frame_size) {
        const yuv = conformance.testsrc2_h264_yuv[frame_start..][0..conformance.testsrc2_frame_size];
        const frame = nv12[frame_start..][0..conformance.testsrc2_frame_size];

        @memcpy(frame[0..luma_size], yuv[0..luma_size]);
        for (0..chroma_size) |chroma_index| {
            frame[luma_size + 2 * chroma_index] = yuv[luma_size + chroma_index];
            frame[luma_size + 2 * chroma_index + 1] = yuv[luma_size + chroma_size + chroma_index];
        }
    }

    const encoded = try media_testing.transcode(&nv12, .{
        .maybe_format_name = "rawvideo",
        .format_options = &.{
            .{ .key = "video_size", .value = "64x48" },
            .{ .key = "pixel_format", .value = "nv12" },
            .{ .key = "framerate", .value = "10" },
        },
    }, .{
        .codec_id = .H264,
        .bit_rate = 500_000,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .threading = .default,
        .format_name = "h264",
        .format_options = &.{},
        .copy_audio = false,
    });
    defer testing.allocator.free(encoded);

    const decoded = try video.testing.decoding.toBytes(encoded, .default);
    defer testing.allocator.free(decoded);

    try testing.expectEqual(conformance.testsrc2_h264_yuv.len, decoded.len);
    try testing.expect(media_testing.meanDifference(conformance.testsrc2_h264_yuv, decoded) < 4.0);
}

test "encoded frames decode back close to the original" {
    const encoded = try media_testing.transcode(conformance.testsrc2_h264_yuv, media_testing.testsrc2_raw_input, .{
        .codec_id = .H264,
        .bit_rate = 500_000,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .threading = .default,
        .format_name = "h264",
        .format_options = &.{},
        .copy_audio = false,
    });
    defer testing.allocator.free(encoded);

    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1 }, encoded[0..4]);

    const decoded = try video.testing.decoding.toBytes(encoded, .default);
    defer testing.allocator.free(decoded);

    try testing.expectEqual(conformance.testsrc2_h264_yuv.len, decoded.len);

    // H.264 is lossy; at 500 kbit/s this clip should stay within a few levels per byte on average.
    try testing.expect(media_testing.meanDifference(conformance.testsrc2_h264_yuv, decoded) < 4.0);
}

test "transcoded containers decode back close to the original" {
    const containers = [_]struct { format_name: [*:0]const u8, format_options: []const Option }{
        .{ .format_name = "matroska", .format_options = &.{} },
        .{ .format_name = "mpegts", .format_options = &.{} },
        .{ .format_name = "mp4", .format_options = &.{.{ .key = "movflags", .value = "frag_keyframe+empty_moov" }} },
    };

    for (containers) |container| {
        const encoded = try media_testing.transcode(conformance.testsrc2_h264_yuv, media_testing.testsrc2_raw_input, .{
            .codec_id = .H264,
            .bit_rate = 500_000,
            .codec_options = &.{},
            .keyframe_interval = 0,
            .threading = .default,
            .format_name = container.format_name,
            .format_options = container.format_options,
            .copy_audio = false,
        });
        defer testing.allocator.free(encoded);

        const decoded = try video.testing.decoding.toBytes(encoded, .default);
        defer testing.allocator.free(decoded);

        try testing.expectEqual(conformance.testsrc2_h264_yuv.len, decoded.len);
        try testing.expect(media_testing.meanDifference(conformance.testsrc2_h264_yuv, decoded) < 4.0);
    }
}
