const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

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
    codec_context.pix_fmt = media.codec.supportedFormat(av.PixelFormat, try codec.supported_config(av.PixelFormat, .PIX_FORMAT), identity.pixel_format);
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
