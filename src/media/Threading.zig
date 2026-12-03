//! Threading settings shared by decoders and encoders.

const av = @import("av");

const Threading = @This();

thread_count: u16,
low_delay: bool,

/// One thread per core, frame threading allowed.
pub const default: Threading = .{
    .thread_count = 0,
    .low_delay = false,
};

pub fn apply(self: Threading, codec_context: *av.Codec.Context) void {
    codec_context.thread_count = self.thread_count;

    // Frame threading holds back one frame per thread, so low delay keeps slice threading only.
    if (self.low_delay) {
        codec_context.flags |= av.Codec.Context.FLAG_LOW_DELAY;
        codec_context.thread_type = av.Codec.Context.THREAD_SLICE;
    }
}
