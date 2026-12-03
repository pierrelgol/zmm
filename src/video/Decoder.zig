//! Decodes video packets into frames.

const std = @import("std");
const builtin = @import("builtin");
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

/// Decodes on the CPU.
pub fn init(options: Options) InitError!Decoder {
    return .{
        .options = options,
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading, null),
    };
}

/// Decodes on the platform's video hardware (VideoToolbox on macOS, NVDEC on Linux) when
/// there is one and it supports the stream, otherwise on the CPU. Frames still arrive in
/// memory, but in the hardware's pixel format (NV12 rather than YUV420P, say).
pub fn initAccelerated(options: Options) InitError!Decoder {
    var maybe_hardware_device = openPlatformDevice();
    defer av.av_buffer_unref(&maybe_hardware_device);

    return .{
        .options = options,
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading, maybe_hardware_device),
    };
}

/// Whether frames are decoded on a hardware device.
pub fn isAccelerated(self: *const Decoder) bool {
    return self.codec_context.hw_device_ctx != null;
}

/// Null when the machine has no such device, as on a Linux host without an NVIDIA GPU.
fn openPlatformDevice() ?*av.BufferRef {
    const device_type = platformDeviceType() orelse return null;
    return device_type.create_device() catch null;
}

fn platformDeviceType() ?av.HWDeviceType {
    return switch (builtin.os.tag) {
        .macos => .VIDEOTOOLBOX,
        .linux => .CUDA,
        else => null,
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

test "accelerated decoding gives the reference picture in the hardware's format" {
    var maybe_hardware_device = openPlatformDevice();
    defer av.av_buffer_unref(&maybe_hardware_device);
    if (maybe_hardware_device == null) {
        return error.SkipZigTest;
    }

    // VideoToolbox refuses frames as small as testsrc2's 64x48.
    const frame = try video_testing.decoding.firstWith(conformance.earth_mp4, initAccelerated);
    defer stage.free(frame);
    const reference = try video_testing.decoding.first(conformance.earth_mp4);
    defer stage.free(reference);

    // H.264 decoding is exact, so the hardware's luma plane matches the CPU's byte for byte.
    try testing.expectEqual(av.PixelFormat.NV12, frame.format.pixel);
    try testing.expectEqual(reference.width, frame.width);
    try testing.expectEqual(reference.height, frame.height);
    const width: usize = @intCast(frame.width);
    for (0..@intCast(frame.height)) |row| {
        const row_start = row * @as(usize, @intCast(frame.linesize[0]));
        const reference_row_start = row * @as(usize, @intCast(reference.linesize[0]));
        try testing.expectEqualSlices(u8, reference.data[0][reference_row_start..][0..width], frame.data[0][row_start..][0..width]);
    }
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
