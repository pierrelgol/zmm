//! Pins the FFmpeg component set of //bazel:ffmpeg.bzl: zmm reads only through
//! custom IO, so network protocols and playlist demuxers must stay out.

const std = @import("std");
const testing = std.testing;

const av = @import("av");
const c = @import("ffmpeg_c");

test "the demuxers zmm reads are compiled in" {
    _ = try av.InputFormat.find("mov");
    _ = try av.InputFormat.find("matroska");
    _ = try av.InputFormat.find("ogg");
}

test "demuxers that open other files are left out" {
    try testing.expectError(error.DemuxerNotFound, av.InputFormat.find("hls"));
    try testing.expectError(error.DemuxerNotFound, av.InputFormat.find("concat"));
    try testing.expectError(error.DemuxerNotFound, av.InputFormat.find("dash"));
}

test "no protocol is compiled in" {
    try testing.expectEqual(null, c.avio_find_protocol_name("file:sample.mp4"));
    try testing.expectEqual(null, c.avio_find_protocol_name("http://example.com/sample.mp4"));
}

test "the speech encoder that needs an outside library is built" {
    const opus = try av.Codec.find_encoder(.OPUS);
    try testing.expectEqualStrings("libopus", std.mem.span(opus.name));
}
