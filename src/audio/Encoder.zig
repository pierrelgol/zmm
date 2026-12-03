const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;

const converter = @import("converter");

const Decoder = @import("Decoder.zig");
const raw = @import("raw.zig");
const stage = media.stage;
const audio_testing = @import("testing.zig");

const Encoder = @This();

options: Options,
codec_context: *av.Codec.Context,
parameters: *av.Codec.Parameters,
/// Set for encoders that take a fixed number of samples per frame, such as AAC's 1024;
/// it cuts the incoming frames, whatever their size, into frames of that size.
maybe_fifo: ?*av.AudioFifo,
/// Timestamp of the first sample in the fifo, in `1 / sample_rate`.
maybe_next_pts: ?i64,

pub const Error = media.codec.Error || error{FrameFormatMismatch};

pub const InitError = av.Error || error{ SampleRateUnknown, ChannelCountUnknown };

pub const Options = struct {
    /// Codec, sample rate, channel count and sample format of the samples to encode.
    /// A zero bit rate keeps the codec's default.
    stream: media.Stream,
    /// Fails `init` with `error.OptionNotFound` when the encoder does not know one.
    codec_options: []const media.Option,
    /// Puts the codec headers in `stream().maybe_parameters`. Set it to `Muxer.needsGlobalHeader`.
    global_header: bool,
};

pub fn init(options: Options) InitError!Encoder {
    const identity = options.stream;
    if (identity.sample_rate == 0) {
        return error.SampleRateUnknown;
    }
    if (identity.channel_count == 0) {
        return error.ChannelCountUnknown;
    }

    const codec = try av.Codec.find_encoder(identity.codec_id);

    const codec_context = try av.Codec.Context.alloc(codec);
    errdefer codec_context.free();

    codec_context.sample_fmt = media.codec.supportedFormat(av.SampleFormat, try codec.supported_config(av.SampleFormat, .SAMPLE_FORMAT), identity.sample_format);
    codec_context.sample_rate = @intCast(identity.sample_rate);
    codec_context.ch_layout = .from_channel_count(@intCast(identity.channel_count));
    codec_context.time_base = .{ .num = 1, .den = @intCast(identity.sample_rate) };
    codec_context.bit_rate = @intCast(identity.bit_rate);
    media.codec.setGlobalHeader(codec_context, options.global_header);

    try media.codec.open(codec_context, codec, options.codec_options);

    const parameters = try av.Codec.Parameters.alloc();
    errdefer parameters.free();

    try parameters.from_context(codec_context);

    var maybe_fifo: ?*av.AudioFifo = null;
    if (hasFixedFrameSize(codec, codec_context)) {
        maybe_fifo = try av.AudioFifo.alloc(codec_context.sample_fmt, codec_context.ch_layout.nb_channels, codec_context.frame_size);
    }

    return .{
        .options = options,
        .codec_context = codec_context,
        .parameters = parameters,
        .maybe_fifo = maybe_fifo,
        .maybe_next_pts = null,
    };
}

pub fn deinit(self: *Encoder) void {
    if (self.maybe_fifo) |fifo| {
        fifo.free();
    }
    self.parameters.free();
    self.codec_context.free();
}

/// Sample format the frames must have: the requested one when the encoder takes it,
/// otherwise the encoder's preferred one.
pub fn sampleFormat(self: *const Encoder) av.SampleFormat {
    return self.codec_context.sample_fmt;
}

/// Identity of the encoded stream, to give to `Muxer.addStream` or an audio `Decoder`.
/// Valid while the encoder lives.
pub fn stream(self: *const Encoder) media.Stream {
    var identity = self.options.stream;
    identity.sample_format = self.codec_context.sample_fmt;
    identity.time_base = self.codec_context.time_base;
    identity.maybe_parameters = self.parameters;
    return identity;
}

/// Samples held in one buffer, as a speech model returns them.
pub const Samples = struct {
    /// Interleaved, in `format`, which must not be planar.
    bytes: []const u8,
    format: converter.Sample.Format,
};

pub const EncodeAllError = InitError || Error || media.Muxer.Error || converter.Sample.ConvertError ||
    Io.ConcurrentError || error{ MissingCodecParameters, TooManyStreams, PartialSample };

/// Encodes `samples` as `codec_id` into `muxer`, which must have no stream yet, and
/// finishes the file: what a speech model returns, as WAV, Opus or MP3, say, into
/// memory or a stream. The samples convert to the encoder's sample format on the way,
/// at their own rate and channel count, which the codec must take.
pub fn encodeAll(io: Io, samples: Samples, codec_id: av.Codec.ID, codec_options: []const media.Option, muxer: *media.Muxer) EncodeAllError!void {
    std.debug.assert(!samples.format.sample_format.is_planar());

    var encoder: Encoder = try .init(.{
        .stream = .{
            .media_type = .AUDIO,
            .codec_id = codec_id,
            .width = 0,
            .height = 0,
            .pixel_format = .NONE,
            .frame_rate = .{ .num = 0, .den = 1 },
            .sample_rate = samples.format.sample_rate,
            .channel_count = samples.format.channel_count,
            .sample_format = samples.format.sample_format,
            .time_base = .{ .num = 1, .den = @intCast(samples.format.sample_rate) },
            .bit_rate = 0,
            .maybe_parameters = null,
        },
        .codec_options = codec_options,
        .global_header = muxer.needsGlobalHeader(),
    });
    defer encoder.deinit();

    _ = try muxer.addStream(encoder.stream());
    try muxer.writeHeader(&.{});

    var sample_converter: converter.Sample = try .init(.{
        .sample_rate = samples.format.sample_rate,
        .channel_count = samples.format.channel_count,
        .sample_format = encoder.sampleFormat(),
    });
    defer sample_converter.deinit();

    var frame_buffer: [4]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var feeding = try io.concurrent(feedSamples, .{ io, samples, &sample_converter, &frames });
    var encoding = try io.concurrent(run, .{ &encoder, io, &frames, &packets });

    const mux_result = muxer.run(io, &.{&packets});
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try mux_result;
}

/// Samples per frame handed to the encoder, which recuts them to its own frame size.
const feed_frame_size = 4096;

fn feedSamples(io: Io, samples: Samples, sample_converter: *converter.Sample, output: *stage.FrameQueue) (converter.Sample.Error || error{PartialSample})!void {
    defer output.close(io);

    const format = samples.format;
    const bytes_per_sample: usize = @intCast(format.sample_format.get_bytes_per_sample());
    const bytes_per_instant = bytes_per_sample * format.channel_count;
    if (samples.bytes.len % bytes_per_instant != 0) {
        return error.PartialSample;
    }

    const instant_count = samples.bytes.len / bytes_per_instant;
    var first_instant: usize = 0;
    while (first_instant < instant_count) {
        const frame_instant_count = @min(feed_frame_size, instant_count - first_instant);

        const frame = try stage.allocFrame();
        frame.nb_samples = @intCast(frame_instant_count);
        frame.format = .{ .sample = format.sample_format };
        frame.sample_rate = @intCast(format.sample_rate);
        frame.ch_layout = .from_channel_count(@intCast(format.channel_count));
        frame.pts = @intCast(first_instant);
        frame.time_base = .{ .num = 1, .den = @intCast(format.sample_rate) };
        frame.get_buffer(0) catch |err| {
            stage.free(frame);
            return err;
        };

        const first_byte = first_instant * bytes_per_instant;
        @memcpy(frame.extended_data[0][0 .. frame_instant_count * bytes_per_instant], samples.bytes[first_byte..][0 .. frame_instant_count * bytes_per_instant]);
        first_instant += frame_instant_count;

        const converted = try sample_converter.convert(frame) orelse continue;
        if (!try stage.send(io, output, converted)) {
            return;
        }
    }

    const last = try sample_converter.flush() orelse return;
    _ = try stage.send(io, output, last);
}

/// Encodes the frames of `input` into packets sent to `output`, in `stream().time_base`.
/// Frames may hold any number of samples, but must match `stream()` otherwise. Encoders
/// with a fixed frame size get frames cut to it, each timed from the input frame its first
/// sample came from, so a gap in the input shows as a gap between packets.
/// Returns early when the next stage stops.
pub fn run(self: *Encoder, io: Io, input: *stage.FrameQueue, output: *stage.PacketQueue) Error!void {
    defer output.close(io);
    defer stage.closeInput(io, input);

    while (try stage.receive(*av.Frame, io, input)) |frame| {
        const next_stage_running = try self.encodeFrame(io, frame, output);
        if (!next_stage_running) {
            return;
        }
    }

    if (self.maybe_fifo) |fifo| {
        const remaining_count = fifo.size();
        if (remaining_count > 0) {
            // ffmpeg pads a short last frame with silence for encoders that need it.
            const last_frame = try self.takeSamples(remaining_count);
            if (!try self.encode(io, last_frame, output)) {
                return;
            }
        }
    }

    // A null frame tells the encoder to flush the packets it still holds.
    try self.codec_context.send_frame(null);
    _ = try media.codec.sendEncodedPackets(io, self.codec_context, output);
}

/// Takes ownership of `frame`.
fn encodeFrame(self: *Encoder, io: Io, frame: *av.Frame, output: *stage.PacketQueue) Error!bool {
    if (!self.matches(frame)) {
        stage.free(frame);
        return error.FrameFormatMismatch;
    }

    const fifo = self.maybe_fifo orelse {
        frame.pts = av.Rational.rescale_q(frame.pts, frame.time_base, self.codec_context.time_base);
        frame.time_base = self.codec_context.time_base;
        return self.encode(io, frame, output);
    };

    const buffered_count = fifo.size();
    const frame_pts = self.framePts(frame, buffered_count);
    const frame_sample_count = frame.nb_samples;
    if (buffered_count == 0) {
        self.maybe_next_pts = frame_pts;
    }

    const write_result = fifo.write(frame.extended_data, frame_sample_count);
    stage.free(frame);
    try write_result;

    const frame_size = self.codec_context.frame_size;
    while (fifo.size() >= frame_size) {
        const sized_frame = try self.takeSamples(frame_size);

        // What is left came from this frame, since the fifo held less than one frame
        // before it; like libavfilter's take_samples, time the next frame from the input frame it starts in.
        std.debug.assert(fifo.size() <= frame_sample_count);
        self.maybe_next_pts = frame_pts + (frame_sample_count - fifo.size());

        if (!try self.encode(io, sized_frame, output)) {
            return false;
        }
    }

    return true;
}

/// Takes ownership of `frame`.
fn encode(self: *Encoder, io: Io, frame: *av.Frame, output: *stage.PacketQueue) Error!bool {
    const send_result = self.codec_context.send_frame(frame);
    stage.free(frame);
    try send_result;

    return media.codec.sendEncodedPackets(io, self.codec_context, output);
}

fn takeSamples(self: *Encoder, sample_count: c_int) av.Error!*av.Frame {
    const fifo = self.maybe_fifo orelse unreachable;
    const next_pts = self.maybe_next_pts orelse unreachable;

    const frame = try stage.allocFrame();
    errdefer stage.free(frame);

    frame.nb_samples = sample_count;
    frame.format = .{ .sample = self.codec_context.sample_fmt };
    frame.sample_rate = self.codec_context.sample_rate;
    try frame.ch_layout.copy(&self.codec_context.ch_layout);
    try frame.get_buffer(0);

    const read_count = try fifo.read(frame.extended_data, sample_count);
    std.debug.assert(read_count == sample_count);

    frame.pts = next_pts;
    frame.time_base = self.codec_context.time_base;

    return frame;
}

/// Frames without a timestamp continue the ones before them.
fn framePts(self: *const Encoder, frame: *const av.Frame, buffered_count: c_int) i64 {
    if (frame.pts == av.NOPTS_VALUE) {
        const next_pts = self.maybe_next_pts orelse return 0;
        return next_pts + buffered_count;
    }

    return av.Rational.rescale_q(frame.pts, frame.time_base, self.codec_context.time_base);
}

fn matches(self: *const Encoder, frame: *const av.Frame) bool {
    return frame.format.sample == self.codec_context.sample_fmt and
        frame.sample_rate == self.codec_context.sample_rate and
        frame.ch_layout.nb_channels == self.codec_context.ch_layout.nb_channels;
}

fn hasFixedFrameSize(codec: *const av.Codec, codec_context: *const av.Codec.Context) bool {
    return codec_context.frame_size > 0 and codec.capabilities & av.Codec.CAP_VARIABLE_FRAME_SIZE == 0;
}

test "flac round trip is lossless across frame sizes" {
    const io = testing.io;
    const samples_per_frame = 1000;
    const frame_count = 10;

    var encoder: Encoder = try .init(.{
        .stream = audio_testing.stream(.FLAC, .S16),
        .codec_options = &.{},
        .global_header = false,
    });
    defer encoder.deinit();

    try testing.expect(encoder.maybe_fifo != null);
    try testing.expect(encoder.codec_context.frame_size != samples_per_frame);

    var decoder: Decoder = try .init(.{ .stream = encoder.stream(), .threading = .default });
    defer decoder.deinit();

    var tone_buffer: [4]*av.Frame = undefined;
    var tone: stage.FrameQueue = .init(&tone_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);
    var decoded_buffer: [4]*av.Frame = undefined;
    var decoded_frames: stage.FrameQueue = .init(&decoded_buffer);

    var decoded: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded.deinit();

    var feeding = try io.concurrent(audio_testing.feedTone, .{ io, .S16, samples_per_frame, frame_count, &tone });
    var encoding = try io.concurrent(run, .{ &encoder, io, &tone, &packets });
    var decoding = try io.concurrent(Decoder.run, .{ &decoder, io, &packets, &decoded_frames });

    const write_result = media.testing.writeFrames(io, &decoded_frames, null, &decoded.writer, raw.writeFrame);
    const decode_result = decoding.await(io);
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try decode_result;
    try write_result;

    var expected: [samples_per_frame * frame_count * audio_testing.channel_count]i16 = undefined;
    for (0..samples_per_frame * frame_count) |sample_index| {
        for (0..audio_testing.channel_count) |channel_index| {
            expected[sample_index * audio_testing.channel_count + channel_index] = @intFromFloat(audio_testing.sample(sample_index, channel_index) * std.math.maxInt(i16));
        }
    }

    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), decoded.written());
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "aac packets come one frame size apart whatever the input frame size" {
    const io = testing.io;

    var encoder: Encoder = try .init(.{
        .stream = audio_testing.stream(.AAC, .FLTP),
        .codec_options = &.{},
        .global_header = false,
    });
    defer encoder.deinit();

    try testing.expectEqual(1024, encoder.codec_context.frame_size);
    try testing.expectEqual(av.Rational{ .num = 1, .den = audio_testing.sample_rate }, encoder.stream().time_base);

    var tone_buffer: [4]*av.Frame = undefined;
    var tone: stage.FrameQueue = .init(&tone_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var encoded: std.ArrayList(audio_testing.EncodedPacket) = .empty;
    defer encoded.deinit(testing.allocator);

    var feeding = try io.concurrent(audio_testing.feedTone, .{ io, .FLTP, 1000, 10, &tone });
    var encoding = try io.concurrent(run, .{ &encoder, io, &tone, &packets });

    const collect_result = audio_testing.collectPackets(io, &packets, &encoded);
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try collect_result;

    // 10000 samples fill 10 frames of 1024; AAC adds one frame of encoder delay before them.
    try testing.expectEqual(11, encoded.items.len);
    for (encoded.items[1..], encoded.items[0 .. encoded.items.len - 1]) |packet, previous| {
        try testing.expectEqual(1024, packet.pts - previous.pts);
    }
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "a gap in the input timestamps shows between packets" {
    const io = testing.io;

    var encoder: Encoder = try .init(.{
        .stream = audio_testing.stream(.AAC, .FLTP),
        .codec_options = &.{},
        .global_header = false,
    });
    defer encoder.deinit();

    var tone_buffer: [4]*av.Frame = undefined;
    var tone: stage.FrameQueue = .init(&tone_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var encoded: std.ArrayList(audio_testing.EncodedPacket) = .empty;
    defer encoded.deinit(testing.allocator);

    var feeding = try io.concurrent(audio_testing.feedToneWithGap, .{ io, &tone });
    var encoding = try io.concurrent(run, .{ &encoder, io, &tone, &packets });

    const collect_result = audio_testing.collectPackets(io, &packets, &encoded);
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try collect_result;

    // The third frame of 1024 starts 48 samples into the first tone frame after the gap.
    var gap_count: usize = 0;
    for (encoded.items[1..], encoded.items[0 .. encoded.items.len - 1]) |packet, previous| {
        const step = packet.pts - previous.pts;
        if (step == 1024 + audio_testing.gap) {
            gap_count += 1;
        } else {
            try testing.expectEqual(1024, step);
        }
    }
    try testing.expectEqual(1, gap_count);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "frames in another sample format are rejected" {
    const io = testing.io;

    var encoder: Encoder = try .init(.{
        .stream = audio_testing.stream(.AAC, .FLTP),
        .codec_options = &.{},
        .global_header = false,
    });
    defer encoder.deinit();

    var tone_buffer: [4]*av.Frame = undefined;
    var tone: stage.FrameQueue = .init(&tone_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var encoded: std.ArrayList(audio_testing.EncodedPacket) = .empty;
    defer encoded.deinit(testing.allocator);

    var feeding = try io.concurrent(audio_testing.feedTone, .{ io, .S16, 1000, 3, &tone });
    var encoding = try io.concurrent(run, .{ &encoder, io, &tone, &packets });

    const collect_result = audio_testing.collectPackets(io, &packets, &encoded);
    try testing.expectError(error.FrameFormatMismatch, encoding.await(io));
    try feeding.await(io);
    try collect_result;
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "unknown options are rejected" {
    try testing.expectError(error.OptionNotFound, Encoder.init(.{
        .stream = audio_testing.stream(.AAC, .FLTP),
        .codec_options = &.{.{ .key = "no_such_option", .value = "1" }},
        .global_header = false,
    }));
}

test "unknown sample rate is an error" {
    var identity = audio_testing.stream(.AAC, .FLTP);
    identity.sample_rate = 0;

    try testing.expectError(error.SampleRateUnknown, Encoder.init(.{
        .stream = identity,
        .codec_options = &.{},
        .global_header = false,
    }));
}

test "a speech model's 24 kHz mono floats come out as wav and opus, and read back" {
    const io = testing.io;
    const speech_format: converter.Sample.Format = .{ .sample_rate = 24_000, .channel_count = 1, .sample_format = .FLT };

    var speech: [24_000]f32 = undefined;
    for (&speech, 0..) |*value, index| {
        const time = @as(f32, @floatFromInt(index)) / 24_000.0;
        value.* = 0.5 * @sin(2.0 * std.math.pi * 440.0 * time);
    }
    const samples: Samples = .{ .bytes = std.mem.sliceAsBytes(&speech), .format = speech_format };

    var wav: media.Muxer.Memory = .init(testing.allocator);
    defer wav.deinit();
    {
        var muxer: media.Muxer = try .initMemory(&wav, "wav");
        defer muxer.deinit();
        try encodeAll(io, samples, .PCM_S16LE, &.{}, &muxer);
    }

    var decoded: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded.deinit();
    try Decoder.decodeInto(wav.written(), speech_format, &decoded.writer);

    const decoded_speech = std.mem.bytesAsSlice(f32, decoded.written());
    try testing.expectEqual(speech.len, decoded_speech.len);
    for (speech, decoded_speech) |value, decoded_value| {
        // s16 holds a sample to within one step of 1/32768.
        try testing.expectApproxEqAbs(value, decoded_value, 1.0 / 32768.0);
    }

    const opus = av.Codec.find_encoder(.OPUS) catch return;
    if (opus.capabilities & av.Codec.CAP_EXPERIMENTAL != 0) {
        return;
    }
    var ogg: media.Muxer.Memory = .init(testing.allocator);
    defer ogg.deinit();
    {
        var muxer: media.Muxer = try .initMemory(&ogg, "ogg");
        defer muxer.deinit();
        try encodeAll(io, samples, .OPUS, &.{}, &muxer);
    }

    var decoded_opus: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded_opus.deinit();
    try Decoder.decodeInto(ogg.written(), speech_format, &decoded_opus.writer);
    try testing.expect(decoded_opus.written().len >= speech.len * @sizeOf(f32));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "samples cut midway through an instant are an error" {
    var container: media.Muxer.Memory = .init(testing.allocator);
    defer container.deinit();
    var muxer: media.Muxer = try .initMemory(&container, "wav");
    defer muxer.deinit();

    const stereo: converter.Sample.Format = .{ .sample_rate = 24_000, .channel_count = 2, .sample_format = .FLT };
    const one_and_a_half_instants = [_]f32{ 0.1, 0.2, 0.3 };
    try testing.expectError(error.PartialSample, encodeAll(testing.io, .{ .bytes = std.mem.sliceAsBytes(&one_and_a_half_instants), .format = stereo }, .PCM_S16LE, &.{}, &muxer));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "raw pcm holds the tone as it is, and reads back once told its layout" {
    const formats = [_]struct { codec_id: av.Codec.ID, sample_format: av.SampleFormat, format_name: [*:0]const u8 }{
        .{ .codec_id = .PCM_S16LE, .sample_format = .S16, .format_name = "s16le" },
        .{ .codec_id = .PCM_F32LE, .sample_format = .FLT, .format_name = "f32le" },
    };

    for (formats) |format| {
        var container: media.Muxer.Memory = .init(testing.allocator);
        defer container.deinit();

        try audio_testing.encodeTone(format.codec_id, format.sample_format, format.format_name, &container);
        try audio_testing.expectTone(format.sample_format, container.written());

        var memory: media.Demuxer.Memory = .init(container.written());
        var demuxer: media.Demuxer = try .initMemory(&memory, .{
            .maybe_format_name = format.format_name,
            .format_options = &.{
                .{ .key = "sample_rate", .value = "48000" },
                .{ .key = "ch_layout", .value = "stereo" },
            },
        });
        defer demuxer.deinit();

        const identity = demuxer.stream(try demuxer.bestStream(.AUDIO));
        try testing.expectEqual(format.codec_id, identity.codec_id);
        try testing.expectEqual(audio_testing.sample_rate, identity.sample_rate);
        try testing.expectEqual(audio_testing.channel_count, identity.channel_count);
    }
}

test "a second of tone survives every format speech APIs return" {
    // MP3 is in //src/audio:mp3_test, outside the zig build, whose LAME traps on undefined shifts.
    const formats = [_]audio_testing.ToneFormat{
        .{ .codec_id = .PCM_S16LE, .sample_format = .S16, .format_name = "wav", .lossless = true },
        .{ .codec_id = .PCM_F32LE, .sample_format = .FLT, .format_name = "wav", .lossless = true },
        .{ .codec_id = .FLAC, .sample_format = .S16, .format_name = "flac", .lossless = true },
        .{ .codec_id = .PCM_MULAW, .sample_format = .S16, .format_name = "wav", .lossless = false },
        .{ .codec_id = .PCM_ALAW, .sample_format = .S16, .format_name = "wav", .lossless = false },
        .{ .codec_id = .OPUS, .sample_format = .FLT, .format_name = "ogg", .lossless = false },
        .{ .codec_id = .OPUS, .sample_format = .FLT, .format_name = "webm", .lossless = false },
        .{ .codec_id = .AAC, .sample_format = .FLTP, .format_name = "adts", .lossless = false },
    };

    for (formats) |format| {
        // The zig build's ffmpeg has only ffmpeg's experimental Opus encoder instead of
        // libopus; //src/av:components_test checks Bazel's has libopus.
        const codec = av.Codec.find_encoder(format.codec_id) catch continue;
        if (codec.capabilities & av.Codec.CAP_EXPERIMENTAL != 0) {
            continue;
        }

        try audio_testing.expectToneRoundTrip(format);
    }
}
