//! Helpers for the converter tests.

const av = @import("av");
const media = @import("media");

const Sample = @import("Sample.zig");

const stage = media.stage;

pub fn videoFrame(width: u32, height: u32, pixel_format: av.PixelFormat) !*av.Frame {
    const frame = try stage.allocFrame();
    errdefer stage.free(frame);

    frame.width = @intCast(width);
    frame.height = @intCast(height);
    frame.format = .{ .pixel = pixel_format };
    try frame.get_buffer(0);
    return frame;
}

/// Silence, starting `first_sample` samples into the stream.
pub fn audioFrame(format: Sample.Format, first_sample: usize, sample_count: usize) !*av.Frame {
    const frame = try stage.allocFrame();
    errdefer stage.free(frame);

    frame.nb_samples = @intCast(sample_count);
    frame.format = .{ .sample = format.sample_format };
    frame.sample_rate = @intCast(format.sample_rate);
    frame.ch_layout = .from_channel_count(@intCast(format.channel_count));
    try frame.get_buffer(0);

    const plane_count: usize = @intCast(planeCount(format));
    const plane_size: usize = @intCast(frame.linesize[0]);
    for (frame.extended_data[0..plane_count]) |plane| {
        @memset(plane[0..plane_size], 0);
    }

    frame.pts = @intCast(first_sample);
    frame.time_base = .{ .num = 1, .den = @intCast(format.sample_rate) };
    return frame;
}

fn planeCount(format: Sample.Format) u32 {
    if (format.sample_format.is_planar()) {
        return format.channel_count;
    }

    return 1;
}
