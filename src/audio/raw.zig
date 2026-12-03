//! Raw audio as bytes: samples interleaved channel by channel, like `f32le` or `s16le`.

const std = @import("std");
const Io = std.Io;
const av = @import("av");

pub fn writeFrame(output: *Io.Writer, frame: *const av.Frame) Io.Writer.Error!void {
    const sample_format = frame.format.sample;
    const bytes_per_sample: usize = @intCast(sample_format.get_bytes_per_sample());
    const sample_count: usize = @intCast(frame.nb_samples);
    const channel_count: usize = @intCast(frame.ch_layout.nb_channels);
    std.debug.assert(bytes_per_sample > 0);

    if (!sample_format.is_planar()) {
        try output.writeAll(frame.extended_data[0][0 .. sample_count * channel_count * bytes_per_sample]);
        return;
    }

    for (0..sample_count) |sample_index| {
        const sample_start = sample_index * bytes_per_sample;
        for (frame.extended_data[0..channel_count]) |channel| {
            try output.writeAll(channel[sample_start .. sample_start + bytes_per_sample]);
        }
    }
}
