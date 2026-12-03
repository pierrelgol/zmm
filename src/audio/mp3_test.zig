//! Bazel only: the zig build's LAME is compiled without //bazel:lame_undefined_shifts.patch
//! and traps in safe modes.

const audio = @import("audio");

test "a second of tone survives mp3" {
    try audio.testing.expectToneRoundTrip(.{ .codec_id = .MP3, .sample_format = .FLTP, .format_name = "mp3", .lossless = false });
}
