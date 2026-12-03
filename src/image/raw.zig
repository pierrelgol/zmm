//! Raw frames as bytes: each plane's rows tightly packed, without ffmpeg's row padding.

const std = @import("std");
const Io = std.Io;
const av = @import("av");

pub fn writeFrame(output: *Io.Writer, frame: *const av.Frame) (av.Error || Io.Writer.Error)!void {
    const pixel_format = frame.format.pixel;
    const linesizes = try av.image.fill_linesizes(pixel_format, frame.width);

    var plane_linesizes: [4]isize = undefined;
    for (&plane_linesizes, linesizes) |*plane_linesize, linesize| {
        plane_linesize.* = linesize;
    }

    const plane_sizes = try av.image.fill_plane_sizes(pixel_format, frame.height, plane_linesizes);

    for (plane_sizes, linesizes, 0..) |plane_size, linesize, plane_index| {
        if (plane_size == 0) {
            break;
        }

        const row_size: usize = @intCast(linesize);
        const stride: usize = @intCast(frame.linesize[plane_index]);
        std.debug.assert(row_size <= stride);

        for (0..plane_size / row_size) |row_index| {
            const row_start = row_index * stride;
            try output.writeAll(frame.data[plane_index][row_start .. row_start + row_size]);
        }
    }
}
