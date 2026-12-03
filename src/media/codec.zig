//! What decoders and encoders of every media type share: opening a codec and the
//! loops of their stages.

const std = @import("std");
const Io = std.Io;
const av = @import("av");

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

pub const OpenDecoderError = av.Error || error{MediaTypeMismatch};

/// Opens a decoder for `stream`, which must be of `media_type`.
pub fn openDecoder(stream: Stream, media_type: av.MediaType, threading: Threading) OpenDecoderError!*av.Codec.Context {
    if (stream.media_type != media_type) {
        return error.MediaTypeMismatch;
    }

    const codec = try av.Codec.find_decoder(stream.codec_id);

    const codec_context = try av.Codec.Context.alloc(codec);
    errdefer codec_context.free();

    if (stream.maybe_parameters) |parameters| {
        try codec_context.parameters_to_context(parameters);
    }
    codec_context.pkt_timebase = stream.time_base;
    threading.apply(codec_context);

    try open(codec_context, codec, &.{});
    return codec_context;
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
pub fn supportedFormat(comptime Format: type, maybe_supported: ?[*:.NONE]const Format, wanted: Format) Format {
    const supported = maybe_supported orelse return wanted;

    var index: usize = 0;
    while (supported[index] != .NONE) : (index += 1) {
        if (supported[index] == wanted) {
            return wanted;
        }
    }

    return supported[0];
}

/// The whole of a decoder stage: decodes the packets of `input` into frames sent to
/// `output`, stamped in `time_base`. Returns early when the next stage stops.
pub fn decode(io: Io, codec_context: *av.Codec.Context, time_base: av.Rational, input: *PacketQueue, output: *FrameQueue) Error!void {
    defer output.close(io);
    defer closeInput(io, input);

    while (true) {
        const maybe_packet = try receive(*av.Packet, io, input);

        // A null packet tells the decoder to flush the frames it still holds.
        try sendPacket(codec_context, maybe_packet);

        const next_stage_running = try sendDecodedFrames(io, codec_context, time_base, output);
        if (!next_stage_running or maybe_packet == null) {
            return;
        }
    }
}

fn sendPacket(codec_context: *av.Codec.Context, maybe_packet: ?*av.Packet) av.Error!void {
    defer {
        if (maybe_packet) |packet| {
            free(packet);
        }
    }

    try codec_context.send_packet(maybe_packet);
}

fn sendDecodedFrames(io: Io, codec_context: *av.Codec.Context, time_base: av.Rational, output: *FrameQueue) Error!bool {
    while (true) {
        const frame = try allocFrame();

        codec_context.receive_frame(frame) catch |err| {
            free(frame);
            switch (err) {
                error.WouldBlock, error.EndOfFile => {
                    return true;
                },
                else => {
                    return err;
                },
            }
        };

        frame.pts = frame.best_effort_timestamp;
        frame.time_base = time_base;
        if (!try send(io, output, frame)) {
            return false;
        }
    }
}

/// The whole of an encoder stage for codecs that take frames as they come: encodes the
/// frames of `input` into packets sent to `output`, stamped in the encoder's time base.
/// Returns early when the next stage stops.
pub fn encode(io: Io, codec_context: *av.Codec.Context, input: *FrameQueue, output: *PacketQueue) Error!void {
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

fn sendFrame(codec_context: *av.Codec.Context, maybe_frame: ?*av.Frame) av.Error!void {
    defer {
        if (maybe_frame) |frame| {
            free(frame);
        }
    }

    if (maybe_frame) |frame| {
        frame.pts = av.Rational.rescale_q(frame.pts, frame.time_base, codec_context.time_base);
        frame.time_base = codec_context.time_base;
        // Decoders mark their keyframes; without this the encoder would copy that choice.
        frame.pict_type = .NONE;
    }

    try codec_context.send_frame(maybe_frame);
}

/// Sends every packet the encoder has ready, stamped in its time base. Returns false
/// when the next stage has stopped.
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
