//! Converts audio frames to one sample format, sample rate and channel count, as an encoder needs them.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

const stage = media.stage;
const converter_testing = @import("testing.zig");

const Sample = @This();

target: Format,
swr_context: *av.swr.Context,
/// Set once the first frame that needs converting has set the context up.
maybe_input_sample_rate: ?u32,

pub const ConvertError = av.Error || error{FormatChanged};

pub const Error = ConvertError || Io.Cancelable;

pub const Format = struct {
    sample_rate: u32,
    channel_count: u32,
    sample_format: av.SampleFormat,
};

pub fn init(target: Format) error{OutOfMemory}!Sample {
    std.debug.assert(target.sample_rate > 0 and target.channel_count > 0);

    return .{
        .target = target,
        .swr_context = try av.swr.Context.alloc(),
        .maybe_input_sample_rate = null,
    };
}

pub fn deinit(self: *Sample) void {
    self.swr_context.free();
}

/// Sends every frame of `input` to `output` in the target format, then the samples the
/// resampler held back. Until a frame needs converting, frames already in the target
/// format pass through untouched. Returns early when the next stage stops.
pub fn run(self: *Sample, io: Io, input: *stage.FrameQueue, output: *stage.FrameQueue) Error!void {
    defer output.close(io);
    defer stage.closeInput(io, input);

    while (try stage.receive(*av.Frame, io, input)) |frame| {
        const maybe_converted = try self.convert(frame);
        const converted = maybe_converted orelse continue;
        if (!try stage.send(io, output, converted)) {
            return;
        }
    }

    if (try self.flush()) |last| {
        _ = try stage.send(io, output, last);
    }
}

/// Takes ownership of `frame` and returns it, or the converted frame that replaces it;
/// null when the resampler holds every sample back for now.
pub fn convert(self: *Sample, frame: *av.Frame) ConvertError!?*av.Frame {
    if (self.maybe_input_sample_rate == null and self.matches(frame)) {
        return frame;
    }
    defer stage.free(frame);

    // swresample gives an unspecified layout, as in a WAV without a channel mask, the
    // default one when it starts, then takes each such frame for a layout change.
    if (frame.ch_layout.order == .UNSPEC) {
        frame.ch_layout = .from_channel_count(frame.ch_layout.nb_channels);
    }

    const converted = try self.allocTarget();
    errdefer stage.free(converted);

    const input_sample_rate = try self.configure(converted, frame);
    const next_pts = self.swr_context.next_pts(self.inputPts(frame, input_sample_rate));
    try self.convertFrame(converted, frame);

    return self.stamped(converted, next_pts, input_sample_rate);
}

/// The samples the resampler still holds, or null when there are none.
pub fn flush(self: *Sample) ConvertError!?*av.Frame {
    const input_sample_rate = self.maybe_input_sample_rate orelse return null;

    const converted = try self.allocTarget();
    errdefer stage.free(converted);

    const next_pts = self.swr_context.next_pts(std.math.minInt(i64));
    try self.convertFrame(converted, null);

    return self.stamped(converted, next_pts, input_sample_rate);
}

/// swresample holds to the input format of the first frame; a stream that changes it
/// midway, as a crafted upload can, fails instead of converting with stale settings.
fn convertFrame(self: *Sample, converted: *av.Frame, maybe_frame: ?*const av.Frame) ConvertError!void {
    const result = av.swr_convert_frame(self.swr_context, converted, maybe_frame);
    if (result == @backingInt(av.ERROR.INPUT_CHANGED) or result == @backingInt(av.ERROR.OUTPUT_CHANGED)) {
        return error.FormatChanged;
    }

    _ = try av.wrap(result);
}

fn allocTarget(self: *const Sample) av.Error!*av.Frame {
    const frame = try stage.allocFrame();

    frame.format = .{ .sample = self.target.sample_format };
    frame.sample_rate = @intCast(self.target.sample_rate);
    frame.ch_layout = .from_channel_count(@intCast(self.target.channel_count));
    return frame;
}

/// Sets the resampler up from the first frame that needs it; later frames must match that one.
fn configure(self: *Sample, converted: *const av.Frame, frame: *const av.Frame) av.Error!u32 {
    if (self.maybe_input_sample_rate) |input_sample_rate| {
        return input_sample_rate;
    }

    try self.swr_context.config_frame(converted, frame);
    try self.swr_context.init();

    const input_sample_rate: u32 = @intCast(frame.sample_rate);
    self.maybe_input_sample_rate = input_sample_rate;
    return input_sample_rate;
}

/// `frame.pts` in `1 / (input_rate * output_rate)`, the unit the resampler counts in.
fn inputPts(self: *const Sample, frame: *const av.Frame, input_sample_rate: u32) i64 {
    if (frame.pts == av.NOPTS_VALUE) {
        return std.math.minInt(i64);
    }

    // The product of the two rates overflows a rational's denominator, so scale in two steps.
    const input_time_base: av.Rational = .{ .num = 1, .den = @intCast(input_sample_rate) };
    const target_sample_rate: i64 = self.target.sample_rate;
    return av.Rational.rescale_q(frame.pts, frame.time_base, input_time_base) * target_sample_rate;
}

/// Stamps `converted` in `1 / output_rate`, or frees it and returns null when it holds no samples.
fn stamped(self: *const Sample, converted: *av.Frame, next_pts: i64, input_sample_rate: u32) ?*av.Frame {
    if (converted.nb_samples == 0) {
        stage.free(converted);
        return null;
    }

    const rate: i64 = input_sample_rate;
    converted.pts = @divFloor(next_pts + @divFloor(rate, 2), rate);
    converted.time_base = .{ .num = 1, .den = @intCast(self.target.sample_rate) };
    return converted;
}

fn matches(self: *const Sample, frame: *const av.Frame) bool {
    return frame.format.sample == self.target.sample_format and
        frame.sample_rate == self.target.sample_rate and
        frame.ch_layout.nb_channels == self.target.channel_count;
}

const stereo_48k: Format = .{ .sample_rate = 48_000, .channel_count = 2, .sample_format = .FLTP };

test "frames already in the target format pass through" {
    var sample_converter: Sample = try .init(stereo_48k);
    defer sample_converter.deinit();

    const frame = try converter_testing.audioFrame(stereo_48k, 0, 1000);
    const maybe_converted = try sample_converter.convert(frame);
    const converted = maybe_converted orelse return error.TestExpectedFrame;
    defer stage.free(converted);

    try testing.expectEqual(frame, converted);
    try testing.expectEqual(null, try sample_converter.flush());
}

test "frames whose channel layout is unspecified convert one after another" {
    const mono_16k: Format = .{ .sample_rate = 16_000, .channel_count = 1, .sample_format = .FLT };

    var sample_converter: Sample = try .init(mono_16k);
    defer sample_converter.deinit();

    for (0..3) |frame_index| {
        const frame = try converter_testing.audioFrame(stereo_48k, frame_index * 1000, 1000);
        frame.ch_layout = .{ .order = .UNSPEC, .nb_channels = 2, .u = .{ .mask = 0 }, .@"opaque" = null };

        const maybe_converted = try sample_converter.convert(frame);
        const converted = maybe_converted orelse continue;
        stage.free(converted);
    }
}

test "a stream whose sample rate changes midway is an error, not a crash" {
    const mono_16k: Format = .{ .sample_rate = 16_000, .channel_count = 1, .sample_format = .FLT };

    var sample_converter: Sample = try .init(mono_16k);
    defer sample_converter.deinit();

    const maybe_first = try sample_converter.convert(try converter_testing.audioFrame(stereo_48k, 0, 1000));
    if (maybe_first) |converted| {
        stage.free(converted);
    }

    const stereo_44k: Format = .{ .sample_rate = 44_100, .channel_count = 2, .sample_format = .FLTP };
    try testing.expectError(error.FormatChanged, sample_converter.convert(try converter_testing.audioFrame(stereo_44k, 1000, 1000)));
}

test "an unspecified layout of a channel count without a default converts or fails, never crashes" {
    const mono_16k: Format = .{ .sample_rate = 16_000, .channel_count = 1, .sample_format = .FLT };

    var sample_converter: Sample = try .init(mono_16k);
    defer sample_converter.deinit();

    const frame = try converter_testing.audioFrame(stereo_48k, 0, 1000);
    frame.ch_layout = .{ .order = .UNSPEC, .nb_channels = 25, .u = .{ .mask = 0 }, .@"opaque" = null };
    if (sample_converter.convert(frame)) |maybe_converted| {
        if (maybe_converted) |converted| {
            stage.free(converted);
        }
    } else |_| {}
}

test "converts the sample format at the same rate, timing frames without timestamps" {
    const stereo_48k_s16: Format = .{ .sample_rate = 48_000, .channel_count = 2, .sample_format = .S16 };

    var sample_converter: Sample = try .init(stereo_48k_s16);
    defer sample_converter.deinit();

    var expected_pts: i64 = 0;
    for (0..4) |frame_index| {
        const frame = try converter_testing.audioFrame(stereo_48k, frame_index * 1000, 1000);
        if (frame_index == 2) {
            frame.pts = av.NOPTS_VALUE;
        }

        const maybe_converted = try sample_converter.convert(frame);
        const converted = maybe_converted orelse continue;
        defer stage.free(converted);

        try testing.expectEqual(av.SampleFormat.S16, converted.format.sample);
        try testing.expectEqual(expected_pts, converted.pts);
        expected_pts += converted.nb_samples;
    }

    try testing.expectEqual(4000, expected_pts);
}

test "resamples to the target rate, format and channels, with continuous timestamps" {
    const mono_44k: Format = .{ .sample_rate = 44_100, .channel_count = 1, .sample_format = .S16 };

    var sample_converter: Sample = try .init(mono_44k);
    defer sample_converter.deinit();

    var sample_count: i64 = 0;
    var expected_pts: i64 = 0;
    for (0..10) |frame_index| {
        const frame = try converter_testing.audioFrame(stereo_48k, frame_index * 1000, 1000);
        const maybe_converted = try sample_converter.convert(frame);
        const converted = maybe_converted orelse continue;
        defer stage.free(converted);

        try testing.expectEqual(av.SampleFormat.S16, converted.format.sample);
        try testing.expectEqual(44_100, converted.sample_rate);
        try testing.expectEqual(1, converted.ch_layout.nb_channels);
        try testing.expectEqual(expected_pts, converted.pts);
        expected_pts += converted.nb_samples;
        sample_count += converted.nb_samples;
    }

    const last = (try sample_converter.flush()) orelse return error.TestExpectedFrame;
    defer stage.free(last);
    try testing.expectEqual(expected_pts, last.pts);
    sample_count += last.nb_samples;

    // 10000 samples at 48 kHz last as long as 9187.5 samples at 44.1 kHz.
    try testing.expect(@abs(sample_count - 9188) <= 1);
}
