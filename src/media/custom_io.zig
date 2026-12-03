//! ffmpeg I/O contexts that read from and write to Zig readers and writers.

const std = @import("std");
const av = @import("av");

pub const ReadCallback = *const fn (?*anyopaque, [*:0]u8, c_int) callconv(.c) c_int;
pub const WriteCallback = *const fn (?*anyopaque, [*:0]const u8, c_int) callconv(.c) c_int;
pub const SeekCallback = *const fn (?*anyopaque, i64, av.SEEK) callconv(.c) i64;

const buffer_size = 32 * 1024;

pub fn alloc(
    write_flag: av.IOContext.WriteFlag,
    userdata: *anyopaque,
    maybe_read: ?ReadCallback,
    maybe_write: ?WriteCallback,
    maybe_seek: ?SeekCallback,
) error{OutOfMemory}!*av.IOContext {
    const buffer = try av.malloc(buffer_size);

    return av.IOContext.alloc(buffer, write_flag, userdata, maybe_read, maybe_write, maybe_seek) catch |err| {
        av.free(buffer.ptr);
        return err;
    };
}

/// The position a seek in a `size`-byte buffer lands on, or null outside it; with
/// `whence.SIZE`, the size itself.
pub fn seekPosition(position: usize, size: usize, offset: i64, whence: av.SEEK) ?usize {
    if (whence.SIZE) {
        return size;
    }

    const base: i64 = switch (whence.mode) {
        .SET => 0,
        .CUR => @intCast(position),
        .END => @intCast(size),
    };
    const target = std.math.add(i64, base, offset) catch return null;
    if (target < 0 or target > size) {
        return null;
    }

    return @intCast(target);
}

pub fn free(io_context: *av.IOContext) void {
    // ffmpeg may have swapped the buffer it was given for another one; this is the live one.
    av.free(io_context.buffer);
    io_context.free();
}
