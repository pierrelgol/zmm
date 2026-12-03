//! Decodes video packets into frames.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const stage = media.stage;
const video_testing = @import("testing.zig");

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
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading),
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

test "decodes h264 to the reference frames" {
    const decoded = try video_testing.decoding.toBytes(conformance.testsrc2_h264, .default);
    defer testing.allocator.free(decoded);

    try testing.expectEqualSlices(u8, conformance.testsrc2_h264_yuv, decoded);
}

test "decodes hevc to the reference frames" {
    const decoded = try video_testing.decoding.toBytes(conformance.testsrc2_hevc, .default);
    defer testing.allocator.free(decoded);

    try testing.expectEqualSlices(u8, conformance.testsrc2_hevc_yuv, decoded);
}

test "decodes with low delay on a single thread" {
    const decoded = try video_testing.decoding.toBytes(conformance.testsrc2_h264, .{ .thread_count = 1, .low_delay = true });
    defer testing.allocator.free(decoded);

    try testing.expectEqualSlices(u8, conformance.testsrc2_h264_yuv, decoded);
}

test "truncated input yields only whole frames" {
    const decoded = try video_testing.decoding.toBytes(conformance.testsrc2_h264[0 .. conformance.testsrc2_h264.len / 2], .default);
    defer testing.allocator.free(decoded);

    try testing.expect(decoded.len < conformance.testsrc2_h264_yuv.len);
    try testing.expectEqual(0, decoded.len % conformance.testsrc2_frame_size);
}

test "a decoding error stops the whole pipeline with that error" {
    const io = testing.io;

    var decoder: Decoder = try .init(.{ .stream = .{
        .media_type = .VIDEO,
        .codec_id = .H264,
        .width = 0,
        .height = 0,
        .pixel_format = .NONE,
        .frame_rate = .{ .num = 0, .den = 1 },
        .sample_rate = 0,
        .channel_count = 0,
        .sample_format = .NONE,
        .time_base = .{ .num = 1, .den = 90_000 },
        .bit_rate = 0,
        .maybe_parameters = null,
    }, .threading = .default });
    defer decoder.deinit();

    var packet_buffer: [2]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);
    var frame_buffer: [2]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);

    const Producer = struct {
        fn run(producer_io: Io, output: *stage.PacketQueue) (av.Error || Io.Cancelable)!void {
            defer output.close(producer_io);

            for (0..100) |_| {
                const packet = try stage.allocPacket();
                try packet.new(64);
                @memset(packet.data[0..64], 0x55);
                if (!try stage.send(producer_io, output, packet)) {
                    return;
                }
            }
        }
    };

    var producing = try io.concurrent(Producer.run, .{ io, &packets });
    var decoding = try io.concurrent(run, .{ &decoder, io, &packets, &frames });

    while (try stage.receive(*av.Frame, io, &frames)) |frame| {
        stage.free(frame);
    }

    try testing.expectError(error.InvalidData, decoding.await(io));
    try producing.await(io);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}
