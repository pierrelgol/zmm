//! Keeps the frames a video model looks at: the first frame of each `interval` of
//! presentation time, up to `max_frame_count`, as Qwen2-VL takes 2 frames a second.
//! Placed right after the decoder, so only kept frames get scaled, and it stops the
//! stages before it once it has all its frames.
//! shortcut: the decoder still decodes every frame in between; skip non-reference frames
//! or seek between keyframes once sparse sampling of long videos shows up as slow.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Decoder = @import("Decoder.zig");

const Demuxer = media.Demuxer;
const stage = media.stage;

const Sampler = @This();

options: Options,
kept_count: usize,
/// The interval the next kept frame must reach, counted from time zero.
next_interval_index: i64,

pub const Error = av.Error || Io.Cancelable;

pub const Options = struct {
    /// Seconds between kept frames, such as 1/2 for 2 frames a second.
    interval: av.Rational,
    max_frame_count: usize,
};

pub fn init(options: Options) Sampler {
    std.debug.assert(options.interval.num > 0 and options.interval.den > 0);
    std.debug.assert(options.max_frame_count > 0);

    return .{
        .options = options,
        .kept_count = 0,
        .next_interval_index = std.math.minInt(i64),
    };
}

/// Sends the frames to keep from `input` to `output`, with their `pts`, and frees the
/// rest. Returns once it has `max_frame_count` frames, or early when the next stage stops.
pub fn run(self: *Sampler, io: Io, input: *stage.FrameQueue, output: *stage.FrameQueue) Error!void {
    defer output.close(io);
    defer stage.closeInput(io, input);

    while (!self.isFull()) {
        const frame = try stage.receive(*av.Frame, io, input) orelse return;
        if (!try self.keeps(frame)) {
            stage.free(frame);
            continue;
        }

        if (!try stage.send(io, output, frame)) {
            return;
        }
    }
}

/// Whether to keep `frame`, counting it if so: the first frame of each interval,
/// until the sampler is full. Frames without a timestamp have no place in time.
pub fn keeps(self: *Sampler, frame: *const av.Frame) av.Error!bool {
    if (self.isFull() or frame.pts == av.NOPTS_VALUE) {
        return false;
    }

    const interval = self.options.interval;
    const interval_index = try av.Rounding.rescale_rnd(
        frame.pts,
        @as(i64, frame.time_base.num) * interval.den,
        @as(i64, frame.time_base.den) * interval.num,
        .DOWN,
    );
    if (interval_index < self.next_interval_index) {
        return false;
    }

    self.next_interval_index = interval_index + 1;
    self.kept_count += 1;
    return true;
}

pub fn isFull(self: *const Sampler) bool {
    return self.kept_count == self.options.max_frame_count;
}

test "keeps two frames a second until it has enough, then stops the decoding" {
    const times = try sampledTimes(conformance.earth_mp4, .{ .interval = .{ .num = 1, .den = 2 }, .max_frame_count = 8 });
    defer testing.allocator.free(times);

    try testing.expectEqual(8, times.len);
    for (times[0 .. times.len - 1], times[1..]) |time, next_time| {
        try testing.expectApproxEqAbs(0.5, next_time - time, 1.0 / 30.0);
    }
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "a clip shorter than the frames asked for gives one frame per interval" {
    const times = try sampledTimes(conformance.earth_mp4, .{ .interval = .{ .num = 10, .den = 1 }, .max_frame_count = 100 });
    defer testing.allocator.free(times);

    // 901 frames at 30 fps: the last one starts the fourth interval, at 30 s.
    try testing.expectEqual(4, times.len);
    for (times, 0..) |time, interval_index| {
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(interval_index * 10)), time, 1.0 / 30.0);
    }
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

/// The presentation time in seconds of each frame the sampler keeps.
fn sampledTimes(container: []const u8, options: Options) ![]f64 {
    const io = testing.io;

    var memory: Demuxer.Memory = .init(container);
    var demuxer: Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const stream_index = try demuxer.bestStream(.VIDEO);

    var decoder: Decoder = try .init(.{ .stream = demuxer.stream(stream_index), .threading = .default });
    defer decoder.deinit();

    var sampler: Sampler = .init(options);

    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);
    var frame_buffer: [4]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);
    var sampled_buffer: [4]*av.Frame = undefined;
    var sampled: stage.FrameQueue = .init(&sampled_buffer);

    var demuxer_outputs: [16]?*stage.PacketQueue = @splat(null);
    demuxer_outputs[stream_index] = &packets;

    var demuxing = try io.concurrent(Demuxer.run, .{ &demuxer, io, demuxer_outputs[0 .. stream_index + 1] });
    var decoding = try io.concurrent(Decoder.run, .{ &decoder, io, &packets, &frames });
    var sampling = try io.concurrent(run, .{ &sampler, io, &frames, &sampled });

    var times: std.ArrayList(f64) = .empty;
    errdefer times.deinit(testing.allocator);

    const collect_result = collectTimes(io, &sampled, &times);
    const sample_result = sampling.await(io);
    const decode_result = decoding.await(io);
    const demux_result = demuxing.await(io);
    try demux_result;
    try decode_result;
    try sample_result;
    try collect_result;

    return times.toOwnedSlice(testing.allocator);
}

fn collectTimes(io: Io, sampled: *stage.FrameQueue, times: *std.ArrayList(f64)) !void {
    defer stage.closeInput(io, sampled);

    while (try stage.receive(*av.Frame, io, sampled)) |frame| {
        defer stage.free(frame);
        try times.append(testing.allocator, @as(f64, @floatFromInt(frame.pts)) * frame.time_base.q2d());
    }
}
