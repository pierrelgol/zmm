//! Decodes video packets into frames.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const converter = @import("converter");
const testing = std.testing;
const conformance = @import("conformance");

const stage = media.stage;
const video_testing = @import("testing.zig");
const raw = @import("raw.zig");

const Decoder = @This();

options: Options,
codec_context: *av.Codec.Context,
frame_location: media.codec.FrameLocation,
maybe_cpu_fallback: ?media.codec.CpuFallback,

pub const Error = media.codec.DecodeError;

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
        .frame_location = .memory,
        .maybe_cpu_fallback = null,
    };
}

/// Decodes on `device` when it supports the stream, otherwise on the CPU, as dav1d's AV1.
/// Decoders may share one device. Frames decoded on it come in the hardware's pixel
/// format once in memory (NV12 rather than YUV420P, say).
pub fn initOnDevice(options: Options, device: *const media.HardwareDevice, frame_location: media.codec.FrameLocation) InitError!Decoder {
    return .{
        .options = options,
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading, device),
        .frame_location = frame_location,
        .maybe_cpu_fallback = .{ .stream = options.stream, .threading = options.threading },
    };
}

/// Decodes on the platform's video hardware when there is one and it supports the
/// stream, otherwise on the CPU; frames arrive in memory.
pub fn initAccelerated(options: Options) InitError!Decoder {
    var device = media.HardwareDevice.initPlatform() orelse return init(options);
    defer device.deinit();

    return initOnDevice(options, &device, .memory);
}

pub fn deinit(self: *Decoder) void {
    self.codec_context.free();
}

/// Decodes the packets of `input` into frames sent to `output`, with `pts` in the
/// stream's time base. Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, &self.codec_context, self.maybe_cpu_fallback, self.options.stream.time_base, self.frame_location, input, output);
}

test "accelerated decoding gives the reference picture in the hardware's format" {
    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    device.deinit();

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

test "decoders sharing one device decode at the same time" {
    const io = testing.io;

    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    defer device.deinit();

    var first_decoding = try io.concurrent(expectDecodedOnDevice, .{&device});
    var second_decoding = try io.concurrent(expectDecodedOnDevice, .{&device});
    const first_result = first_decoding.await(io);
    const second_result = second_decoding.await(io);
    try first_result;
    try second_result;
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "frames left on the device stay there, all at once, and copy back to the memory ones" {
    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    defer device.deinit();

    var device_frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&device_frames);
    try decodeAll(conformance.index_at_end_mp4, &device, .device, &device_frames);

    var memory_frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&memory_frames);
    try decodeAll(conformance.index_at_end_mp4, &device, .memory, &memory_frames);

    try testing.expectEqual(conformance.index_at_end_frame_count, device_frames.items.len);
    try testing.expectEqual(device_frames.items.len, memory_frames.items.len);
    for (device_frames.items) |frame| {
        try testing.expect(frame.hw_frames_ctx != null);
    }

    var discarded: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.FFmpegInvalid, raw.writeFrame(&discarded.writer, device_frames.items[0]));

    var pixel_converter: converter.Pixel = try .init(.{ .width = 64, .height = 48, .pixel_format = .RGB24 });
    defer pixel_converter.deinit();
    const scaled_from_device = try pixel_converter.convert(device_frames.orderedRemove(1));
    defer stage.free(scaled_from_device);
    const scaled_from_memory = try pixel_converter.convert(memory_frames.orderedRemove(1));
    defer stage.free(scaled_from_memory);
    try testing.expectEqualSlices(u8, scaled_from_memory.data[0][0 .. 48 * @as(usize, @intCast(scaled_from_memory.linesize[0]))], scaled_from_device.data[0][0 .. 48 * @as(usize, @intCast(scaled_from_device.linesize[0]))]);

    const copied = try media.codec.toMemory(device_frames.orderedRemove(0));
    defer stage.free(copied);
    const reference = memory_frames.items[0];
    try testing.expectEqual(reference.format.pixel, copied.format.pixel);
    const width: usize = @intCast(copied.width);
    for (0..@intCast(copied.height)) |row| {
        const row_start = row * @as(usize, @intCast(copied.linesize[0]));
        const reference_row_start = row * @as(usize, @intCast(reference.linesize[0]));
        try testing.expectEqualSlices(u8, reference.data[0][reference_row_start..][0..width], copied.data[0][row_start..][0..width]);
    }
}

test "a stream the device cannot decode falls back to the cpu, in memory" {
    // The zig build's ffmpeg has no dav1d to fall back to.
    const decoder = try av.Codec.find_decoder(.AV1);
    if (!std.mem.eql(u8, std.mem.span(decoder.name), "libdav1d")) {
        return error.SkipZigTest;
    }
    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    defer device.deinit();

    var frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&frames);
    try decodeAll(conformance.sample_av1_444_mp4, &device, .device, &frames);

    var hash_buffer: [64 * 1024]u8 = undefined;
    var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
    for (frames.items) |frame| {
        try testing.expectEqual(null, frame.hw_frames_ctx);
        try raw.writeFrame(&hashing.writer, frame);
    }
    try hashing.writer.flush();

    const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
    try testing.expectEqualStrings(conformance.sample_av1_444_sha256, &digest);
}

test "av1 the hardware refuses when it starts falls back to dav1d's pictures" {
    // The zig build's ffmpeg has no dav1d to fall back to.
    const decoder = try av.Codec.find_decoder(.AV1);
    if (!std.mem.eql(u8, std.mem.span(decoder.name), "libdav1d")) {
        return error.SkipZigTest;
    }
    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    defer device.deinit();

    var frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&frames);
    try decodeAll(conformance.sample_av1_64x48_mp4, &device, .memory, &frames);

    // Whichever decodes it, the pictures are dav1d's once planar.
    var pixel_converter: converter.Pixel = try .init(.{ .width = 64, .height = 48, .pixel_format = .YUV420P });
    defer pixel_converter.deinit();

    var hash_buffer: [64 * 1024]u8 = undefined;
    var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
    while (frames.items.len > 0) {
        const planar = try pixel_converter.convert(frames.orderedRemove(0));
        defer stage.free(planar);
        try raw.writeFrame(&hashing.writer, planar);
    }
    try hashing.writer.flush();

    const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
    try testing.expectEqualStrings(conformance.sample_av1_64x48_sha256, &digest);
}

test "av1 decodes on a device that decodes it, to dav1d's pictures" {
    var device = media.HardwareDevice.initPlatform() orelse return error.SkipZigTest;
    defer device.deinit();

    const sample = conformance.av1_samples[0];
    var frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&frames);
    try decodeAll(sample.bytes, &device, .device, &frames);

    // Hardware without AV1, as Apple M1 and M2 or NVIDIA before the RTX 30 series, takes
    // the fallback the test above checks.
    if (frames.items.len == 0 or frames.items[0].hw_frames_ctx == null) {
        return error.SkipZigTest;
    }

    var pixel_converter: converter.Pixel = try .init(.{ .width = 320, .height = 240, .pixel_format = .YUV420P });
    defer pixel_converter.deinit();

    var hash_buffer: [64 * 1024]u8 = undefined;
    var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
    while (frames.items.len > 0) {
        const device_frame = frames.orderedRemove(0);
        try testing.expect(device_frame.hw_frames_ctx != null);

        // AV1 decoding is exact, and NV12 to YUV420P only moves samples, so the
        // hardware's pictures hash as dav1d's do.
        const planar = try pixel_converter.convert(device_frame);
        defer stage.free(planar);
        try raw.writeFrame(&hashing.writer, planar);
    }
    try hashing.writer.flush();

    const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
    try testing.expectEqualStrings(sample.decoded_sha256, &digest);
}

fn expectDecodedOnDevice(device: *const media.HardwareDevice) !void {
    var frames: std.ArrayList(*av.Frame) = .empty;
    defer freeAll(&frames);
    try decodeAll(conformance.index_at_end_mp4, device, .memory, &frames);

    try testing.expectEqual(conformance.index_at_end_frame_count, frames.items.len);
    for (frames.items) |frame| {
        try testing.expectEqual(av.PixelFormat.NV12, frame.format.pixel);
    }
}

/// Every frame of the best video stream of `container`, decoded on `device`, all held at once.
fn decodeAll(container: []const u8, device: *const media.HardwareDevice, frame_location: media.codec.FrameLocation, frames_out: *std.ArrayList(*av.Frame)) !void {
    const io = testing.io;

    var memory: media.Demuxer.Memory = .init(container);
    var demuxer: media.Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const stream_index = try demuxer.bestStream(.VIDEO);

    var decoder: Decoder = try .initOnDevice(.{ .stream = demuxer.stream(stream_index), .threading = .default }, device, frame_location);
    defer decoder.deinit();

    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);
    var frame_buffer: [4]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);

    var demuxer_outputs: [16]?*stage.PacketQueue = @splat(null);
    demuxer_outputs[stream_index] = &packets;

    var demuxing = try io.concurrent(media.Demuxer.run, .{ &demuxer, io, demuxer_outputs[0 .. stream_index + 1] });
    var decoding = try io.concurrent(run, .{ &decoder, io, &packets, &frames });

    const collect_result = collectFrames(io, &frames, frames_out);
    const decode_result = decoding.await(io);
    const demux_result = demuxing.await(io);
    try demux_result;
    try decode_result;
    try collect_result;
}

fn collectFrames(io: Io, frames: *stage.FrameQueue, frames_out: *std.ArrayList(*av.Frame)) !void {
    defer stage.closeInput(io, frames);

    while (try stage.receive(*av.Frame, io, frames)) |frame| {
        errdefer stage.free(frame);
        try frames_out.append(testing.allocator, frame);
    }
}

fn freeAll(frames: *std.ArrayList(*av.Frame)) void {
    for (frames.items) |frame| {
        stage.free(frame);
    }
    frames.deinit(testing.allocator);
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
