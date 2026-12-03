//! Helpers for the video tests.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Decoder = @import("Decoder.zig");
const Encoder = @import("Encoder.zig");
const Transcoder = @import("Transcoder.zig");
const raw = @import("raw.zig");

const Demuxer = media.Demuxer;
const stage = media.stage;

/// Decodes the best video stream of containers to packed frames.
pub const decoding = media.testing.Decoding(Decoder, .VIDEO, raw.writeFrame);

/// Skips tests that encode H.264 when ffmpeg has no H.264 encoder: the Bazel build
/// only has the platform's hardware encoder (VideoToolbox on macOS, NVENC on Linux).
pub fn requireH264Encoder() error{SkipZigTest}!void {
    _ = av.Codec.find_encoder(.H264) catch return error.SkipZigTest;
}

pub fn encodeClipStream(codec_id: av.Codec.ID) media.Stream {
    return .{
        .media_type = .VIDEO,
        .codec_id = codec_id,
        .width = conformance.encode_clip_width,
        .height = conformance.encode_clip_height,
        .pixel_format = .YUV420P,
        .frame_rate = .{ .num = 10, .den = 1 },
        .sample_rate = 0,
        .channel_count = 0,
        .sample_format = .NONE,
        .time_base = .{ .num = 1, .den = 10 },
        .bit_rate = 500_000,
        .maybe_parameters = null,
    };
}

pub const EncodedPacket = struct {
    pts: i64,
    key_frame: bool,
};

/// Encodes blank frames stamped `frame_pts` in the stream time base and returns the packets.
pub fn encode(options: Encoder.Options, frame_pts: []const i64, packets_out: []EncodedPacket) ![]EncodedPacket {
    const io = testing.io;

    var encoder: Encoder = try .init(options);
    defer encoder.deinit();

    var frame_buffer: [4]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var feeding = try io.concurrent(feedBlankFrames, .{ io, options.stream, frame_pts, &frames });
    var encoding = try io.concurrent(Encoder.run, .{ &encoder, io, &frames, &packets });

    var packet_count: usize = 0;
    const collect_result = collectPackets(io, &packets, packets_out, &packet_count);
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try collect_result;

    try testing.expectEqual(0, stage.live_items.load(.monotonic));
    return packets_out[0..packet_count];
}

fn feedBlankFrames(io: Io, identity: media.Stream, frame_pts: []const i64, frames: *stage.FrameQueue) (av.Error || Io.Cancelable)!void {
    defer frames.close(io);

    for (frame_pts) |pts| {
        const frame = try stage.allocFrame();
        frame.width = @intCast(identity.width);
        frame.height = @intCast(identity.height);
        frame.format = .{ .pixel = identity.pixel_format };
        frame.get_buffer(0) catch |err| {
            stage.free(frame);
            return err;
        };

        for (0..3) |plane_index| {
            const plane_size = planeRows(identity.height, plane_index) * @as(usize, @intCast(frame.linesize[plane_index]));
            @memset(frame.data[plane_index][0..plane_size], 128);
        }
        frame.pts = pts;
        frame.time_base = identity.time_base;

        if (!try stage.send(io, frames, frame)) {
            return;
        }
    }
}

/// YUV420P chroma planes have half the rows, rounded up.
fn planeRows(height: u32, plane_index: usize) usize {
    if (plane_index == 0) {
        return height;
    }

    return (height + 1) / 2;
}

fn collectPackets(io: Io, packets: *stage.PacketQueue, packets_out: []EncodedPacket, packet_count: *usize) !void {
    defer stage.closeInput(io, packets);

    while (try stage.receive(*av.Packet, io, packets)) |packet| {
        defer stage.free(packet);

        if (packet_count.* == packets_out.len) {
            return error.TestTooManyPackets;
        }
        try testing.expectEqual(time_base, packet.time_base);
        packets_out[packet_count.*] = .{ .pts = packet.pts, .key_frame = packet.flags & av.Packet.FLAG_KEY != 0 };
        packet_count.* += 1;
    }
}

pub const time_base: av.Rational = .{ .num = 1, .den = 1000 };

/// `conformance.encode_clip_yuv`: 320x240 YUV420P frames at 10 fps.
pub const encode_clip_raw_input: Demuxer.Options = .{
    .maybe_format_name = "rawvideo",
    .format_options = &.{
        .{ .key = "video_size", .value = "320x240" },
        .{ .key = "pixel_format", .value = "yuv420p" },
        .{ .key = "framerate", .value = "10" },
    },
};

pub fn transcode(container: []const u8, demuxer_options: Demuxer.Options, options: Transcoder.Options) ![]u8 {
    var input: Io.Reader = .fixed(container);
    var demuxer: Demuxer = try .init(&input, demuxer_options);
    defer demuxer.deinit();

    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    var transcoder: Transcoder = try .init(&demuxer, &output.writer, options);
    defer transcoder.deinit();

    _ = try transcoder.run(testing.io);

    try testing.expectEqual(0, stage.live_items.load(.monotonic));
    return output.toOwnedSlice();
}
