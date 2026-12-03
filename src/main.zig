const std = @import("std");
const Io = std.Io;
const zmm = @import("zmm");
const log = std.log.scoped(.demo);

/// Re-encodes the video of any container to H.264 and copies its audio, in fragmented MP4:
/// zmm <input> <output.mp4>
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    zmm.av.LOG.set_level(.ERROR);

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        log.debug("usage: {s} <input> <output.mp4>", .{args[0]});
        return error.InvalidArguments;
    }

    const input_file = try Io.Dir.cwd().openFile(io, args[1], .{});
    defer input_file.close(io);

    const output_file = try Io.Dir.cwd().createFile(io, args[2], .{});
    defer output_file.close(io);

    var input_buffer: [64 * 1024]u8 = undefined;
    var input = input_file.reader(io, &input_buffer);

    var output_buffer: [64 * 1024]u8 = undefined;
    var output = output_file.writer(io, &output_buffer);

    var demuxer: zmm.media.Demuxer = try .initFile(&input, .autodetect);
    defer demuxer.deinit();

    log.debug("{s}: {s}\n", .{ args[1], demuxer.formatName() });
    for (0..demuxer.streamCount()) |stream_index| {
        const stream = demuxer.stream(stream_index);
        log.debug("  stream {d}: {t} {t} {d}x{d} {t} {d}/{d} fps {d} bit/s", .{
            stream_index,
            stream.media_type,
            stream.codec_id,
            stream.width,
            stream.height,
            stream.pixel_format,
            stream.frame_rate.num,
            stream.frame_rate.den,
            stream.bit_rate,
        });
    }

    var transcoder: zmm.video.Transcoder = try .init(&demuxer, &output.interface, .{
        .codec_id = .H264,
        .bit_rate = 2_000_000,
        .codec_options = &.{},
        // Two seconds at 30 fps, so the fragmented MP4 gets a fragment every two seconds.
        .keyframe_interval = 60,
        .threading = .default,
        .format_name = "mp4",
        .format_options = &.{.{ .key = "movflags", .value = "frag_keyframe+empty_moov" }},
        .copy_audio = true,
    });
    defer transcoder.deinit();

    const frame_count = try transcoder.run(io);

    log.debug("{s}: {d} frames re-encoded to H.264, audio copied", .{ args[2], frame_count });
}
