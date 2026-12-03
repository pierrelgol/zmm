//! Helpers for the audio tests: a stereo tone, and its encoded packets.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const testing = std.testing;
const conformance = @import("conformance");

const Decoder = @import("Decoder.zig");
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
