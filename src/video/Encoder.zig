const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

const converter = @import("converter");
const conformance = @import("conformance");

const stage = media.stage;
const video_testing = @import("testing.zig");

const Encoder = @This();

options: Options,
codec_context: *av.Codec.Context,
parameters: *av.Codec.Parameters,

pub const Error = media.codec.EncodeError;

pub const Options = struct {
    /// Codec, frame size, pixel format and frame rate of the frames to encode.
    /// A zero bit rate keeps the codec's default.
    stream: media.Stream,
    threading: media.Threading,
    /// Fails `init` with `error.OptionNotFound` when the encoder does not know one.
    codec_options: []const media.Option,
    /// Frames between keyframes; 0 keeps the codec's default.
    keyframe_interval: u32,
    /// Puts the codec headers (H.264's SPS and PPS) in `stream().maybe_parameters`
    /// instead of the first packet. Set it to `Muxer.needsGlobalHeader`.
    global_header: bool,
};

pub const InitError = av.Error || error{ FrameSizeUnknown, FrameRateUnknown };

pub fn init(options: Options) InitError!Encoder {
    const identity = options.stream;
    if (identity.width == 0 or identity.height == 0) {
        return error.FrameSizeUnknown;
    }
    if (identity.frame_rate.num <= 0 or identity.frame_rate.den <= 0) {
        return error.FrameRateUnknown;
    }

    // A platform's hardware encoders are compiled in for every GPU vendor it may have,
    // so the first encoder that opens on this machine is the one used.
    var maybe_last_error: ?InitError = null;
    var iterator: ?*av.Codec.Iterator = null;
    while (av.Codec.iterate(&iterator)) |codec| {
        if (codec.id != identity.codec_id or !codec.is_encoder()) {
            continue;
        }

        return initWith(codec, options) catch |err| {
            maybe_last_error = err;
            continue;
        };
    }

    return maybe_last_error orelse error.EncoderNotFound;
}

fn initWith(codec: *const av.Codec, options: Options) InitError!Encoder {
    const identity = options.stream;

    const codec_context = try av.Codec.Context.alloc(codec);
    errdefer codec_context.free();

    options.threading.apply(codec_context);
    codec_context.width = @intCast(identity.width);
    codec_context.height = @intCast(identity.height);
    codec_context.pix_fmt = media.codec.supportedPixelFormat(try codec.supported_config(av.PixelFormat, .PIX_FORMAT), identity.pixel_format);
    // The input's time base keeps variable frame rate timestamps exact; the frame rate only guides rate control.
    codec_context.time_base = identity.time_base;
    codec_context.framerate = identity.frame_rate;
    if (options.keyframe_interval > 0) {
        codec_context.gop_size = @intCast(options.keyframe_interval);
    }
    codec_context.bit_rate = @intCast(identity.bit_rate);
    media.codec.setGlobalHeader(codec_context, options.global_header);

    try media.codec.open(codec_context, codec, options.codec_options);

    const parameters = try av.Codec.Parameters.alloc();
    errdefer parameters.free();

    try parameters.from_context(codec_context);

    return .{
        .options = options,
        .codec_context = codec_context,
        .parameters = parameters,
    };
}

pub fn deinit(self: *Encoder) void {
    self.parameters.free();
    self.codec_context.free();
}

/// Pixel format the frames must have: the requested one when the encoder takes it,
/// otherwise the encoder's preferred one.
pub fn pixelFormat(self: *const Encoder) av.PixelFormat {
    return self.codec_context.pix_fmt;
}

/// Identity of the encoded stream, to give to `Muxer.addStream`. Valid while the encoder lives.
pub fn stream(self: *const Encoder) media.Stream {
    var identity = self.options.stream;
    identity.pixel_format = self.codec_context.pix_fmt;
    identity.time_base = self.codec_context.time_base;
    identity.maybe_parameters = self.parameters;
    return identity;
}

/// Encodes the frames of `input` into packets sent to `output`, in `stream().time_base`.
/// Returns early when the next stage stops.
pub fn run(self: *Encoder, io: Io, input: *stage.FrameQueue, output: *stage.PacketQueue) Error!void {
    return media.codec.encode(io, self.codec_context, input, output);
}

/// Frames held in one buffer, as a video generation model returns them.
pub const Frames = struct {
    /// Each frame's planes one after another, rows without padding, like `ffmpeg -f rawvideo`.
    bytes: []const u8,
    width: u32,
    height: u32,
    pixel_format: av.PixelFormat,
    frame_rate: av.Rational,
};

pub const EncodeAllError = InitError || Error || media.Muxer.Error || converter.Pixel.Error ||
    Io.ConcurrentError || error{ MissingCodecParameters, TooManyStreams, PartialFrame };

/// Encodes `frames` as `codec_id` into `muxer`, which must have no stream yet, and
/// finishes the file: a generated clip as H.264 in MP4, say, into memory or a stream.
/// Frames are read in place and converted to the encoder's pixel format on the way;
/// `frames.bytes` is only read, and only until the call returns.
pub fn encodeAll(io: Io, frames: Frames, codec_id: av.Codec.ID, codec_options: []const media.Option, muxer: *media.Muxer) EncodeAllError!void {
    var encoder: Encoder = try .init(.{
        .stream = .{
            .media_type = .VIDEO,
            .codec_id = codec_id,
            .width = frames.width,
            .height = frames.height,
            .pixel_format = frames.pixel_format,
            .frame_rate = frames.frame_rate,
            .sample_rate = 0,
            .channel_count = 0,
            .sample_format = .NONE,
            .time_base = .{ .num = frames.frame_rate.den, .den = frames.frame_rate.num },
            .bit_rate = 0,
            .maybe_parameters = null,
        },
        .threading = .default,
        .codec_options = codec_options,
        .keyframe_interval = 0,
        .global_header = muxer.needsGlobalHeader(),
    });
    defer encoder.deinit();

    _ = try muxer.addStream(encoder.stream());
    try muxer.writeHeader(&.{});

    var pixel_converter: converter.Pixel = try .init(.{
        .width = frames.width,
        .height = frames.height,
        .pixel_format = encoder.pixelFormat(),
    });
    defer pixel_converter.deinit();

    var frame_buffer: [4]*av.Frame = undefined;
    var converted_frames: stage.FrameQueue = .init(&frame_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var feeding = try io.concurrent(feedFrames, .{ io, frames, &pixel_converter, &converted_frames });
    var encoding = try io.concurrent(run, .{ &encoder, io, &converted_frames, &packets });

    const mux_result = muxer.run(io, &.{&packets});
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try mux_result;
}

/// Wraps each frame of `frames` without copying it, then converts it; a frame already in
/// the encoder's format goes to the encoder as it is, which copies what it must keep.
fn feedFrames(io: Io, frames: Frames, pixel_converter: *converter.Pixel, output: *stage.FrameQueue) (converter.Pixel.Error || error{PartialFrame})!void {
    defer output.close(io);

    const width: c_int = @intCast(frames.width);
    const height: c_int = @intCast(frames.height);
    const linesizes = try av.image.fill_linesizes(frames.pixel_format, width);
    var plane_linesizes: [4]isize = undefined;
    for (&plane_linesizes, linesizes) |*plane_linesize, linesize| {
        plane_linesize.* = linesize;
    }
    const plane_sizes = try av.image.fill_plane_sizes(frames.pixel_format, height, plane_linesizes);

    var frame_size: usize = 0;
    for (plane_sizes) |plane_size| {
        frame_size += plane_size;
    }
    if (frame_size == 0 or frames.bytes.len % frame_size != 0) {
        return error.PartialFrame;
    }

    for (0..frames.bytes.len / frame_size) |frame_index| {
        const frame = try stage.allocFrame();
        frame.width = width;
        frame.height = height;
        frame.format = .{ .pixel = frames.pixel_format };
        frame.pts = @intCast(frame_index);
        frame.time_base = .{ .num = frames.frame_rate.den, .den = frames.frame_rate.num };

        var plane_start = frame_index * frame_size;
        for (plane_sizes, linesizes, 0..) |plane_size, linesize, plane_index| {
            if (plane_size == 0) {
                break;
            }
            frame.data[plane_index] = @constCast(frames.bytes[plane_start..].ptr);
            frame.linesize[plane_index] = linesize;
            plane_start += plane_size;
        }

        const converted = try pixel_converter.convert(frame);
        if (!try stage.send(io, output, converted)) {
            return;
        }
    }
}

test "a generated clip comes out as h264 in mp4, and reads back" {
    try video_testing.requireH264Encoder();

    var container: media.Muxer.Memory = .init(testing.allocator);
    defer container.deinit();
    {
        var muxer: media.Muxer = try .initMemory(&container, "mp4");
        defer muxer.deinit();
        try encodeAll(testing.io, .{
            .bytes = conformance.encode_clip_yuv,
            .width = conformance.encode_clip_width,
            .height = conformance.encode_clip_height,
            .pixel_format = .YUV420P,
            .frame_rate = .{ .num = 10, .den = 1 },
        }, .H264, &.{}, &muxer);
    }

    const decoded = try video_testing.decoding.toBytes(container.written(), .default);
    defer testing.allocator.free(decoded);
    try testing.expectEqual(conformance.encode_clip_yuv.len, decoded.len);

    // Lossy, so the decoded luma only stays close to the original's.
    var difference_sum: u64 = 0;
    const luma_size = conformance.encode_clip_width * conformance.encode_clip_height;
    for (0..conformance.encode_clip_yuv.len / conformance.encode_clip_frame_size) |frame_index| {
        const luma_start = frame_index * conformance.encode_clip_frame_size;
        for (conformance.encode_clip_yuv[luma_start..][0..luma_size], decoded[luma_start..][0..luma_size]) |original, round_tripped| {
            difference_sum += @abs(@as(i16, original) - @as(i16, round_tripped));
        }
    }
    const frame_count = conformance.encode_clip_yuv.len / conformance.encode_clip_frame_size;
    try testing.expect(difference_sum / (luma_size * frame_count) < 8);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "rgb frames, as models return them, convert on the way" {
    try video_testing.requireH264Encoder();

    const width = conformance.encode_clip_width;
    const height = conformance.encode_clip_height;
    const gray: [width * height * 3 * 4]u8 = @splat(128);

    var container: media.Muxer.Memory = .init(testing.allocator);
    defer container.deinit();
    {
        var muxer: media.Muxer = try .initMemory(&container, "mp4");
        defer muxer.deinit();
        try encodeAll(testing.io, .{ .bytes = &gray, .width = width, .height = height, .pixel_format = .RGB24, .frame_rate = .{ .num = 10, .den = 1 } }, .H264, &.{}, &muxer);
    }

    const decoded = try video_testing.decoding.toBytes(container.written(), .default);
    defer testing.allocator.free(decoded);
    try testing.expectEqual(4 * conformance.encode_clip_frame_size, decoded.len);
    // Limited-range BT.601 maps RGB 128 to luma 126.
    try testing.expectApproxEqAbs(@as(f32, 126), @as(f32, @floatFromInt(decoded[width * height / 2])), 3);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "frames cut midway are an error" {
    var container: media.Muxer.Memory = .init(testing.allocator);
    defer container.deinit();
    var muxer: media.Muxer = try .initMemory(&container, "matroska");
    defer muxer.deinit();

    try testing.expectError(error.PartialFrame, encodeAll(testing.io, .{
        .bytes = conformance.encode_clip_yuv[0 .. conformance.encode_clip_frame_size + 1],
        .width = conformance.encode_clip_width,
        .height = conformance.encode_clip_height,
        .pixel_format = .YUV420P,
        .frame_rate = .{ .num = 10, .den = 1 },
    }, .PNG, &.{}, &muxer));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "h264 takes yuv420p frames" {
    try video_testing.requireH264Encoder();

    var encoder: Encoder = try .init(.{
        .stream = video_testing.encodeClipStream(.H264),
        .threading = .default,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .global_header = false,
    });
    defer encoder.deinit();

    try testing.expectEqual(av.PixelFormat.YUV420P, encoder.pixelFormat());
}

test "global header moves the parameter sets out of the packets" {
    try video_testing.requireH264Encoder();

    var encoder: Encoder = try .init(.{
        .stream = video_testing.encodeClipStream(.H264),
        .threading = .default,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .global_header = true,
    });
    defer encoder.deinit();

    const parameters = encoder.stream().maybe_parameters orelse return error.TestExpectedParameters;
    try testing.expect(parameters.extradata_size > 0);
}

test "unknown options are rejected" {
    try video_testing.requireH264Encoder();

    try testing.expectError(error.OptionNotFound, Encoder.init(.{
        .stream = video_testing.encodeClipStream(.H264),
        .threading = .default,
        .codec_options = &.{.{ .key = "no_such_option", .value = "1" }},
        .keyframe_interval = 0,
        .global_header = false,
    }));
}

test "known options are applied" {
    try video_testing.requireH264Encoder();

    var encoder: Encoder = try .init(.{
        .stream = video_testing.encodeClipStream(.H264),
        .threading = .default,
        .codec_options = &.{.{ .key = "profile", .value = "main" }},
        .keyframe_interval = 0,
        .global_header = false,
    });
    defer encoder.deinit();
}

test "variable frame rate timestamps survive encoding" {
    try video_testing.requireH264Encoder();

    var identity = video_testing.encodeClipStream(.H264);
    identity.time_base = video_testing.time_base;

    const frame_pts = [_]i64{ 0, 40, 130, 135, 400, 1000 };
    var packets_out: [16]video_testing.EncodedPacket = undefined;
    const packets = try video_testing.encode(.{
        .stream = identity,
        .threading = .default,
        .codec_options = &.{},
        .keyframe_interval = 0,
        .global_header = false,
    }, &frame_pts, &packets_out);

    try testing.expectEqual(frame_pts.len, packets.len);

    // B-frames reorder packets into decode order, so only the set of timestamps is compared.
    var packet_pts: [frame_pts.len]i64 = undefined;
    for (packets, &packet_pts) |packet, *pts| {
        pts.* = packet.pts;
    }
    std.mem.sort(i64, &packet_pts, {}, std.sort.asc(i64));

    try testing.expectEqualSlices(i64, &frame_pts, &packet_pts);
}

test "keyframe interval sets how often keyframes come" {
    try video_testing.requireH264Encoder();

    var identity = video_testing.encodeClipStream(.H264);
    identity.time_base = video_testing.time_base;

    var frame_pts: [12]i64 = undefined;
    for (&frame_pts, 0..) |*pts, index| {
        pts.* = @intCast(index * 100);
    }

    var packets_out: [16]video_testing.EncodedPacket = undefined;
    const packets = try video_testing.encode(.{
        .stream = identity,
        .threading = .default,
        .codec_options = &.{},
        .keyframe_interval = 4,
        .global_header = false,
    }, &frame_pts, &packets_out);

    try testing.expectEqual(frame_pts.len, packets.len);
    for (packets, 0..) |packet, index| {
        try testing.expectEqual(index % 4 == 0, packet.key_frame);
    }
}
