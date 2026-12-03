//! What decoders and encoders of every media type share: opening a codec and the
//! loops of their stages.

const std = @import("std");
const Io = std.Io;
const av = @import("av");

const HardwareDevice = @import("HardwareDevice.zig");
const Option = @import("Option.zig");
const Stream = @import("Stream.zig");
const Threading = @import("Threading.zig");
const stage = @import("stage.zig");

const PacketQueue = stage.PacketQueue;
const FrameQueue = stage.FrameQueue;
const allocFrame = stage.allocFrame;
const allocPacket = stage.allocPacket;
const closeInput = stage.closeInput;
const free = stage.free;
const receive = stage.receive;
const send = stage.send;

pub const Error = av.Error || Io.Cancelable;

pub const EncodeError = Error || error{FrameFormatMismatch};

pub const OpenDecoderError = av.Error || error{MediaTypeMismatch};

pub const DecodeError = Error || OpenDecoderError;

/// Pictures larger than this are refused before any of them is allocated, so an upload
/// of a few bytes cannot claim gigabytes: 8192 x 8192, above a 48 MP phone photo.
pub const max_pixel_count = 8192 * 8192;

/// Where a decoder hands over frames it decoded on a hardware device.
pub const FrameLocation = enum {
    /// Copied to memory, so later stages need not know where they were decoded.
    memory,
    /// Left on the device, for `converter.Pixel`, which copies only the frames it gets,
    /// or for code that reads device memory itself.
    device,
};

/// Opens a decoder for `stream`, which must be of `media_type`.
/// With `maybe_hardware_device`, the decoder holds its own reference to it and decodes on
/// the device when it supports the stream, otherwise on the CPU.
pub fn openDecoder(stream: Stream, media_type: av.MediaType, threading: Threading, maybe_device: ?*const HardwareDevice) OpenDecoderError!*av.Codec.Context {
    if (stream.media_type != media_type) {
        return error.MediaTypeMismatch;
    }

    const codec = try findDecoder(stream.codec_id, maybe_device);

    const codec_context = try av.Codec.Context.alloc(codec);
    errdefer codec_context.free();

    if (stream.maybe_parameters) |parameters| {
        try codec_context.parameters_to_context(parameters);
    }
    codec_context.pkt_timebase = stream.time_base;
    codec_context.max_pixels = max_pixel_count;
    if (maybe_device) |device| {
        codec_context.hw_device_ctx = av.av_buffer_ref(device.buffer) orelse return error.OutOfMemory;
    }
    threading.apply(codec_context);

    try open(codec_context, codec, &.{});
    return codec_context;
}

/// The decoder that runs on `maybe_device` when one does, as ffmpeg's own AV1 decoder
/// with dav1d preferred on the CPU; otherwise the codec's preferred decoder.
fn findDecoder(codec_id: av.Codec.ID, maybe_device: ?*const HardwareDevice) av.Error!*const av.Codec {
    const device = maybe_device orelse return av.Codec.find_decoder(codec_id);

    var iterator: ?*av.Codec.Iterator = null;
    while (av.Codec.iterate(&iterator)) |codec| {
        if (codec.id == codec_id and av.av_codec_is_decoder(codec) != 0 and decodesOn(codec, device.device_type)) {
            return codec;
        }
    }

    return av.Codec.find_decoder(codec_id);
}

fn decodesOn(codec: *const av.Codec, device_type: av.HWDeviceType) bool {
    var index: usize = 0;
    while (codec.hw_config(index)) |config| : (index += 1) {
        if (config.device_type == device_type and config.methods & av.Codec.HWConfig.METHOD_HW_DEVICE_CTX != 0) {
            return true;
        }
    }

    return false;
}

/// Opens `codec_context`; fails with `error.OptionNotFound` when the codec does not know one of `options`.
pub fn open(codec_context: *av.Codec.Context, codec: *const av.Codec, options: []const Option) av.Error!void {
    var dictionary = try Option.dictionary(options);
    defer dictionary.free();

    try codec_context.open(codec, &dictionary);
    try Option.rejectUnused(dictionary);
}

/// Puts the codec headers in the codec parameters instead of the first packet, as
/// `Muxer.needsGlobalHeader` containers need.
pub fn setGlobalHeader(codec_context: *av.Codec.Context, global_header: bool) void {
    if (global_header) {
        codec_context.flags |= av.Codec.Context.FLAG_GLOBAL_HEADER;
    }
}

/// `wanted` when the codec takes it, otherwise the codec's preferred format.
/// Like `supportedFormat`, but never falls back to a hardware format such as
/// VideoToolbox's, which only frames already on the device are in.
pub fn supportedPixelFormat(supported: []const av.PixelFormat, wanted: av.PixelFormat) av.PixelFormat {
    if (supported.len == 0 or std.mem.indexOfScalar(av.PixelFormat, supported, wanted) != null) {
        return wanted;
    }

    for (supported) |pixel_format| {
        if (isInMemory(pixel_format)) {
            return pixel_format;
        }
    }

    return supported[0];
}

fn isInMemory(pixel_format: av.PixelFormat) bool {
    const descriptor = av.PixFmtDescriptor.get(pixel_format) orelse return false;
    return descriptor.flags & av.PixFmtDescriptor.FLAG_HWACCEL == 0;
}

pub fn supportedFormat(comptime Format: type, supported: []const Format, wanted: Format) Format {
    if (supported.len == 0) {
        return wanted;
    }

    if (std.mem.indexOfScalar(Format, supported, wanted) == null) {
        return supported[0];
    }

    return wanted;
}

/// The whole of a decoder stage: decodes the packets of `input` into frames sent to
/// `output`, stamped in `time_base`. Returns early when the next stage stops.
/// What reopens a decoder on the CPU when its device turns out not to decode the stream.
pub const CpuFallback = struct {
    stream: Stream,
    threading: Threading,
};

pub fn decode(io: Io, codec_context: **av.Codec.Context, maybe_cpu_fallback: ?CpuFallback, time_base: av.Rational, frame_location: FrameLocation, input: *PacketQueue, output: *FrameQueue) DecodeError!void {
    defer output.close(io);
    defer closeInput(io, input);

    while (true) {
        const maybe_packet = try receive(*av.Packet, io, input);

        // A null packet tells the decoder to flush the frames it still holds.
        try sendPacketOrFallBack(codec_context, maybe_cpu_fallback, maybe_packet);

        const next_stage_running = try sendDecodedFrames(io, codec_context.*, time_base, frame_location, output);
        if (!next_stage_running or maybe_packet == null) {
            return;
        }
    }
}

/// Like `sendPacket`, but when the device's decoder refuses the stream, as ffmpeg's AV1
/// decoder does without hardware for its profile, reopens it on the CPU and sends the
/// packet there. The refusal comes with the first packet of a coded sequence, which
/// holds the sequence header the new decoder starts from.
fn sendPacketOrFallBack(codec_context: **av.Codec.Context, maybe_cpu_fallback: ?CpuFallback, maybe_packet: ?*av.Packet) OpenDecoderError!void {
    defer {
        if (maybe_packet) |packet| {
            free(packet);
        }
    }

    codec_context.*.send_packet(maybe_packet) catch |err| {
        const cpu_fallback = maybe_cpu_fallback orelse return err;
        if (err != error.NotSupported) {
            return err;
        }

        const cpu_context = try openDecoder(cpu_fallback.stream, cpu_fallback.stream.media_type, cpu_fallback.threading, null);
        codec_context.*.free();
        codec_context.* = cpu_context;
        try cpu_context.send_packet(maybe_packet);
    };
}

/// Sends `maybe_packet` to the decoder and frees it; null flushes the frames it still holds.
pub fn sendPacket(codec_context: *av.Codec.Context, maybe_packet: ?*av.Packet) av.Error!void {
    defer {
        if (maybe_packet) |packet| {
            free(packet);
        }
    }

    try codec_context.send_packet(maybe_packet);
}

fn sendDecodedFrames(io: Io, codec_context: *av.Codec.Context, time_base: av.Rational, frame_location: FrameLocation, output: *FrameQueue) Error!bool {
    while (try receiveFrame(codec_context, time_base, frame_location)) |frame| {
        if (!try send(io, output, frame)) {
            return false;
        }
    }

    return true;
}

/// The next frame the decoder has ready, at `frame_location` and stamped with its pts
/// in `time_base`; null when it needs more packets or has none left after a flush.
/// The caller frees it with `stage.free`.
pub fn receiveFrame(codec_context: *av.Codec.Context, time_base: av.Rational, frame_location: FrameLocation) av.Error!?*av.Frame {
    const frame = try allocFrame();

    codec_context.receive_frame(frame) catch |err| {
        free(frame);
        switch (err) {
            error.WouldBlock, error.EndOfFile => {
                return null;
            },
            else => {
                return err;
            },
        }
    };

    const located_frame = try locate(frame, frame_location);
    located_frame.pts = located_frame.best_effort_timestamp;
    located_frame.time_base = time_base;
    return located_frame;
}

fn locate(frame: *av.Frame, frame_location: FrameLocation) av.Error!*av.Frame {
    return switch (frame_location) {
        .memory => toMemory(frame),
        .device => frame,
    };
}

/// Copies a frame decoded on a hardware device to memory, and returns any other frame
/// as it is; takes ownership of `frame`.
pub fn toMemory(frame: *av.Frame) av.Error!*av.Frame {
    if (frame.hw_frames_ctx == null) {
        return frame;
    }
    defer free(frame);

    const memory_frame = try allocFrame();
    errdefer free(memory_frame);

    _ = try av.wrap(av.av_hwframe_transfer_data(memory_frame, frame, 0));
    _ = try av.wrap(av.av_frame_copy_props(memory_frame, frame));
    return memory_frame;
}

/// The whole of an encoder stage for codecs that take frames as they come: encodes the
/// frames of `input` into packets sent to `output`, stamped in the encoder's time base.
/// Returns early when the next stage stops.
pub fn encode(io: Io, codec_context: *av.Codec.Context, input: *FrameQueue, output: *PacketQueue) EncodeError!void {
    std.debug.assert(codec_context.codec_type == .VIDEO);

    defer output.close(io);
    defer closeInput(io, input);

    while (true) {
        const maybe_frame = try receive(*av.Frame, io, input);

        // A null frame tells the encoder to flush the packets it still holds.
        try sendFrame(codec_context, maybe_frame);

        const next_stage_running = try sendEncodedPackets(io, codec_context, output);
        if (!next_stage_running or maybe_frame == null) {
            return;
        }
    }
}

fn sendFrame(codec_context: *av.Codec.Context, maybe_frame: ?*av.Frame) (av.Error || error{FrameFormatMismatch})!void {
    defer {
        if (maybe_frame) |frame| {
            free(frame);
        }
    }

    if (maybe_frame) |frame| {
        // A frame of another size or format, or one still on a hardware device, would
        // have the encoder read past its planes or from a device pointer.
        if (!matchesEncoder(codec_context, frame)) {
            return error.FrameFormatMismatch;
        }

        frame.pts = av.Rational.rescale_q(frame.pts, frame.time_base, codec_context.time_base);
        frame.time_base = codec_context.time_base;
        // Decoders mark their keyframes; without this the encoder would copy that choice.
        frame.pict_type = .NONE;
    }

    try codec_context.send_frame(maybe_frame);
}

/// Sends every packet the encoder has ready, stamped in its time base. Returns false
/// when the next stage has stopped.
fn matchesEncoder(codec_context: *const av.Codec.Context, frame: *const av.Frame) bool {
    return frame.format.pixel == codec_context.pix_fmt and
        frame.width == codec_context.width and
        frame.height == codec_context.height;
}

pub fn sendEncodedPackets(io: Io, codec_context: *av.Codec.Context, output: *PacketQueue) Error!bool {
    while (true) {
        const packet = try allocPacket();

        codec_context.receive_packet(packet) catch |err| {
            free(packet);
            switch (err) {
                error.WouldBlock, error.EndOfFile => {
                    return true;
                },
                else => {
                    return err;
                },
            }
        };

        packet.time_base = codec_context.time_base;
        if (!try send(io, output, packet)) {
            return false;
        }
    }
}
