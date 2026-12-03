//! Helpers for the tests of every package: decoding containers to raw bytes, remuxing and transcoding.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const testing = std.testing;
const conformance = @import("conformance");

const Demuxer = @import("Demuxer.zig");
const Muxer = @import("Muxer.zig");
const Option = @import("Option.zig");
const Transcoder = @import("Transcoder.zig");
const Threading = @import("Threading.zig");
const stage = @import("stage.zig");

/// Decodes the best `media_type` stream of containers with `Decoder`, writing frames with `writeFrame`.
/// `writeFrame` is a `fn (*Io.Writer, *const av.Frame) !void`, such as `raw.writeFrame`.
pub fn Decoding(comptime Decoder: type, comptime media_type: av.MediaType, comptime writeFrame: anytype) type {
    return struct {
        /// Writes every frame to `output`, stopping after `maybe_frame_limit` frames when set.
        pub fn into(container: []const u8, threading: Threading, maybe_frame_limit: ?usize, output: *Io.Writer) !void {
            const io = testing.io;

            var input: Io.Reader = .fixed(container);
            var demuxer: Demuxer = try .init(&input, .autodetect);
            defer demuxer.deinit();

            const stream_index = try demuxer.bestStream(media_type);

            var decoder: Decoder = try .init(.{ .stream = demuxer.stream(stream_index), .threading = threading });
            defer decoder.deinit();

            var packet_buffer: [4]*av.Packet = undefined;
            var packets: stage.PacketQueue = .init(&packet_buffer);
            var frame_buffer: [4]*av.Frame = undefined;
            var frames: stage.FrameQueue = .init(&frame_buffer);

            var demuxer_outputs: [16]?*stage.PacketQueue = @splat(null);
            demuxer_outputs[stream_index] = &packets;

            var demuxing = try io.concurrent(Demuxer.run, .{ &demuxer, io, demuxer_outputs[0 .. stream_index + 1] });
            var decoding = try io.concurrent(Decoder.run, .{ &decoder, io, &packets, &frames });

            const write_result = writeFrames(io, &frames, maybe_frame_limit, output, writeFrame);
            const decode_result = decoding.await(io);
            const demux_result = demuxing.await(io);
            try demux_result;
            try decode_result;
            try write_result;

            try output.flush();
            try testing.expectEqual(0, stage.live_items.load(.monotonic));
        }

        /// Every frame, packed; the caller frees the result with `testing.allocator`.
        pub fn toBytes(container: []const u8, threading: Threading) ![]u8 {
            var decoded: Io.Writer.Allocating = .init(testing.allocator);
            defer decoded.deinit();

            try into(container, threading, null, &decoded.writer);
            return decoded.toOwnedSlice();
        }

        /// The first frame; the caller frees it with `stage.free`.
        pub fn first(container: []const u8) !*av.Frame {
            const io = testing.io;

            var input: Io.Reader = .fixed(container);
            var demuxer: Demuxer = try .init(&input, .autodetect);
            defer demuxer.deinit();

            const stream_index = try demuxer.bestStream(media_type);

            var decoder: Decoder = try .init(.{ .stream = demuxer.stream(stream_index), .threading = .default });
            defer decoder.deinit();

            var packet_buffer: [2]*av.Packet = undefined;
            var packets: stage.PacketQueue = .init(&packet_buffer);
            var frame_buffer: [2]*av.Frame = undefined;
            var frames: stage.FrameQueue = .init(&frame_buffer);

            var demuxer_outputs: [16]?*stage.PacketQueue = @splat(null);
            demuxer_outputs[stream_index] = &packets;

            var demuxing = try io.concurrent(Demuxer.run, .{ &demuxer, io, demuxer_outputs[0 .. stream_index + 1] });
            var decoding = try io.concurrent(Decoder.run, .{ &decoder, io, &packets, &frames });

            const maybe_frame = stage.receive(*av.Frame, io, &frames);
            stage.closeInput(io, &frames);
            const decode_result = decoding.await(io);
            const demux_result = demuxing.await(io);

            const frame = (try maybe_frame) orelse return error.TestExpectedFrame;
            errdefer stage.free(frame);
            try demux_result;
            try decode_result;
            return frame;
        }
    };
}

/// Writes the frames of `frames` to `output` with `writeFrame`, stopping after
/// `maybe_frame_limit` frames when set.
pub fn writeFrames(io: Io, frames: *stage.FrameQueue, maybe_frame_limit: ?usize, output: *Io.Writer, comptime writeFrame: anytype) !void {
    defer stage.closeInput(io, frames);

    var frame_count: usize = 0;
    while (try stage.receive(*av.Frame, io, frames)) |frame| {
        defer stage.free(frame);
        try writeFrame(output, frame);

        frame_count += 1;
        if (frame_count == maybe_frame_limit) {
            return;
        }
    }
}

/// Average absolute difference per byte, to judge lossy codecs.
pub fn meanDifference(expected: []const u8, actual: []const u8) f64 {
    std.debug.assert(expected.len == actual.len);

    var total_difference: u64 = 0;
    for (expected, actual) |expected_byte, actual_byte| {
        total_difference += @abs(@as(i16, expected_byte) - @as(i16, actual_byte));
    }

    return @as(f64, @floatFromInt(total_difference)) / @as(f64, @floatFromInt(expected.len));
}

pub const PacketTiming = struct {
    media_type: av.MediaType,
    pts: i64,
    dts: i64,
    time_base: av.Rational,
    key_frame: bool,
};

pub fn packetTimings(container: []const u8) ![]PacketTiming {
    const io = testing.io;

    var input: Io.Reader = .fixed(container);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    var buffer: [8]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&buffer);

    var outputs: [Muxer.max_streams]?*stage.PacketQueue = @splat(&packets);
    var demuxing = try io.concurrent(Demuxer.run, .{ &demuxer, io, outputs[0..demuxer.streamCount()] });

    var timings: std.ArrayList(PacketTiming) = .empty;
    errdefer timings.deinit(testing.allocator);

    // All streams share one queue here, so it closes when the demuxer finishes, not per stream.
    const collect_result = collectTimings(io, &demuxer, &packets, &timings);
    const demux_result = demuxing.await(io);
    try demux_result;
    try collect_result;

    return timings.toOwnedSlice(testing.allocator);
}

fn collectTimings(io: Io, demuxer: *const Demuxer, packets: *stage.PacketQueue, timings: *std.ArrayList(PacketTiming)) !void {
    defer stage.closeInput(io, packets);

    while (try stage.receive(*av.Packet, io, packets)) |packet| {
        defer stage.free(packet);

        try timings.append(testing.allocator, .{
            .media_type = demuxer.stream(@intCast(packet.stream_index)).media_type,
            .pts = packet.pts,
            .dts = packet.dts,
            .time_base = packet.time_base,
            .key_frame = packet.flags & av.Packet.FLAG_KEY != 0,
        });
    }
}

pub fn remux(container: []const u8, format_name: [*:0]const u8, format_options: []const Option) ![]u8 {
    const io = testing.io;

    var input: Io.Reader = .fixed(container);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    var remuxed: Io.Writer.Allocating = .init(testing.allocator);
    defer remuxed.deinit();

    var muxer: Muxer = try .init(&remuxed.writer, format_name);
    defer muxer.deinit();

    for (0..demuxer.streamCount()) |stream_index| {
        _ = try muxer.addStream(demuxer.stream(stream_index));
    }
    try muxer.writeHeader(format_options);

    var queue_buffers: [Muxer.max_streams][256]*av.Packet = undefined;
    var queues: [Muxer.max_streams]stage.PacketQueue = undefined;
    var demuxer_outputs: [Muxer.max_streams]?*stage.PacketQueue = undefined;
    var muxer_inputs: [Muxer.max_streams]*stage.PacketQueue = undefined;
    for (&queues, &queue_buffers, &demuxer_outputs, &muxer_inputs) |*queue, *queue_buffer, *demuxer_output, *muxer_input| {
        queue.* = .init(queue_buffer);
        demuxer_output.* = queue;
        muxer_input.* = queue;
    }

    const stream_count = demuxer.streamCount();
    var demuxing = try io.concurrent(Demuxer.run, .{ &demuxer, io, demuxer_outputs[0..stream_count] });

    const mux_result = muxer.run(io, muxer_inputs[0..stream_count]);
    const demux_result = demuxing.await(io);
    try demux_result;
    try mux_result;

    return remuxed.toOwnedSlice();
}

/// 64x48 YUV420P frames at 10 fps, as the testsrc2 references are stored.
pub const testsrc2_raw_input: Demuxer.Options = .{
    .maybe_format_name = "rawvideo",
    .format_options = &.{
        .{ .key = "video_size", .value = "64x48" },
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

pub fn nextOfType(timings: []const PacketTiming, index: *usize, media_type: av.MediaType) ?PacketTiming {
    while (index.* < timings.len) {
        const timing = timings[index.*];
        index.* += 1;
        if (timing.media_type == media_type) {
            return timing;
        }
    }
    return null;
}
