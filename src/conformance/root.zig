//! Media samples with the decodes of a reference ffmpeg, for tests across the packages.

const builtin = @import("builtin");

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

/// 30 frames of 320x240 testsrc2 in an MP4 with its index after the media, as phones and
/// cameras write it, and bigger than ffmpeg's read buffer so reaching the index needs a seek:
/// Homebrew ffmpeg 9.0.2, `-c:v libx264 -pix_fmt yuv420p` without `+faststart`.
pub const index_at_end_mp4 = @embedFile("samples/testsrc2_320x240_30f_index_at_end.mp4");
pub const index_at_end_width = 320;
pub const index_at_end_height = 240;
pub const index_at_end_frame_count = 30;

/// 10 frames of 320x240 testsrc2 at 10 fps as packed YUV420P, from Homebrew ffmpeg 9.0.2:
/// `ffmpeg -f lavfi -i testsrc2=size=320x240:rate=10 -frames:v 10 -pix_fmt yuv420p -f rawvideo`.
/// The encoding tests use it because hardware encoders such as NVENC refuse 64x48 frames.
pub const encode_clip_yuv = @embedFile("samples/testsrc2_320x240_10f.yuv");
pub const encode_clip_width = 320;
pub const encode_clip_height = 240;
pub const encode_clip_frame_size = encode_clip_width * encode_clip_height * 3 / 2;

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
    /// The same decode on x86_64, where FFmpeg's SIMD rounds float audio and the JPEG IDCT
    /// differently: the registry ffmpeg 9.0.1 CLI built by Bazel on Linux, same commands.
    /// Null when only `opus_head_f32le`'s tolerance holds there.
    maybe_x86_64_decoded_sha256: ?*const [64]u8,

    pub fn maybeExpectedSha256(sample: Sample) ?*const [64]u8 {
        if (builtin.cpu.arch == .x86_64) {
            return sample.maybe_x86_64_decoded_sha256;
        }

        return sample.decoded_sha256;
    }
};

pub const sample_png = @embedFile("samples/sample.png");
pub const sample4_opus = @embedFile("samples/sample4.opus");

/// The first MiB of Homebrew ffmpeg 9.0.2's `ffmpeg -i sample4.opus -f f32le -`.
pub const opus_head_f32le = @embedFile("samples/sample4_opus_head.f32");

/// Zig's compiler_rt defines cos, exp and log, and they win over glibc's in every Zig-linked
/// Linux binary, so opus moves by up to one float step there (1.19e-7 measured).
pub const opus_tolerance: f32 = 2.0e-7;
pub const sample_ppm = @embedFile("samples/sample.ppm");

pub const samples = [_]Sample{
    .{ .name = "sample.hevc", .bytes = @embedFile("samples/sample.hevc"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "5d43e331d3bbb1c63962db1be2307724159683edc8be8645016dfbf1929a5f25", .maybe_x86_64_decoded_sha256 = "5d43e331d3bbb1c63962db1be2307724159683edc8be8645016dfbf1929a5f25" },
    .{ .name = "sample.vp9", .bytes = @embedFile("samples/sample.vp9"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "ad4200bade478fa09c1d8c33f542fa1cd2c8d2ee7cde4b8f0010484d9cdd0266", .maybe_x86_64_decoded_sha256 = "ad4200bade478fa09c1d8c33f542fa1cd2c8d2ee7cde4b8f0010484d9cdd0266" },
    .{ .name = "sample.jpeg", .bytes = @embedFile("samples/sample.jpeg"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "1cc6a121fed527e1b5a0e19b92463d0c622a3314a98c20fa4e2f4422d98e48d3", .maybe_x86_64_decoded_sha256 = "bc5fa526ce6ac69745ff73f4b873833e97c2f2a513650663f5b014f7517feb01" },
    .{ .name = "sample.png", .bytes = sample_png, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "53ded223ad64c09d3077897db5b2a5f35fd1217ea691d779c450818007feb9fb", .maybe_x86_64_decoded_sha256 = "53ded223ad64c09d3077897db5b2a5f35fd1217ea691d779c450818007feb9fb" },
    .{ .name = "sample.ppm", .bytes = sample_ppm, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "0b5aa4c99c127d91bcad27ccf53f9ed3d8c71384faaf09f5aa3aa285189ee0bf", .maybe_x86_64_decoded_sha256 = "0b5aa4c99c127d91bcad27ccf53f9ed3d8c71384faaf09f5aa3aa285189ee0bf" },
    .{ .name = "sample.mp3", .bytes = @embedFile("samples/sample.mp3"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "effdb6ea3be3596636c5e0f16d6f7e59209a8a73984edc437e025dad11413f94", .maybe_x86_64_decoded_sha256 = "3729dac0d94c1044cb273ee0d8d2e485e4106f57530b3a9c601add75671379f4" },
    .{ .name = "sample.ogg", .bytes = @embedFile("samples/sample.ogg"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "e4aefa60c3cadafeb48bf5869332b4c93513ee23a6c48bb76037ee8a5f9f151a", .maybe_x86_64_decoded_sha256 = "dad290dbfe35d90949d47967d63240e7d449016e76010d3c4b77ce57677a1913" },
    .{ .name = "sample4.opus", .bytes = sample4_opus, .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "7e88ed9ce78f8d564c3ed7b4f0f1b57b3cc1be8a8478fb4d1d535efb47d127f9", .maybe_x86_64_decoded_sha256 = null },
    .{ .name = "sample.wav", .bytes = @embedFile("samples/sample.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "1b110d3ec2b5c4afe311e08bad933eb79a2de0e41c2d4faf76319c6777394b71", .maybe_x86_64_decoded_sha256 = "1b110d3ec2b5c4afe311e08bad933eb79a2de0e41c2d4faf76319c6777394b71" },
};
