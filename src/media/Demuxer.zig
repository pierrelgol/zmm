const std = @import("std");
const Io = std.Io;
const av = @import("av");
const testing = std.testing;
const conformance = @import("conformance");

const Option = @import("Option.zig");
const Stream = @import("Stream.zig");
const codec = @import("codec.zig");
const custom_io = @import("custom_io.zig");
const stage = @import("stage.zig");

const Demuxer = @This();

format_context: *av.FormatContext,
io_context: *av.IOContext,

pub const Error = av.Error || Io.Cancelable;

pub const Options = struct {
    /// Null probes the input; "rawvideo" and other headerless formats must be named.
    maybe_format_name: ?[*:0]const u8,
    /// Such as `video_size` and `pixel_format` for rawvideo, or `probesize`.
    /// Fails `init` with `error.OptionNotFound` when the demuxer does not know one.
    format_options: []const Option,

    pub const autodetect: Options = .{
        .maybe_format_name = null,
        .format_options = &.{},
    };
};

/// Opens a container read from `input`, which must outlive the demuxer.
/// Containers that need seeking, such as MP4 with its index at the end, need
/// `initMemory` or `initFile`.
pub fn init(input: *Io.Reader, options: Options) av.Error!Demuxer {
    return open(input, readStream, null, options);
}

/// A container already in memory, such as an upload, read in place.
pub const Memory = struct {
    bytes: []const u8,
    position: usize,

    pub fn init(bytes: []const u8) Memory {
        return .{ .bytes = bytes, .position = 0 };
    }
};

/// Like `init`, but can seek within `memory`, which must outlive the demuxer.
pub fn initMemory(memory: *Memory, options: Options) av.Error!Demuxer {
    return open(memory, readMemory, seekMemory, options);
}

/// Like `init`, but can seek within the file.
pub fn initFile(input: *Io.File.Reader, options: Options) av.Error!Demuxer {
    return open(input, readFile, seekFile, options);
}

fn open(userdata: *anyopaque, read: custom_io.ReadCallback, maybe_seek: ?custom_io.SeekCallback, options: Options) av.Error!Demuxer {
    var maybe_format: ?*const av.InputFormat = null;
    if (options.maybe_format_name) |format_name| {
        maybe_format = try av.InputFormat.find(format_name);
    }

    const io_context = try custom_io.alloc(.read_only, userdata, read, null, maybe_seek);
    errdefer custom_io.free(io_context);

    var format_options = try Option.dictionary(options.format_options);
    defer format_options.free();
    // An input names other files only through demuxers such as concat or HLS, which an
    // upload must not reach: no protocol is allowed for those nested opens.
    try format_options.set("protocol_whitelist", "none", .{});

    const format_context = try av.FormatContext.open_input("", maybe_format, &format_options, io_context);
    errdefer format_context.close_input();

    try Option.rejectUnused(format_options);
    try findStreamInfo(format_context);

    return .{
        .format_context = format_context,
        .io_context = io_context,
    };
}

pub fn deinit(self: *Demuxer) void {
    self.format_context.close_input();
    custom_io.free(self.io_context);
}

/// Short names of the container, such as "mov,mp4,m4a,3gp,3g2,mj2".
pub fn formatName(self: *const Demuxer) [:0]const u8 {
    return std.mem.span(self.format_context.iformat.name);
}

pub fn streamCount(self: *const Demuxer) usize {
    return self.format_context.nb_streams;
}

pub fn stream(self: *const Demuxer, stream_index: usize) Stream {
    std.debug.assert(stream_index < self.streamCount());

    return .init(self.format_context.streams[stream_index]);
}

/// How long the container says it lasts, in microseconds; null when it does not say,
/// as for a stream without an index.
pub fn maybeDuration(self: *const Demuxer) ?i64 {
    if (self.format_context.duration == av.NOPTS_VALUE or self.format_context.duration <= 0) {
        return null;
    }

    return self.format_context.duration;
}

/// The first tile grid, which places the tiles of several streams on one picture, as
/// HEIF stores a photo; null when there is none.
pub fn maybeTileGrid(self: *const Demuxer) ?*const av.StreamGroup {
    for (self.format_context.stream_groups[0..self.format_context.nb_stream_groups]) |group| {
        if (group.type == .TILE_GRID) {
            return group;
        }
    }

    return null;
}

/// Index of the stream of `media_type` a player would pick.
pub fn bestStream(self: *Demuxer, media_type: av.MediaType) av.Error!usize {
    const stream_index, _ = try self.format_context.find_best_stream(media_type, -1, -1);
    return stream_index;
}

/// Reads every packet and sends it to `outputs[stream_index]`, in the stream's
/// time base. Streams without an output, or past the end of `outputs`, are skipped.
/// Returns early when a consumer stops.
pub fn run(self: *Demuxer, io: Io, outputs: []const ?*stage.PacketQueue) Error!void {
    defer for (outputs) |maybe_output| {
        if (maybe_output) |output| {
            output.close(io);
        }
    };

    for (self.format_context.streams[0..self.streamCount()], 0..) |av_stream, stream_index| {
        if (outputFor(outputs, stream_index) == null) {
            av_stream.discard = .ALL;
        }
    }

    while (try self.readPacket()) |packet| {
        const output = outputFor(outputs, @intCast(packet.stream_index)) orelse {
            stage.free(packet);
            continue;
        };

        if (!try stage.send(io, output, packet)) {
            return;
        }
    }
}

/// The next packet of stream `stream_index`, skipping the others, which the demuxer
/// then stops reading; null at the end. The caller frees it with `stage.free`.
pub fn readPacketOf(self: *Demuxer, stream_index: usize) av.Error!?*av.Packet {
    for (self.format_context.streams[0..self.streamCount()], 0..) |av_stream, index| {
        if (index != stream_index) {
            av_stream.discard = .ALL;
        }
    }

    while (try self.readPacket()) |packet| {
        if (packet.stream_index == stream_index) {
            return packet;
        }
        stage.free(packet);
    }

    return null;
}

/// The next packet of any stream, in that stream's time base; null at the end.
/// The caller frees it with `stage.free`.
pub fn readPacket(self: *Demuxer) av.Error!?*av.Packet {
    const packet = try stage.allocPacket();

    self.format_context.read_frame(packet) catch |err| {
        stage.free(packet);
        switch (err) {
            error.EndOfFile => {
                return null;
            },
            else => {
                return err;
            },
        }
    };

    packet.time_base = self.format_context.streams[@intCast(packet.stream_index)].time_base;
    return packet;
}

/// Probing decodes a frame of some streams, PNG's for one, so it gets the decoders' pixel cap.
fn findStreamInfo(format_context: *av.FormatContext) av.Error!void {
    const max_pixels = std.fmt.comptimePrint("{d}", .{codec.max_pixel_count});

    const stream_options = try std.heap.c_allocator.alloc(av.Dictionary.Mutable, format_context.nb_streams);
    defer std.heap.c_allocator.free(stream_options);
    @memset(stream_options, .empty);
    defer for (stream_options) |options| {
        options.free();
    };

    for (stream_options) |*options| {
        try options.set("max_pixels", max_pixels, .{});
    }

    try format_context.find_stream_info(stream_options.ptr);
}

fn outputFor(outputs: []const ?*stage.PacketQueue, stream_index: usize) ?*stage.PacketQueue {
    if (stream_index >= outputs.len) {
        return null;
    }

    return outputs[stream_index];
}

fn readStream(userdata: ?*anyopaque, buffer: [*:0]u8, size: c_int) callconv(.c) c_int {
    const input: *Io.Reader = @ptrCast(@alignCast(userdata));
    return readAvailable(input, buffer[0..@intCast(size)]);
}

fn readFile(userdata: ?*anyopaque, buffer: [*:0]u8, size: c_int) callconv(.c) c_int {
    const file_reader: *Io.File.Reader = @ptrCast(@alignCast(userdata));
    return readAvailable(&file_reader.interface, buffer[0..@intCast(size)]);
}

/// Returns what `input` has without waiting for a full buffer, which keeps live streams responsive.
fn readAvailable(input: *Io.Reader, buffer: []u8) c_int {
    if (input.bufferedLen() == 0) {
        input.fillMore() catch |err| switch (err) {
            error.EndOfStream => {
                return @backingInt(av.ERROR.EOF);
            },
            error.ReadFailed => {
                return @backingInt(av.ERROR.EXTERNAL);
            },
        };
    }

    const available = input.buffered();
    const count = @min(available.len, buffer.len);
    @memcpy(buffer[0..count], available[0..count]);
    input.toss(count);
    return @intCast(count);
}

fn readMemory(userdata: ?*anyopaque, buffer: [*:0]u8, size: c_int) callconv(.c) c_int {
    const memory: *Memory = @ptrCast(@alignCast(userdata));
    std.debug.assert(memory.position <= memory.bytes.len);

    const remaining = memory.bytes[memory.position..];
    if (remaining.len == 0) {
        return @backingInt(av.ERROR.EOF);
    }

    const count = @min(remaining.len, @as(usize, @intCast(size)));
    @memcpy(buffer[0..count], remaining[0..count]);
    memory.position += count;
    return @intCast(count);
}

fn seekMemory(userdata: ?*anyopaque, offset: i64, whence: av.SEEK) callconv(.c) i64 {
    const memory: *Memory = @ptrCast(@alignCast(userdata));

    const position = custom_io.seekPosition(memory.position, memory.bytes.len, offset, whence) orelse {
        return @backingInt(av.ERROR.EXTERNAL);
    };
    if (!whence.SIZE) {
        memory.position = position;
    }
    return @intCast(position);
}

fn seekFile(userdata: ?*anyopaque, offset: i64, whence: av.SEEK) callconv(.c) i64 {
    const file_reader: *Io.File.Reader = @ptrCast(@alignCast(userdata));

    const position = seekPosition(file_reader, offset, whence) catch {
        return @backingInt(av.ERROR.EXTERNAL);
    };
    return @intCast(position);
}

fn seekPosition(file_reader: *Io.File.Reader, offset: i64, whence: av.SEEK) !u64 {
    const size = try file_reader.getSize();
    const position = custom_io.seekPosition(@intCast(file_reader.logicalPos()), @intCast(size), offset, whence) orelse {
        return error.Unseekable;
    };
    if (!whence.SIZE) {
        try file_reader.seekTo(position);
    }

    return position;
}

test "probes the streams of an mp4" {
    var input: Io.Reader = .fixed(conformance.earth_mp4);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    try testing.expectEqualStrings("mov,mp4,m4a,3gp,3g2,mj2", demuxer.formatName());
    try testing.expectEqual(2, demuxer.streamCount());

    const video = demuxer.stream(try demuxer.bestStream(.VIDEO));
    try testing.expectEqual(av.MediaType.VIDEO, video.media_type);
    try testing.expectEqual(av.Codec.ID.H264, video.codec_id);
    try testing.expectEqual(1280, video.width);
    try testing.expectEqual(720, video.height);
    try testing.expectEqual(av.PixelFormat.YUV420P, video.pixel_format);
    try testing.expectEqual(av.Rational{ .num = 30, .den = 1 }, video.frame_rate);
    try testing.expect(video.bit_rate > 0);
    try testing.expect(video.maybe_parameters != null);

    const audio = demuxer.stream(try demuxer.bestStream(.AUDIO));
    try testing.expectEqual(av.Codec.ID.AAC, audio.codec_id);
}

test "sends every video packet with its timestamps and keyframe flags" {
    const io = testing.io;

    var input: Io.Reader = .fixed(conformance.earth_mp4);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    const video_index = try demuxer.bestStream(.VIDEO);
    const time_base = demuxer.stream(video_index).time_base;

    var buffer: [8]*av.Packet = undefined;
    var video_packets: stage.PacketQueue = .init(&buffer);

    var outputs: [2]?*stage.PacketQueue = @splat(null);
    outputs[video_index] = &video_packets;

    var demuxing = try io.concurrent(run, .{ &demuxer, io, &outputs });

    var packet_count: usize = 0;
    var keyframe_count: usize = 0;
    var byte_count: usize = 0;
    var previous_dts: i64 = std.math.minInt(i64);
    while (try stage.receive(*av.Packet, io, &video_packets)) |packet| {
        defer stage.free(packet);

        try testing.expectEqual(video_index, @as(usize, @intCast(packet.stream_index)));
        try testing.expectEqual(time_base, packet.time_base);
        try testing.expect(packet.dts > previous_dts);
        previous_dts = packet.dts;

        if (packet.flags & av.Packet.FLAG_KEY != 0) {
            keyframe_count += 1;
        }
        byte_count += @intCast(packet.size);
        packet_count += 1;
    }

    try demuxing.await(io);
    try testing.expectEqual(901, packet_count);
    try testing.expect(keyframe_count > 1);
    try testing.expect(byte_count > 9_000_000);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "an input that names another file cannot open it" {
    // The concat demuxer resolves this path against the working directory, where the zig build's tests run.
    var input: Io.Reader = .fixed("ffconcat version 1.0\nfile src/conformance/samples/sample.wav\n");
    if (Demuxer.init(&input, .autodetect)) |opened| {
        var demuxer = opened;
        demuxer.deinit();
        return error.TestExpectedError;
    } else |_| {}
}

test "an mp4 with its index at the end gives every packet from memory, not from a stream" {
    var memory: Memory = .init(conformance.index_at_end_mp4);
    var demuxer: Demuxer = try .initMemory(&memory, .autodetect);
    defer demuxer.deinit();

    const video = demuxer.stream(try demuxer.bestStream(.VIDEO));
    try testing.expectEqual(conformance.index_at_end_width, video.width);
    try testing.expectEqual(conformance.index_at_end_height, video.height);
    try testing.expectEqual(conformance.index_at_end_frame_count, try countVideoPackets(&demuxer));

    var input: Io.Reader = .fixed(conformance.index_at_end_mp4);
    var unseekable: Demuxer = try .init(&input, .autodetect);
    defer unseekable.deinit();

    try testing.expectError(error.InvalidData, countVideoPackets(&unseekable));
}

fn countVideoPackets(demuxer: *Demuxer) !usize {
    const io = testing.io;

    var buffer: [8]*av.Packet = undefined;
    var video_packets: stage.PacketQueue = .init(&buffer);
    var outputs: [1]?*stage.PacketQueue = .{&video_packets};
    try testing.expectEqual(0, try demuxer.bestStream(.VIDEO));

    var demuxing = try io.concurrent(run, .{ demuxer, io, &outputs });

    var packet_count: usize = 0;
    while (try stage.receive(*av.Packet, io, &video_packets)) |packet| {
        stage.free(packet);
        packet_count += 1;
    }

    try demuxing.await(io);
    return packet_count;
}

test "memory seeks stay inside the bytes" {
    var memory: Memory = .init("0123456789");

    try testing.expectEqual(10, seekMemory(&memory, 0, .{ .mode = .SET, .SIZE = true, .FORCE = false }));
    try testing.expectEqual(7, seekMemory(&memory, -3, .{ .mode = .END, .SIZE = false, .FORCE = false }));
    try testing.expectEqual(9, seekMemory(&memory, 2, .{ .mode = .CUR, .SIZE = false, .FORCE = false }));
    try testing.expect(seekMemory(&memory, 2, .{ .mode = .CUR, .SIZE = false, .FORCE = false }) < 0);
    try testing.expect(seekMemory(&memory, -1, .{ .mode = .SET, .SIZE = false, .FORCE = false }) < 0);
    try testing.expectEqual(9, memory.position);
}

test "rejects data that is not a container" {
    var input: Io.Reader = .fixed("definitely not a media container, just a sentence");
    try testing.expectError(error.InvalidData, Demuxer.init(&input, .autodetect));
}

test "rejects unknown demuxer options" {
    var input: Io.Reader = .fixed(conformance.testsrc2_h264_yuv);
    try testing.expectError(error.OptionNotFound, Demuxer.init(&input, .{
        .maybe_format_name = "rawvideo",
        .format_options = &.{
            .{ .key = "video_size", .value = "64x48" },
            .{ .key = "no_such_option", .value = "1" },
        },
    }));
}
