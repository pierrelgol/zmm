//! Helpers for the image tests.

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

/// Decodes image files to packed planes.
pub const decoding = media.testing.Decoding(Decoder, .VIDEO, raw.writeFrame);


pub fn stream(codec_id: av.Codec.ID, frame: *const av.Frame) media.Stream {
    return .{
        .media_type = .VIDEO,
        .codec_id = codec_id,
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .pixel_format = frame.format.pixel,
        .frame_rate = .{ .num = 0, .den = 1 },
        .sample_rate = 0,
        .channel_count = 0,
        .sample_format = .NONE,
        .time_base = frame.time_base,
        .bit_rate = 0,
        .maybe_parameters = null,
    };
}

/// Encodes `frame`, which it takes, and returns the encoded file.
pub fn encode(encoder: *Encoder, frame: *av.Frame) ![]u8 {
    const io = testing.io;

    var frame_buffer: [1]*av.Frame = undefined;
    var frames: stage.FrameQueue = .init(&frame_buffer);
    var packet_buffer: [2]*av.Packet = undefined;
    var packets: stage.PacketQueue = .init(&packet_buffer);

    var encoding = try io.concurrent(Encoder.run, .{ encoder, io, &frames, &packets });

    const sent = stage.send(io, &frames, frame);
    frames.close(io);

    var encoded: Io.Writer.Allocating = .init(testing.allocator);
    defer encoded.deinit();

    const collect_result = collect(io, &packets, &encoded.writer);
    const encode_result = encoding.await(io);
    _ = try sent;
    try encode_result;
    try collect_result;

    return encoded.toOwnedSlice();
}

fn collect(io: Io, packets: *stage.PacketQueue, output: *Io.Writer) !void {
    defer stage.closeInput(io, packets);

    while (try stage.receive(*av.Packet, io, packets)) |packet| {
        defer stage.free(packet);
        try output.writeAll(packet.data[0..@intCast(packet.size)]);
    }
}

pub fn rawBytes(frame: *const av.Frame) ![]u8 {
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();

    try raw.writeFrame(&bytes.writer, frame);
    return bytes.toOwnedSlice();
}

/// Encodes the image in `container` as `codec_id` and decodes the result back.
pub fn losslessRoundTrip(container: []const u8, codec_id: av.Codec.ID) !void {
    const original = try decoding.first(container);
    const original_raw = rawBytes(original) catch |err| {
        stage.free(original);
        return err;
    };
    defer testing.allocator.free(original_raw);

    var encoder: Encoder = Encoder.init(.{ .stream = stream(codec_id, original), .codec_options = &.{} }) catch |err| {
        stage.free(original);
        return err;
    };
    defer encoder.deinit();
    try testing.expectEqual(original.format.pixel, encoder.pixelFormat());

    const encoded = try encode(&encoder, original);
    defer testing.allocator.free(encoded);

    const round_tripped = try decoding.first(encoded);
    defer stage.free(round_tripped);

    const round_tripped_raw = try rawBytes(round_tripped);
    defer testing.allocator.free(round_tripped_raw);

    try testing.expectEqualSlices(u8, original_raw, round_tripped_raw);
}
