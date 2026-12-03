//! Identity of a media stream: what decoders, encoders and muxers need to know about it.

const std = @import("std");
const av = @import("av");

const Stream = @This();

media_type: av.MediaType,
codec_id: av.Codec.ID,
width: u32,
height: u32,
pixel_format: av.PixelFormat,
frame_rate: av.Rational,
/// Zero for streams that are not audio.
sample_rate: u32,
channel_count: u32,
sample_format: av.SampleFormat,
/// Unit of the timestamps of this stream's packets and frames.
time_base: av.Rational,
/// Zero when the container does not say.
bit_rate: u64,
/// Everything else the codec needs, such as H.264's SPS and PPS. Owned by the
/// demuxer or encoder the identity came from, which must outlive its users.
maybe_parameters: ?*const av.Codec.Parameters,

pub fn init(av_stream: *const av.Stream) Stream {
    const parameters = av_stream.codecpar;

    return .{
        .media_type = parameters.codec_type,
        .codec_id = parameters.codec_id,
        .width = @intCast(parameters.width),
        .height = @intCast(parameters.height),
        .pixel_format = pixelFormat(parameters),
        .frame_rate = frameRate(av_stream),
        .sample_rate = @intCast(parameters.sample_rate),
        .channel_count = @intCast(parameters.ch_layout.nb_channels),
        .sample_format = sampleFormat(parameters),
        .time_base = av_stream.time_base,
        .bit_rate = @intCast(@max(parameters.bit_rate, 0)),
        .maybe_parameters = parameters,
    };
}

/// Headerless formats such as rawvideo only know the nominal rate, not the average.
fn frameRate(av_stream: *const av.Stream) av.Rational {
    if (av_stream.codecpar.codec_type != .VIDEO or isValidRate(av_stream.avg_frame_rate)) {
        return av_stream.avg_frame_rate;
    }

    return av_stream.r_frame_rate;
}

fn isValidRate(rate: av.Rational) bool {
    return rate.num > 0 and rate.den > 0;
}

fn pixelFormat(parameters: *const av.Codec.Parameters) av.PixelFormat {
    if (parameters.codec_type != .VIDEO) {
        return .NONE;
    }

    return @fromBackingInt(@intCast(parameters.format));
}

fn sampleFormat(parameters: *const av.Codec.Parameters) av.SampleFormat {
    if (parameters.codec_type != .AUDIO) {
        return .NONE;
    }

    return @fromBackingInt(@intCast(parameters.format));
}
