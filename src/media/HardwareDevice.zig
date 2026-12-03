//! A video hardware device that decoders can share: VideoToolbox on macOS, an NVIDIA
//! GPU through CUDA on Linux.

const builtin = @import("builtin");
const av = @import("av");

const HardwareDevice = @This();

buffer: *av.BufferRef,
device_type: av.HWDeviceType,

/// The platform's device; null when the machine has none, as a Linux host without an
/// NVIDIA GPU, or when it cannot be opened.
pub fn initPlatform() ?HardwareDevice {
    const device_type = platformDeviceType() orelse return null;
    const buffer = device_type.create_device() catch return null;
    return .{ .buffer = buffer, .device_type = device_type };
}

/// Decoders opened on the device hold their own reference, so it may go before them.
pub fn deinit(self: *HardwareDevice) void {
    var maybe_buffer: ?*av.BufferRef = self.buffer;
    av.av_buffer_unref(&maybe_buffer);
}

fn platformDeviceType() ?av.HWDeviceType {
    return switch (builtin.os.tag) {
        .macos => .VIDEOTOOLBOX,
        .linux => .CUDA,
        else => null,
    };
}
