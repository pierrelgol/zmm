//! Helpers for the audio tests: a stereo tone, and its encoded packets.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Decoder = @import("Decoder.zig");
const Encoder = @import("Encoder.zig");
const raw = @import("raw.zig");

const stage = media.stage;

/// Decodes the best audio stream of containers to interleaved samples.
pub const decoding = media.testing.Decoding(Decoder, .AUDIO, raw.writeFrame);

pub const sample_rate = 48_000;

pub const channel_count = 2;

pub fn stream(codec_id: av.Codec.ID, sample_format: av.SampleFormat) media.Stream {
    return .{
        .media_type = .AUDIO,
        .codec_id = codec_id,
        .width = 0,
        .height = 0,
        .pixel_format = .NONE,
        .frame_rate = .{ .num = 0, .den = 1 },
        .sample_rate = sample_rate,
        .channel_count = channel_count,
        .sample_format = sample_format,
        .time_base = .{ .num = 1, .den = sample_rate },
        .bit_rate = 128_000,
        .maybe_parameters = null,
    };
}

/// A 440 Hz tone on the left channel and 660 Hz on the right, at half volume.
pub fn sample(sample_index: usize, channel_index: usize) f32 {
    const frequency: f32 = @floatFromInt(440 + 220 * channel_index);
    const time = @as(f32, @floatFromInt(sample_index)) / sample_rate;
    return 0.5 * @sin(2.0 * std.math.pi * frequency * time);
}

pub fn feedTone(io: Io, sample_format: av.SampleFormat, samples_per_frame: usize, frame_count: usize, frames: *stage.FrameQueue) (av.Error || Io.Cancelable)!void {
    defer frames.close(io);

    for (0..frame_count) |frame_index| {
        const frame = try toneFrame(sample_format, frame_index * samples_per_frame, samples_per_frame);
        if (!try stage.send(io, frames, frame)) {
            return;
        }
    }
}

pub const gap = 3000;

/// Ten frames of 1000 samples, the last eight `gap` samples later than they should be.
pub fn feedToneWithGap(io: Io, frames: *stage.FrameQueue) (av.Error || Io.Cancelable)!void {
    defer frames.close(io);

    for (0..10) |frame_index| {
        const frame = try toneFrame(.FLTP, frame_index * 1000, 1000);
        if (frame_index >= 2) {
            frame.pts += gap;
        }
        if (!try stage.send(io, frames, frame)) {
            return;
        }
    }
}

pub fn toneFrame(sample_format: av.SampleFormat, first_sample: usize, sample_count: usize) av.Error!*av.Frame {
    const frame = try stage.allocFrame();
    errdefer stage.free(frame);

    frame.nb_samples = @intCast(sample_count);
    frame.format = .{ .sample = sample_format };
    frame.sample_rate = sample_rate;
    frame.ch_layout = .from_channel_count(channel_count);
    try frame.get_buffer(0);

    frame.pts = @intCast(first_sample);
    frame.time_base = .{ .num = 1, .den = sample_rate };

    for (0..sample_count) |sample_index| {
        for (0..channel_count) |channel_index| {
            const value = sample(first_sample + sample_index, channel_index);
            switch (sample_format) {
                .S16 => {
                    const samples: [*]i16 = @ptrCast(@alignCast(frame.extended_data[0]));
                    samples[sample_index * channel_count + channel_index] = @intFromFloat(value * std.math.maxInt(i16));
                },
                .FLTP => {
                    const samples: [*]f32 = @ptrCast(@alignCast(frame.extended_data[channel_index]));
                    samples[sample_index] = value;
                },
                .FLT => {
                    const samples: [*]f32 = @ptrCast(@alignCast(frame.extended_data[0]));
                    samples[sample_index * channel_count + channel_index] = value;
                },
                else => unreachable,
            }
        }
    }

    return frame;
}

pub const EncodedPacket = struct {
    pts: i64,
    duration: i64,
};

pub fn collectPackets(io: Io, packets: *stage.PacketQueue, packets_out: *std.ArrayList(EncodedPacket)) !void {
    defer stage.closeInput(io, packets);

    while (try stage.receive(*av.Packet, io, packets)) |packet| {
        defer stage.free(packet);
        try packets_out.append(testing.allocator, .{ .pts = packet.pts, .duration = packet.duration });
    }
}

/// A format the tone goes through and back, as speech APIs return it.
pub const ToneFormat = struct {
    codec_id: av.Codec.ID,
    sample_format: av.SampleFormat,
    format_name: [*:0]const u8,
    lossless: bool,
};

/// Encodes a second of tone into memory, decodes it back, and checks it survived:
/// sample for sample when lossless, by loudness otherwise.
pub fn expectToneRoundTrip(format: ToneFormat) !void {
    var container: media.Muxer.Memory = .init(testing.allocator);
    defer container.deinit();

    try encodeTone(format.codec_id, format.sample_format, format.format_name, &container);
    if (std.mem.eql(u8, std.mem.span(format.format_name), "wav")) {
        // Written to memory, the muxer goes back and fills in the RIFF size.
        try testing.expectEqual(container.written().len - 8, std.mem.readInt(u32, container.written()[4..8], .little));
    }

    const decoded = try decoding.toBytes(container.written(), .default);
    defer testing.allocator.free(decoded);

    var memory: media.Demuxer.Memory = .init(container.written());
    var demuxer: media.Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const identity = demuxer.stream(try demuxer.bestStream(.AUDIO));
    try testing.expectEqual(format.codec_id, identity.codec_id);
    try testing.expectEqual(sample_rate, identity.sample_rate);
    try testing.expectEqual(channel_count, identity.channel_count);

    const sample_size: usize = @intCast(identity.sample_format.get_bytes_per_sample());
    const sample_count = decoded.len / (sample_size * channel_count);
    if (format.lossless) {
        try testing.expectEqual(tone_sample_count, sample_count);
        try expectTone(identity.sample_format, decoded);
    } else {
        // Lossy codecs pad to whole frames, and some add their encoder delay.
        try testing.expect(sample_count >= tone_sample_count and sample_count <= tone_sample_count + 3072);
        try testing.expectApproxEqAbs(tone_rms, rootMeanSquare(identity.sample_format, decoded), 0.03);
    }
}

const tone_frame_size = 1000;
const tone_frame_count = 48;
pub const tone_sample_count = tone_frame_size * tone_frame_count;
/// The tone is a sine at half volume.
const tone_rms = 0.5 / std.math.sqrt2;

pub fn encodeTone(codec_id: av.Codec.ID, sample_format: av.SampleFormat, format_name: [*:0]const u8, container: *media.Muxer.Memory) !void {
    const io = testing.io;

    var muxer: media.Muxer = try .initMemory(container, format_name);
    defer muxer.deinit();

    var encoder: Encoder = try .init(.{
        .stream = stream(codec_id, sample_format),
        .codec_options = &.{},
        .global_header = muxer.needsGlobalHeader(),
    });
    defer encoder.deinit();
    try testing.expectEqual(sample_format, encoder.sampleFormat());

    _ = try muxer.addStream(encoder.stream());
    try muxer.writeHeader(&.{});

    var tone_buffer: [4]*av.Frame = undefined;
    var tone: stage.FrameQueue = .init(&tone_buffer);
    var packet_buffer: [4]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var feeding = try io.concurrent(feedTone, .{ io, sample_format, tone_frame_size, tone_frame_count, &tone });
    var encoding = try io.concurrent(Encoder.run, .{ &encoder, io, &tone, &packets });

    const mux_result = muxer.run(io, &.{&packets});
    const encode_result = encoding.await(io);
    const feed_result = feeding.await(io);
    try feed_result;
    try encode_result;
    try mux_result;
}

/// Checks `decoded` holds exactly the tone, interleaved.
pub fn expectTone(sample_format: av.SampleFormat, decoded: []const u8) !void {
    const sample_size: usize = @intCast(sample_format.get_bytes_per_sample());
    try testing.expectEqual(tone_sample_count * channel_count * sample_size, decoded.len);

    for (0..tone_sample_count) |sample_index| {
        for (0..channel_count) |channel_index| {
            const position = sample_index * channel_count + channel_index;
            const expected = sample(sample_index, channel_index);
            switch (sample_format) {
                .S16 => {
                    const actual = std.mem.bytesAsSlice(i16, decoded)[position];
                    try testing.expectEqual(@as(i16, @intFromFloat(expected * std.math.maxInt(i16))), actual);
                },
                .FLT => {
                    try testing.expectEqual(expected, std.mem.bytesAsSlice(f32, decoded)[position]);
                },
                else => unreachable,
            }
        }
    }
}

fn rootMeanSquare(sample_format: av.SampleFormat, decoded: []const u8) f32 {
    var sum: f64 = 0;
    var count: usize = 0;
    switch (sample_format) {
        .S16 => {
            for (std.mem.bytesAsSlice(i16, decoded)) |value| {
                const normalized = @as(f64, @floatFromInt(value)) / std.math.maxInt(i16);
                sum += normalized * normalized;
                count += 1;
            }
        },
        .FLT, .FLTP => {
            for (std.mem.bytesAsSlice(f32, decoded)) |value| {
                sum += @as(f64, value) * value;
                count += 1;
            }
        },
        else => unreachable,
    }
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(count))));
}
