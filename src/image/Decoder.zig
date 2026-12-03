//! Decodes image files, such as PNG, JPEG or PPM, into frames.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const media = @import("media");
const converter = @import("converter");
const testing = std.testing;
const conformance = @import("conformance");

const Demuxer = media.Demuxer;
const stage = media.stage;
const image_testing = @import("testing.zig");
const raw = @import("raw.zig");

const Decoder = @This();

options: Options,
codec_context: *av.Codec.Context,

pub const Error = media.codec.DecodeError;

pub const InitError = media.codec.OpenDecoderError;

pub const Options = struct {
    /// The stream as the demuxer describes it; its codec parameters carry what the
    /// container stored out of band, such as H.264's SPS and PPS in MP4.
    stream: media.Stream,
    threading: media.Threading,
};

pub fn init(options: Options) InitError!Decoder {
    return .{
        .options = options,
        .codec_context = try media.codec.openDecoder(options.stream, .VIDEO, options.threading, null),
    };
}

pub fn deinit(self: *Decoder) void {
    self.codec_context.free();
}

pub const DecodeFirstError = InitError || error{ NoPicture, PictureTooLarge };

/// The first picture of an image file in memory, such as an upload, decoded on the
/// calling thread: one frame needs no stages. Its `media.Orientation` still applies;
/// `converter.Pixel.initUpright` turns it. The caller frees it with `media.stage.free`.
pub fn decodeFirst(bytes: []const u8) DecodeFirstError!*av.Frame {
    var memory: Demuxer.Memory = .init(bytes);
    var demuxer: Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    if (demuxer.maybeTileGrid()) |group| {
        return decodeTileGrid(&demuxer, group);
    }

    const stream_index = try demuxer.bestStream(.VIDEO);
    const stream = demuxer.stream(stream_index);

    var decoder: Decoder = try .init(.{ .stream = stream, .threading = .default });
    defer decoder.deinit();

    while (true) {
        const maybe_packet = try demuxer.readPacketOf(stream_index);
        try media.codec.sendPacket(decoder.codec_context, maybe_packet);
        if (try media.codec.receiveFrame(decoder.codec_context, stream.time_base, .memory)) |frame| {
            return frame;
        }
        if (maybe_packet == null) {
            return error.NoPicture;
        }
    }
}

/// Decodes the tiles of `group`, coded separately as an iPhone's 512 x 512 HEIC tiles are,
/// and places them on one picture, cropped and oriented as the grid says.
fn decodeTileGrid(demuxer: *Demuxer, group: *const av.StreamGroup) DecodeFirstError!*av.Frame {
    const grid = group.params.tile_grid;
    if (group.nb_streams == 0 or grid.nb_tiles == 0 or grid.width <= 0 or grid.height <= 0) {
        return error.NoPicture;
    }
    if (@as(u64, @intCast(grid.width)) * @as(u64, @intCast(grid.height)) > media.codec.max_pixel_count) {
        return error.PictureTooLarge;
    }

    const first_stream: media.Stream = .init(group.streams[0]);
    var decoder: Decoder = try .init(.{ .stream = first_stream, .threading = .default });
    defer decoder.deinit();

    var maybe_canvas: ?*av.Frame = null;
    errdefer {
        if (maybe_canvas) |canvas| {
            stage.free(canvas);
        }
    }

    while (true) {
        const maybe_packet = try demuxer.readPacket();
        if (maybe_packet) |packet| {
            // Tags each tile's frame with its stream's place in the group, whatever the decoder's delay.
            const group_stream_index = groupStreamIndex(group, packet.stream_index) orelse {
                stage.free(packet);
                continue;
            };
            packet.pts = @intCast(group_stream_index);
            packet.dts = packet.pts;
        }

        try media.codec.sendPacket(decoder.codec_context, maybe_packet);
        while (try media.codec.receiveFrame(decoder.codec_context, first_stream.time_base, .memory)) |tile| {
            defer stage.free(tile);

            const canvas = maybe_canvas orelse try allocCanvas(grid, tile);
            maybe_canvas = canvas;
            placeTile(grid, canvas, tile);
        }
        if (maybe_packet == null) {
            break;
        }
    }

    const canvas = maybe_canvas orelse return error.NoPicture;
    maybe_canvas = null;
    return canvas;
}

fn groupStreamIndex(group: *const av.StreamGroup, stream_index: c_int) ?usize {
    for (group.streams[0..group.nb_streams], 0..) |stream, group_stream_index| {
        if (stream.index == stream_index) {
            return group_stream_index;
        }
    }

    return null;
}

/// A picture the grid's size in `tile`'s format, black where no tile lands, carrying the
/// grid's display matrix for `converter.Pixel.initUpright`.
fn allocCanvas(grid: *const av.StreamGroup.TileGrid, tile: *const av.Frame) av.Error!*av.Frame {
    const canvas = try stage.allocFrame();
    errdefer stage.free(canvas);

    try canvas.copy_props(tile);
    canvas.format = tile.format;
    canvas.width = grid.width;
    canvas.height = grid.height;
    canvas.pts = 0;
    try canvas.get_buffer(0);

    const descriptor = av.PixFmtDescriptor.get(canvas.format.pixel) orelse return error.FFmpegInvalid;
    for (0..converter.planes.planeCount(descriptor)) |plane_index| {
        _, const plane_height = converter.planes.planeSize(descriptor, plane_index, canvas);
        const plane_bytes = plane_height * @as(usize, @intCast(canvas.linesize[plane_index]));
        @memset(canvas.data[plane_index][0..plane_bytes], blackLevel(descriptor, plane_index));
    }

    av.av_frame_remove_side_data(canvas, .DISPLAYMATRIX);
    const grid_side_data = grid.coded_side_data orelse return canvas;
    for (grid_side_data[0..@intCast(grid.nb_coded_side_data)]) |side_data| {
        if (side_data.type != .DISPLAYMATRIX) {
            continue;
        }
        const frame_side_data = av.av_frame_new_side_data(canvas, .DISPLAYMATRIX, side_data.size) orelse return error.OutOfMemory;
        @memcpy(frame_side_data.data[0..side_data.size], side_data.data[0..side_data.size]);
    }

    return canvas;
}

/// Limited-range luma starts at 16 and chroma sits at 128 for gray; other planes start at 0.
fn blackLevel(descriptor: *const av.PixFmtDescriptor, plane_index: usize) u8 {
    if (descriptor.flags & av.PixFmtDescriptor.FLAG_RGB != 0 or descriptor.nb_components < 3) {
        return 0;
    }

    return switch (plane_index) {
        0 => 16,
        1, 2 => 128,
        else => 0,
    };
}

/// Copies `tile` onto `canvas` at every place the grid puts its stream, clipped to the
/// part of the grid the picture shows.
fn placeTile(grid: *const av.StreamGroup.TileGrid, canvas: *av.Frame, tile: *const av.Frame) void {
    const descriptor = av.PixFmtDescriptor.get(canvas.format.pixel) orelse return;
    if (tile.format.pixel != canvas.format.pixel or tile.pts < 0) {
        return;
    }

    for (grid.offsets[0..grid.nb_tiles]) |offset| {
        if (offset.idx != tile.pts) {
            continue;
        }

        // In canvas pixels: where the tile starts, and the part of it the canvas shows.
        const left = @as(i64, offset.horizontal) - grid.horizontal_offset;
        const top = @as(i64, offset.vertical) - grid.vertical_offset;
        const visible_left = @max(left, 0);
        const visible_top = @max(top, 0);
        const visible_right = @min(left + tile.width, canvas.width);
        const visible_bottom = @min(top + tile.height, canvas.height);
        if (visible_left >= visible_right or visible_top >= visible_bottom) {
            continue;
        }

        for (0..converter.planes.planeCount(descriptor)) |plane_index| {
            const horizontal_shift, const vertical_shift = planeShifts(descriptor, plane_index);
            const bytes_per_pixel = converter.planes.bytesPerPixel(descriptor, plane_index);

            const row_start: usize = @intCast(visible_top >> vertical_shift);
            const row_end: usize = @intCast(ceilShift(visible_bottom, vertical_shift));
            const column_start: usize = @intCast(visible_left >> horizontal_shift);
            const column_end: usize = @intCast(ceilShift(visible_right, horizontal_shift));
            const tile_row_start: usize = @intCast((visible_top - top) >> vertical_shift);
            const tile_column_start: usize = @intCast((visible_left - left) >> horizontal_shift);
            const row_bytes = (column_end - column_start) * bytes_per_pixel;

            const canvas_stride: usize = @intCast(canvas.linesize[plane_index]);
            const tile_stride: usize = @intCast(tile.linesize[plane_index]);
            for (row_start..row_end, tile_row_start..) |canvas_row, tile_row| {
                const destination = canvas.data[plane_index] + canvas_row * canvas_stride + column_start * bytes_per_pixel;
                const source = tile.data[plane_index] + tile_row * tile_stride + tile_column_start * bytes_per_pixel;
                @memcpy(destination[0..row_bytes], source[0..row_bytes]);
            }
        }
    }
}

fn planeShifts(descriptor: *const av.PixFmtDescriptor, plane_index: usize) struct { u3, u3 } {
    if (plane_index != 1 and plane_index != 2) {
        return .{ 0, 0 };
    }

    return .{ @intCast(descriptor.log2_chroma_w), @intCast(descriptor.log2_chroma_h) };
}

fn ceilShift(value: i64, shift: u3) i64 {
    return (value + (@as(i64, 1) << shift) - 1) >> shift;
}

/// Decodes each image packet of `input` into a frame sent to `output`.
/// Returns early when the next stage stops.
pub fn run(self: *Decoder, io: Io, input: *stage.PacketQueue, output: *stage.FrameQueue) Error!void {
    return media.codec.decode(io, &self.codec_context, null, self.options.stream.time_base, .memory, input, output);
}

test "decodes a png to its size and pixel format" {
    const frame = try decodeFirst(conformance.sample_png);

    try testing.expectEqual(1250, frame.width);
    try testing.expectEqual(833, frame.height);
    try testing.expectEqual(av.PixelFormat.RGB24, frame.format.pixel);

    stage.free(frame);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "a heic photo's tiles come together as ffmpeg composes them" {
    const Grid = struct { bytes: []const u8, width: c_int, height: c_int, sha256: *const [64]u8 };
    const grids = [_]Grid{
        .{ .bytes = conformance.sample_grid_heic, .width = 1200, .height = 800, .sha256 = conformance.sample_grid_heic_sha256 },
        .{ .bytes = conformance.sample_grid_48_tiles_heic, .width = 4032, .height = 3024, .sha256 = conformance.sample_grid_48_tiles_heic_sha256 },
    };

    for (grids) |grid| {
        const frame = try decodeFirst(grid.bytes);
        defer stage.free(frame);

        try testing.expectEqual(grid.width, frame.width);
        try testing.expectEqual(grid.height, frame.height);

        var hash_buffer: [64 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
        try raw.writeFrame(&hashing.writer, frame);
        try hashing.writer.flush();

        const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
        try testing.expectEqualStrings(grid.sha256, &digest);
    }
}

test "a heic photo turns upright by its grid's rotation" {
    const frame = try decodeFirst(conformance.sample_grid_rotated_heic);

    const upright_width, const upright_height = media.Orientation.ofFrame(frame).turnedSize(@intCast(frame.width), @intCast(frame.height));
    try testing.expectEqual(800, upright_width);
    try testing.expectEqual(1200, upright_height);

    var pixel_converter: converter.Pixel = converter.Pixel.initUpright(.{ .width = upright_width, .height = upright_height, .pixel_format = .RGB24 }) catch |err| {
        stage.free(frame);
        return err;
    };
    defer pixel_converter.deinit();

    const upright = try pixel_converter.convert(frame);
    defer stage.free(upright);
    try testing.expectEqual(800, upright.width);
    try testing.expectEqual(1200, upright.height);
    try testing.expectEqual(1, stage.live_items.load(.monotonic));
}

test "a few bytes claiming a huge picture are refused" {
    if (decodeFirst(conformance.over_cap_png)) |frame| {
        stage.free(frame);
        return error.TestExpectedError;
    } else |_| {}
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "finding no picture is an error" {
    const wav_header_only = "RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x00\x00\x00\x00";
    try testing.expectError(error.StreamNotFound, decodeFirst(wav_header_only));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "rejects data that is not an image" {
    var input: Io.Reader = .fixed("definitely not an image, just a sentence");
    try testing.expectError(error.InvalidData, Demuxer.init(&input, .autodetect));
}
