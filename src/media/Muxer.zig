const std = @import("std");
const Io = std.Io;
const av = @import("av");
const testing = std.testing;
const conformance = @import("conformance");

const Demuxer = @import("Demuxer.zig");
const Option = @import("Option.zig");
const Stream = @import("Stream.zig");
const custom_io = @import("custom_io.zig");
const stage = @import("stage.zig");
const media_testing = @import("testing.zig");

const Muxer = @This();

format_context: *av.FormatContext,
io_context: *av.IOContext,
/// Flushed once the trailer is written; null when writing to `Memory`.
maybe_output: ?*Io.Writer,
header_written: bool,
packet_counts: [max_streams]usize,

pub const max_streams = 16;

pub const Error = av.Error || Io.Cancelable || Io.ConcurrentError || error{WriteFailed};

/// Writes a container named `format_name`, such as "matroska", "mpegts" or "mp4",
/// to `output`, which must outlive the muxer. The output is not seekable, so "mp4"
/// needs `movflags=frag_keyframe+empty_moov`, and WAV leaves its sizes unknown;
/// `initMemory` has neither limit.
pub fn init(output: *Io.Writer, format_name: [*:0]const u8) av.Error!Muxer {
    return open(output, writeOutput, null, format_name, output);
}

/// A container written into memory the muxer can seek in, so formats that go back to
/// their header at the end, such as WAV sizes or an MP4 index, come out complete.
pub const Memory = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8),
    position: usize,

    pub fn init(allocator: std.mem.Allocator) Memory {
        return .{ .allocator = allocator, .bytes = .empty, .position = 0 };
    }

    pub fn deinit(self: *Memory) void {
        self.bytes.deinit(self.allocator);
    }

    /// The container so far, complete once `run` returns.
    pub fn written(self: *const Memory) []const u8 {
        return self.bytes.items;
    }
};

/// Like `init`, but writes to `memory`, which must outlive the muxer.
pub fn initMemory(memory: *Memory, format_name: [*:0]const u8) av.Error!Muxer {
    return open(memory, writeMemory, seekMemory, format_name, null);
}

fn open(
    userdata: *anyopaque,
    write: custom_io.WriteCallback,
    maybe_seek: ?custom_io.SeekCallback,
    format_name: [*:0]const u8,
    maybe_output: ?*Io.Writer,
) av.Error!Muxer {
    const io_context = try custom_io.alloc(.writable, userdata, null, write, maybe_seek);
    errdefer custom_io.free(io_context);

    const format_context = try av.FormatContext.alloc_output(format_name);
    format_context.pb = io_context;
    format_context.flags |= av.FormatContext.FLAG_CUSTOM_IO;

    return .{
        .format_context = format_context,
        .io_context = io_context,
        .maybe_output = maybe_output,
        .header_written = false,
        .packet_counts = @splat(0),
    };
}

pub fn deinit(self: *Muxer) void {
    self.format_context.free();
    custom_io.free(self.io_context);
}

/// Whether encoders feeding this container must set `Encoder.Options.global_header`.
pub fn needsGlobalHeader(self: *const Muxer) bool {
    return self.format_context.oformat.flags & av.OutputFormat.FLAG_GLOBAL_HEADER != 0;
}

pub fn streamCount(self: *const Muxer) usize {
    return self.format_context.nb_streams;
}

/// Packets written so far to the stream `stream_index`.
pub fn packetCount(self: *const Muxer, stream_index: usize) usize {
    std.debug.assert(stream_index < self.streamCount());

    return self.packet_counts[stream_index];
}

/// Adds a stream described by a demuxer or an encoder, and returns its index.
pub fn addStream(self: *Muxer, identity: Stream) (av.Error || error{ MissingCodecParameters, TooManyStreams })!usize {
    std.debug.assert(!self.header_written);

    const parameters = identity.maybe_parameters orelse return error.MissingCodecParameters;
    if (self.streamCount() == max_streams) {
        return error.TooManyStreams;
    }

    const av_stream = try self.format_context.new_stream();
    try av_stream.codecpar.copy(parameters);
    // The tag is the input container's name for the codec, which this container may not accept.
    av_stream.codecpar.codec_tag = 0;
    av_stream.time_base = identity.time_base;
    av_stream.avg_frame_rate = identity.frame_rate;

    return self.streamCount() - 1;
}

/// Writes the container header once every stream is added. Fails with
/// `error.OptionNotFound` when the muxer does not know one of `format_options`.
pub fn writeHeader(self: *Muxer, format_options: []const Option) av.Error!void {
    std.debug.assert(!self.header_written);
    std.debug.assert(self.streamCount() > 0);

    var dictionary = try Option.dictionary(format_options);
    defer dictionary.free();

    try self.format_context.write_header(&dictionary);
    try Option.rejectUnused(dictionary);
    self.header_written = true;
}

/// Writes the packets of `inputs[stream_index]` until every input has finished,
/// then the trailer, and flushes the output. Packets are taken as they arrive, from
/// whichever input has one, and ffmpeg's interleaving puts them in time order.
pub fn run(self: *Muxer, io: Io, inputs: []const *stage.PacketQueue) Error!void {
    std.debug.assert(self.header_written);
    std.debug.assert(inputs.len == self.streamCount());

    // Waiting on one input while a producer is blocked on another would deadlock,
    // as when the audio of a clip ends long before its video; one queue fed by all
    // of them never waits on a particular input.
    var merged_buffer: [merged_capacity]*av.Packet = undefined;
    var merged: stage.PacketQueue = .init(&merged_buffer);
    var open_input_count: std.atomic.Value(usize) = .init(inputs.len);

    var forwarding: Io.Group = .init;
    defer forwarding.cancel(io);
    defer stage.closeInput(io, &merged);

    for (inputs, 0..) |input, stream_index| {
        forwarding.concurrent(io, forward, .{ io, input, stream_index, &merged, &open_input_count }) catch |err| {
            for (inputs[stream_index..]) |unforwarded_input| {
                stage.closeInput(io, unforwarded_input);
            }
            return err;
        };
    }

    while (try stage.receive(*av.Packet, io, &merged)) |packet| {
        defer stage.free(packet);

        self.writePacket(packet) catch |err| {
            return self.outputOr(err);
        };
    }

    self.format_context.write_trailer() catch |err| {
        return self.outputOr(err);
    };

    self.io_context.flush();
    if (self.io_context.@"error" < 0) {
        return error.WriteFailed;
    }

    if (self.maybe_output) |output| {
        try output.flush();
    }
}

const merged_capacity = 16;

/// Moves the packets of `input` to `merged`, tagged with `stream_index`; the last
/// input to finish closes `merged`.
fn forward(io: Io, input: *stage.PacketQueue, stream_index: usize, merged: *stage.PacketQueue, open_input_count: *std.atomic.Value(usize)) Io.Cancelable!void {
    defer {
        if (open_input_count.fetchSub(1, .acq_rel) == 1) {
            merged.close(io);
        }
    }
    defer stage.closeInput(io, input);

    while (try stage.receive(*av.Packet, io, input)) |packet| {
        packet.stream_index = @intCast(stream_index);
        if (!try stage.send(io, merged, packet)) {
            return;
        }
    }
}

/// ffmpeg reports a failing `output` as a generic error; name it.
fn outputOr(self: *const Muxer, err: av.Error) Error {
    if (self.io_context.@"error" < 0) {
        return error.WriteFailed;
    }

    return err;
}

fn writePacket(self: *Muxer, packet: *av.Packet) av.Error!void {
    const stream_index: usize = @intCast(packet.stream_index);
    // write_header may have replaced the time base addStream asked for.
    const stream_time_base = self.format_context.streams[stream_index].time_base;

    packet.rescale_ts(packet.time_base, stream_time_base);
    packet.time_base = stream_time_base;
    packet.pos = -1;

    try self.format_context.interleaved_write_frame(packet);
    self.packet_counts[stream_index] += 1;
}

fn writeOutput(userdata: ?*anyopaque, buffer: [*:0]const u8, size: c_int) callconv(.c) c_int {
    const output: *Io.Writer = @ptrCast(@alignCast(userdata));
    output.writeAll(buffer[0..@intCast(size)]) catch {
        return @backingInt(av.ERROR.EXTERNAL);
    };
    return size;
}

fn writeMemory(userdata: ?*anyopaque, buffer: [*:0]const u8, size: c_int) callconv(.c) c_int {
    const memory: *Memory = @ptrCast(@alignCast(userdata));
    const data = buffer[0..@intCast(size)];

    const end = memory.position + data.len;
    if (end > memory.bytes.items.len) {
        memory.bytes.resize(memory.allocator, end) catch {
            return @backingInt(av.ERROR.EXTERNAL);
        };
    }
    @memcpy(memory.bytes.items[memory.position..end], data);
    memory.position = end;
    return size;
}

fn seekMemory(userdata: ?*anyopaque, offset: i64, whence: av.SEEK) callconv(.c) i64 {
    const memory: *Memory = @ptrCast(@alignCast(userdata));

    const position = custom_io.seekPosition(memory.position, memory.bytes.items.len, offset, whence) orelse {
        return @backingInt(av.ERROR.EXTERNAL);
    };
    if (!whence.SIZE) {
        memory.position = position;
    }
    return @intCast(position);
}

test "an mp4 written to memory gets its index, and reads back whole" {
    const remuxed = try media_testing.remux(conformance.index_at_end_mp4, "mp4", &.{});
    defer testing.allocator.free(remuxed);

    const timings = try media_testing.packetTimings(remuxed);
    defer testing.allocator.free(timings);

    try testing.expectEqual(conformance.index_at_end_frame_count, timings.len);
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "memory writes overwrite what a seek went back to" {
    var memory: Memory = .init(testing.allocator);
    defer memory.deinit();

    try testing.expectEqual(4, writeMemory(&memory, "abcd", 4));
    try testing.expectEqual(1, seekMemory(&memory, 1, .{ .mode = .SET, .SIZE = false, .FORCE = false }));
    try testing.expectEqual(1, writeMemory(&memory, "X", 1));
    try testing.expectEqual(4, seekMemory(&memory, 0, .{ .mode = .END, .SIZE = false, .FORCE = false }));
    try testing.expectEqual(1, writeMemory(&memory, "e", 1));
    try testing.expectEqualStrings("aXcde", memory.written());
    try testing.expect(seekMemory(&memory, 1, .{ .mode = .END, .SIZE = false, .FORCE = false }) < 0);
}

test "remuxing keeps every packet's timestamps and keyframe flag, audio included" {
    const remuxed = try media_testing.remux(conformance.earth_mp4, "mp4", &.{.{ .key = "movflags", .value = "frag_keyframe+empty_moov" }});
    defer testing.allocator.free(remuxed);

    const source_timings = try media_testing.packetTimings(conformance.earth_mp4);
    defer testing.allocator.free(source_timings);

    const remuxed_timings = try media_testing.packetTimings(remuxed);
    defer testing.allocator.free(remuxed_timings);

    // MP4 shifts every stream by the same amount so that the first dts is not negative,
    // so what must survive is each packet's offset from that shift, identical for all streams.
    var shifts: [2]media_testing.PacketTiming = undefined;
    for ([_]av.MediaType{ .VIDEO, .AUDIO }, &shifts) |media_type, *shift| {
        var source_index: usize = 0;
        var remuxed_index: usize = 0;
        var compared_count: usize = 0;

        while (media_testing.nextOfType(source_timings, &source_index, media_type)) |source| {
            const remuxed_packet = media_testing.nextOfType(remuxed_timings, &remuxed_index, media_type) orelse return error.TestMissingPacket;
            const time_base = remuxed_packet.time_base;

            const packet_shift: media_testing.PacketTiming = .{
                .media_type = media_type,
                .pts = remuxed_packet.pts - av.Rational.rescale_q(source.pts, source.time_base, time_base),
                .dts = remuxed_packet.dts - av.Rational.rescale_q(source.dts, source.time_base, time_base),
                .time_base = time_base,
                .key_frame = source.key_frame,
            };
            // Fragmented MP4 has no edit list, so it stretches the first audio sample over
            // the shift instead of moving it; the audio shift is only visible from the second packet.
            if (media_type == .AUDIO and compared_count == 0) {
                compared_count += 1;
                continue;
            }
            if (compared_count == 0 or (media_type == .AUDIO and compared_count == 1)) {
                shift.* = packet_shift;
            }

            try testing.expectEqual(source.key_frame, remuxed_packet.key_frame);
            try testing.expectEqual(shift.dts, packet_shift.dts);
            try testing.expectEqual(shift.dts, packet_shift.pts);
            compared_count += 1;
        }

        try testing.expectEqual(null, media_testing.nextOfType(remuxed_timings, &remuxed_index, media_type));
        try testing.expect(compared_count > 0);
        if (media_type == .VIDEO) {
            try testing.expectEqual(901, compared_count);
        }
    }

    try testing.expectEqual(.eq, av.Rational.compare_ts(shifts[0].dts, shifts[0].time_base, shifts[1].dts, shifts[1].time_base));
    try testing.expectEqual(0, stage.live_items.load(.monotonic));
}

test "unknown options are rejected when the header is written" {
    var input: Io.Reader = .fixed(conformance.earth_mp4);
    var demuxer: Demuxer = try .init(&input, .autodetect);
    defer demuxer.deinit();

    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();

    var muxer: Muxer = try .init(&output.writer, "matroska");
    defer muxer.deinit();

    _ = try muxer.addStream(demuxer.stream(try demuxer.bestStream(.VIDEO)));
    try testing.expectError(error.OptionNotFound, muxer.writeHeader(&.{.{ .key = "no_such_option", .value = "1" }}));
}
