//! Media samples with the decodes of a reference ffmpeg, for tests across the packages.

/// 30 s of 1280x720 H.264 High (B-frames) at 30 fps plus AAC audio, index at the front.
pub const earth_mp4 = @embedFile("samples/earth.mp4");

/// Homebrew ffmpeg 9.0.2: `ffmpeg -i earth.mp4 -map 0:a -f f32le -`, the AAC track decoded
/// to interleaved 32-bit float stereo at 48 kHz, with the encoder padding trimmed.
pub const earth_audio_f32le_sha256 = "c334c508d4dbc476fcd3c1966a81d7b8a5aaf761f85135741294487324f8db44";
pub const earth_audio_f32le_size = 11722240;

/// 10 frames of 64x48 testsrc2 at 10 fps, encoded by Homebrew ffmpeg 9.0.2 with
/// libx264 and libx265 (2 B-frames), each with that ffmpeg's decode as packed YUV420P.
pub const testsrc2_h264 = @embedFile("samples/testsrc2_64x48_10f.h264");
pub const testsrc2_h264_yuv = @embedFile("samples/testsrc2_64x48_10f_h264.yuv");
pub const testsrc2_hevc = @embedFile("samples/testsrc2_64x48_10f.hevc");
pub const testsrc2_hevc_yuv = @embedFile("samples/testsrc2_64x48_10f_hevc.yuv");
pub const testsrc2_width = 64;
pub const testsrc2_height = 48;
pub const testsrc2_frame_size = testsrc2_width * testsrc2_height * 3 / 2;

/// Samples in many formats, each with the SHA-256 of Homebrew ffmpeg 9.0.2's decode:
/// video and images with `-fps_mode passthrough -f rawvideo` (packed planes in the native pixel format),
/// audio with `-f f32le` or `-f s16le` (interleaved, in the native sample format).
pub const Sample = struct {
    name: []const u8,
    bytes: []const u8,
    media_type: enum { video, audio, image },
    /// Frames decoded before hashing; null decodes the whole stream.
    maybe_frame_limit: ?usize,
    decoded_sha256: *const [64]u8,
};

pub const sample_png = @embedFile("samples/sample.png");
pub const sample_ppm = @embedFile("samples/sample.ppm");

pub const samples = [_]Sample{
    .{ .name = "sample.hevc", .bytes = @embedFile("samples/sample.hevc"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "5d43e331d3bbb1c63962db1be2307724159683edc8be8645016dfbf1929a5f25" },
    .{ .name = "sample.vp9", .bytes = @embedFile("samples/sample.vp9"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "ad4200bade478fa09c1d8c33f542fa1cd2c8d2ee7cde4b8f0010484d9cdd0266" },
    .{ .name = "sample.jpeg", .bytes = @embedFile("samples/sample.jpeg"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "1cc6a121fed527e1b5a0e19b92463d0c622a3314a98c20fa4e2f4422d98e48d3" },
    .{ .name = "sample.png", .bytes = sample_png, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "53ded223ad64c09d3077897db5b2a5f35fd1217ea691d779c450818007feb9fb" },
    .{ .name = "sample.ppm", .bytes = sample_ppm, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "0b5aa4c99c127d91bcad27ccf53f9ed3d8c71384faaf09f5aa3aa285189ee0bf" },
    .{ .name = "sample.mp3", .bytes = @embedFile("samples/sample.mp3"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "effdb6ea3be3596636c5e0f16d6f7e59209a8a73984edc437e025dad11413f94" },
    .{ .name = "sample.ogg", .bytes = @embedFile("samples/sample.ogg"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "e4aefa60c3cadafeb48bf5869332b4c93513ee23a6c48bb76037ee8a5f9f151a" },
    .{ .name = "sample4.opus", .bytes = @embedFile("samples/sample4.opus"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "7e88ed9ce78f8d564c3ed7b4f0f1b57b3cc1be8a8478fb4d1d535efb47d127f9" },
    .{ .name = "sample.wav", .bytes = @embedFile("samples/sample.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "1b110d3ec2b5c4afe311e08bad933eb79a2de0e41c2d4faf76319c6777394b71" },
};

test {
    _ = @import("conformance.zig");
}
