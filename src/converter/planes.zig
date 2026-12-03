//! The layout of a picture's planes, from its pixel format's descriptor.

const std = @import("std");
const av = @import("av");

pub fn planeCount(descriptor: *const av.PixFmtDescriptor) usize {
    var count: usize = 0;
    for (descriptor.comp[0..descriptor.nb_components]) |component| {
        count = @max(count, @as(usize, @intCast(component.plane)) + 1);
    }
    return count;
}

/// Width and height in pixels of plane `plane_index` of `frame`: chroma planes are subsampled.
pub fn planeSize(descriptor: *const av.PixFmtDescriptor, plane_index: usize, frame: *const av.Frame) struct { usize, usize } {
    const width: usize = @intCast(frame.width);
    const height: usize = @intCast(frame.height);
    if (plane_index != 1 and plane_index != 2) {
        return .{ width, height };
    }

    return .{
        std.math.divCeil(usize, width, @as(usize, 1) << @intCast(descriptor.log2_chroma_w)) catch unreachable,
        std.math.divCeil(usize, height, @as(usize, 1) << @intCast(descriptor.log2_chroma_h)) catch unreachable,
    };
}

/// Bytes from one pixel to the next in plane `plane_index`.
pub fn bytesPerPixel(descriptor: *const av.PixFmtDescriptor, plane_index: usize) usize {
    var step: usize = 0;
    for (descriptor.comp[0..descriptor.nb_components]) |component| {
        if (component.plane == plane_index) {
            step = @max(step, @as(usize, @intCast(component.step)));
        }
    }
    std.debug.assert(step > 0);
    return step;
}
