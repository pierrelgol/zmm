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

/// 10 s of 320x240 testsrc2 at 10 fps in MPEG-4 Part 2 with 1 s of AAC, so the audio
/// ends long before the video, from Homebrew ffmpeg 9.0.2:
/// `ffmpeg -f lavfi -i testsrc2=s=320x240:r=10:d=10 -f lavfi -i sine=r=16000:d=1 -map 0 -map 1
/// -c:v mpeg4 -q:v 31 -c:a aac -b:a 24k -ac 1`, in Matroska.
pub const audio_ends_early_mkv = @embedFile("samples/sample_audio_ends_early.mkv");
pub const audio_ends_early_frame_count = 100;
pub const audio_ends_early_audio_packet_count = 17;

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
    /// Null when only a tolerance holds there (`opus_head_f32le`, `mp3_head_f32le`), as it
    /// also does in Debug builds, whose unoptimized float code rounds opus by a float step.
    maybe_x86_64_decoded_sha256: ?*const [64]u8,

    pub fn maybeExpectedSha256(sample: Sample) ?*const [64]u8 {
        if (builtin.cpu.arch == .x86_64 or isToleranceOnlyInDebug(sample)) {
            return sample.maybe_x86_64_decoded_sha256;
        }

        return sample.decoded_sha256;
    }

    fn isToleranceOnlyInDebug(sample: Sample) bool {
        return builtin.mode == .debug and sample.maybe_x86_64_decoded_sha256 == null;
    }
};

pub const sample_png = @embedFile("samples/sample.png");

/// testsrc2 at 1200x800 as HEIC from macOS's `sips -s format heic`: six 512x512 HEVC
/// tiles in a grid cropped to the picture, with Homebrew ffmpeg 9.0.2's composition,
/// `ffmpeg -i sample_grid.heic -frames:v 1 -f rawvideo` (YUVJ420P).
pub const sample_grid_heic = @embedFile("samples/sample_grid.heic");
pub const sample_grid_heic_sha256 = "21f46be44934877097a27e147c2d6751112e6b832af8e1941b3b1615aa4dee29";

/// testsrc2 at an iPhone photo's 4032x3024, written as HEIC by ImageIO: 48 tiles of
/// 512x512, the last column and row cropped. Same reference command.
pub const sample_grid_48_tiles_heic = @embedFile("samples/sample_grid_48_tiles.heic");
pub const sample_grid_48_tiles_heic_sha256 = "f5a040a6b4d379754be742ef786815737d9636cdacdcbf123ec07223dd779103";

/// The same picture written by ImageIO with EXIF orientation 6, which HEIF keeps as a
/// rotation of the grid: upright, it is 800x1200.
pub const sample_grid_rotated_heic = @embedFile("samples/sample_grid_rotated.heic");

/// 8 KB of valid black 1-bit PNG at 8200 x 8200, just over the pixel cap: 202 MB once
/// converted to RGB24. Without the cap it decodes.
pub const over_cap_png = @embedFile("samples/sample_8200x8200_1bit.png");
pub const sample4_opus = @embedFile("samples/sample4.opus");
pub const sample_mp3 = @embedFile("samples/sample.mp3");

/// The first MiB of Homebrew ffmpeg 9.0.2's `ffmpeg -i sample4.opus -f f32le -`.
pub const opus_head_f32le = @embedFile("samples/sample4_opus_head.f32");

/// Zig's compiler_rt defines cos, exp and log, and they win over glibc's in every Zig-linked
/// Linux binary, so opus moves by up to one float step there (1.19e-7 measured).
pub const opus_tolerance: f32 = 2.0e-7;

/// The first MiB of Homebrew ffmpeg 9.0.2's `ffmpeg -i sample.mp3 -f f32le -`.
pub const mp3_head_f32le = @embedFile("samples/sample_mp3_head.f32");

/// The zig build's ffmpeg 8.1.3 on x86_64 rounds mp3 with other SIMD than the registry
/// build: up to 7.45e-7 from the reference over the whole file (measured).
pub const mp3_tolerance: f32 = 1.0e-6;
pub const sample_ppm = @embedFile("samples/sample.ppm");

/// sample.png scaled to 224x224 RGB24 by Homebrew ffmpeg 9.0.2:
/// `ffmpeg -i sample.png -vf scale=224:224:flags=<filter> -pix_fmt rgb24 -f rawvideo`.
pub const ResizedSample = struct {
    filter: @EnumLiteral(),
    rgb24_sha256: *const [64]u8,
};

pub const resized_samples = [_]ResizedSample{
    .{ .filter = .bilinear, .rgb24_sha256 = "f6d712e5e3d047755fb959dd1fb729759396a8cb51d50e297a92ef1686c7533c" },
    .{ .filter = .bicubic, .rgb24_sha256 = "3bcdc12186538c3814721fa279345de53dda86cf67df15b8f151ab45248ad8cb" },
    .{ .filter = .lanczos, .rgb24_sha256 = "b681cefe991a284646d02930af464c275b17aa2adb3364c6fe8f0e0e8e5b95bd" },
    .{ .filter = .area, .rgb24_sha256 = "ee0390adc5c8f3c592a6168e5d74b27b2ae3a0e898238c93bc02325a5e7163a6" },
};
pub const sample_wav = @embedFile("samples/sample.wav");

/// Homebrew ffmpeg 9.0.2: `ffmpeg -i sample.wav -ar 16000 -ac 1 -f f32le`, what a speech
/// encoder takes, from 44.1 kHz stereo s16.
pub const sample_wav_16k_mono_f32le = @embedFile("samples/sample_wav_16k_mono.f32");

/// AV1 from SVT-AV1 4.3.0 (`-c:v libsvtav1 -preset 8 -g 5`, 10 frames of 320x240 testsrc2)
/// in WebM, and remuxed to MP4 with `-c copy`, decoded by `-c:v libdav1d`, which is
/// integer-exact on every architecture.
/// AV1 4:4:4 (High profile) from libaom 3 (`aomenc --profile=1 --cpu-used=8`, 5 frames
/// of 320x240 testsrc2 in yuv444p), remuxed to MP4 with `-c copy`, decoded by
/// `ffmpeg -c:v libdav1d -i sample_av1_444.mp4 -f rawvideo`. Neither NVDEC nor
/// VideoToolbox decodes 4:4:4 AV1, so on a device it takes the CPU fallback.
pub const sample_av1_444_mp4 = @embedFile("samples/sample_av1_444.mp4");
pub const sample_av1_444_sha256 = "d7b06f2f7d34eecc7d0ec8d99eaea185fbb6f0bfa46eb293c426def0e06b81fe";

/// 4:2:0 AV1 at 64x48 from libaom 3 (`aomenc --cpu-used=8`, 5 frames of testsrc2),
/// remuxed to MP4; dav1d's decode as above. VideoToolbox refuses a picture this small
/// when the hwaccel starts, as hardware without AV1 does, so it takes the CPU fallback.
pub const sample_av1_64x48_mp4 = @embedFile("samples/sample_av1_64x48.mp4");
pub const sample_av1_64x48_sha256 = "5ad7f4a876e2a22494f323d330a88f977adf2e84371f61aed56e0693264f1e29";

pub const av1_samples = [_]Sample{
    .{ .name = "sample_av1.webm", .bytes = @embedFile("samples/sample_av1.webm"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "f6b8555053dc4090b0874cdff67aa0ed543ab4e4552efb603e5f1b887db0eaff", .maybe_x86_64_decoded_sha256 = "f6b8555053dc4090b0874cdff67aa0ed543ab4e4552efb603e5f1b887db0eaff" },
    .{ .name = "sample_av1.mp4", .bytes = @embedFile("samples/sample_av1.mp4"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "f6b8555053dc4090b0874cdff67aa0ed543ab4e4552efb603e5f1b887db0eaff", .maybe_x86_64_decoded_sha256 = "f6b8555053dc4090b0874cdff67aa0ed543ab4e4552efb603e5f1b887db0eaff" },
};

pub const samples = [_]Sample{
    .{ .name = "sample.hevc", .bytes = @embedFile("samples/sample.hevc"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "5d43e331d3bbb1c63962db1be2307724159683edc8be8645016dfbf1929a5f25", .maybe_x86_64_decoded_sha256 = "5d43e331d3bbb1c63962db1be2307724159683edc8be8645016dfbf1929a5f25" },
    .{ .name = "sample.vp9", .bytes = @embedFile("samples/sample.vp9"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "ad4200bade478fa09c1d8c33f542fa1cd2c8d2ee7cde4b8f0010484d9cdd0266", .maybe_x86_64_decoded_sha256 = "ad4200bade478fa09c1d8c33f542fa1cd2c8d2ee7cde4b8f0010484d9cdd0266" },
    .{ .name = "sample.jpeg", .bytes = @embedFile("samples/sample.jpeg"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "1cc6a121fed527e1b5a0e19b92463d0c622a3314a98c20fa4e2f4422d98e48d3", .maybe_x86_64_decoded_sha256 = "bc5fa526ce6ac69745ff73f4b873833e97c2f2a513650663f5b014f7517feb01" },
    .{ .name = "sample.png", .bytes = sample_png, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "53ded223ad64c09d3077897db5b2a5f35fd1217ea691d779c450818007feb9fb", .maybe_x86_64_decoded_sha256 = "53ded223ad64c09d3077897db5b2a5f35fd1217ea691d779c450818007feb9fb" },
    .{ .name = "sample.ppm", .bytes = sample_ppm, .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "0b5aa4c99c127d91bcad27ccf53f9ed3d8c71384faaf09f5aa3aa285189ee0bf", .maybe_x86_64_decoded_sha256 = "0b5aa4c99c127d91bcad27ccf53f9ed3d8c71384faaf09f5aa3aa285189ee0bf" },
    .{ .name = "sample.mp3", .bytes = sample_mp3, .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "effdb6ea3be3596636c5e0f16d6f7e59209a8a73984edc437e025dad11413f94", .maybe_x86_64_decoded_sha256 = null },
    .{ .name = "sample.ogg", .bytes = @embedFile("samples/sample.ogg"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "e4aefa60c3cadafeb48bf5869332b4c93513ee23a6c48bb76037ee8a5f9f151a", .maybe_x86_64_decoded_sha256 = "dad290dbfe35d90949d47967d63240e7d449016e76010d3c4b77ce57677a1913" },
    .{ .name = "sample4.opus", .bytes = sample4_opus, .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "7e88ed9ce78f8d564c3ed7b4f0f1b57b3cc1be8a8478fb4d1d535efb47d127f9", .maybe_x86_64_decoded_sha256 = null },
    .{ .name = "sample.webp", .bytes = @embedFile("samples/sample.webp"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "9d6b02630216f275f621b770d2e0137709be6a2290438edf5a5c358d96f2cb9a", .maybe_x86_64_decoded_sha256 = "9d6b02630216f275f621b770d2e0137709be6a2290438edf5a5c358d96f2cb9a" },
    .{ .name = "sample_alpha.webp", .bytes = @embedFile("samples/sample_alpha.webp"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "a39c3c246dc7a99530bb16167b5bcaee27ea73ae558778c2c814c5fd958a3025", .maybe_x86_64_decoded_sha256 = "a39c3c246dc7a99530bb16167b5bcaee27ea73ae558778c2c814c5fd958a3025" },
    .{ .name = "sample.gif", .bytes = @embedFile("samples/sample.gif"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "4f18ac6c4abec1bb878c85bbff92b19cbea244bb34fbc44c9e3892939140b05b", .maybe_x86_64_decoded_sha256 = "4f18ac6c4abec1bb878c85bbff92b19cbea244bb34fbc44c9e3892939140b05b" },
    .{ .name = "sample.bmp", .bytes = @embedFile("samples/sample.bmp"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "bc34865d249dd668c82733386e209326014826bb85842ae1a6d6f8290bbc8d6e", .maybe_x86_64_decoded_sha256 = "bc34865d249dd668c82733386e209326014826bb85842ae1a6d6f8290bbc8d6e" },
    .{ .name = "sample.tiff", .bytes = @embedFile("samples/sample.tiff"), .media_type = .image, .maybe_frame_limit = null, .decoded_sha256 = "a1436a6ce2f2a14a5dec28c86b29d937f27bd3b1a3dce002b16cd9ed168c724e", .maybe_x86_64_decoded_sha256 = "a1436a6ce2f2a14a5dec28c86b29d937f27bd3b1a3dce002b16cd9ed168c724e" },
    .{ .name = "sample_alac.m4a", .bytes = @embedFile("samples/sample_alac.m4a"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "7835d85ce48cd877ab9ca395a3092398bdddba2feb430208c92b3a1c2cad297b", .maybe_x86_64_decoded_sha256 = "7835d85ce48cd877ab9ca395a3092398bdddba2feb430208c92b3a1c2cad297b" },
    .{ .name = "sample_f32.wav", .bytes = @embedFile("samples/sample_f32.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "105de69dd36d572ca1eb6cc635a45cee4f4072703677c112e456a6b16d8f6c2f", .maybe_x86_64_decoded_sha256 = "105de69dd36d572ca1eb6cc635a45cee4f4072703677c112e456a6b16d8f6c2f" },
    .{ .name = "sample_s24.wav", .bytes = @embedFile("samples/sample_s24.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "27738e5610a790877df1687bc513024fda613a8dd41b35fafe6a00a1021e8171", .maybe_x86_64_decoded_sha256 = "27738e5610a790877df1687bc513024fda613a8dd41b35fafe6a00a1021e8171" },
    .{ .name = "sample_mulaw.wav", .bytes = @embedFile("samples/sample_mulaw.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "a2b4f7e4310c3f008687683f1a81f3b065a8fdbe584fb711bdbf1bd3ca9c6498", .maybe_x86_64_decoded_sha256 = "a2b4f7e4310c3f008687683f1a81f3b065a8fdbe584fb711bdbf1bd3ca9c6498" },
    .{ .name = "sample.aiff", .bytes = @embedFile("samples/sample.aiff"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "7835d85ce48cd877ab9ca395a3092398bdddba2feb430208c92b3a1c2cad297b", .maybe_x86_64_decoded_sha256 = "7835d85ce48cd877ab9ca395a3092398bdddba2feb430208c92b3a1c2cad297b" },
    .{ .name = "sample_mpeg4.avi", .bytes = @embedFile("samples/sample_mpeg4.avi"), .media_type = .video, .maybe_frame_limit = null, .decoded_sha256 = "ca873280b7d37db5e4d11037c2055dff67243bf3f0be1ebe36932220e3be021f", .maybe_x86_64_decoded_sha256 = "ca873280b7d37db5e4d11037c2055dff67243bf3f0be1ebe36932220e3be021f" },
    .{ .name = "sample_alaw.wav", .bytes = @embedFile("samples/sample_alaw.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "14135c64a9cc5d0cfa5424e7886e5575e3528f3d8fdab5e333ac47093ddeee17", .maybe_x86_64_decoded_sha256 = "14135c64a9cc5d0cfa5424e7886e5575e3528f3d8fdab5e333ac47093ddeee17" },
    .{ .name = "sample.wav", .bytes = @embedFile("samples/sample.wav"), .media_type = .audio, .maybe_frame_limit = null, .decoded_sha256 = "1b110d3ec2b5c4afe311e08bad933eb79a2de0e41c2d4faf76319c6777394b71", .maybe_x86_64_decoded_sha256 = "1b110d3ec2b5c4afe311e08bad933eb79a2de0e41c2d4faf76319c6777394b71" },
};

/// Pictures stored turned, each with the SHA-256 of Homebrew ffmpeg 9.0.2's first frame
/// as RGB24, turned by the transform its orientation names: the eight EXIF orientations of
/// one 64x48 JPEG, then an MP4 whose display matrix turns it 90 degrees counterclockwise.
/// `ffmpeg -noautorotate -i <name> -vf format=rgb24,<transform> -f rawvideo`, with
/// hflip, vflip and transpose for the transforms.
pub const OrientedSample = struct {
    name: []const u8,
    bytes: []const u8,
    media_type: enum { video, image },
    upright_width: u32,
    upright_height: u32,
    upright_rgb24_sha256: *const [64]u8,
    /// The same on x86_64, where the JPEG IDCT and RGB conversion round differently:
    /// the registry ffmpeg 9.0.1 CLI built by Bazel on Linux, same commands.
    x86_64_upright_rgb24_sha256: *const [64]u8,

    pub fn expectedSha256(sample: OrientedSample) *const [64]u8 {
        if (builtin.cpu.arch == .x86_64) {
            return sample.x86_64_upright_rgb24_sha256;
        }

        return sample.upright_rgb24_sha256;
    }
};

pub const oriented_samples = [_]OrientedSample{
    .{ .name = "sample_orientation_1.jpg", .bytes = @embedFile("samples/sample_orientation_1.jpg"), .media_type = .image, .upright_width = 64, .upright_height = 48, .upright_rgb24_sha256 = "9de0bf1186195c7e217c43bc897fd054515fe62cc7bbc2609d91d2b217cbc3b7", .x86_64_upright_rgb24_sha256 = "62a1898bac99151320e210817edff83c1ebd791f3a64244103f39d2b7eaa664b" },
    .{ .name = "sample_orientation_2.jpg", .bytes = @embedFile("samples/sample_orientation_2.jpg"), .media_type = .image, .upright_width = 64, .upright_height = 48, .upright_rgb24_sha256 = "9bff3c0e3aa148d875614be918bb39e73528fa75b5244da3f21e71c9b48612b3", .x86_64_upright_rgb24_sha256 = "0305026514a432bb9e1d18379895b0b543f159e3b4cfd9f94461d753826194e1" },
    .{ .name = "sample_orientation_3.jpg", .bytes = @embedFile("samples/sample_orientation_3.jpg"), .media_type = .image, .upright_width = 64, .upright_height = 48, .upright_rgb24_sha256 = "591eb485766b35fd9a256350a14a78f9b633ad9001c873794a0383a9e0e0e1ad", .x86_64_upright_rgb24_sha256 = "c24b2d6e73f513264d72594fb9143c425a9e5f23149e71aa6110ee7bef24220f" },
    .{ .name = "sample_orientation_4.jpg", .bytes = @embedFile("samples/sample_orientation_4.jpg"), .media_type = .image, .upright_width = 64, .upright_height = 48, .upright_rgb24_sha256 = "a584cfd3fbc78d10a6c192b819c8510a556f1b8c1b71c470bbc79e7bd38613e1", .x86_64_upright_rgb24_sha256 = "5927c0489d7891c0bc1a7f9f84d277cb37e3445aca82b45969144f09e3b004df" },
    .{ .name = "sample_orientation_5.jpg", .bytes = @embedFile("samples/sample_orientation_5.jpg"), .media_type = .image, .upright_width = 48, .upright_height = 64, .upright_rgb24_sha256 = "d02278e33c9b163dc10eed7e6f594ec227051d8c510860a1a63b78b681ddeff6", .x86_64_upright_rgb24_sha256 = "16d83a56063638de86abaeff336737e4ff5d7bf70584c73e6fdedb9574235aa5" },
    .{ .name = "sample_orientation_6.jpg", .bytes = @embedFile("samples/sample_orientation_6.jpg"), .media_type = .image, .upright_width = 48, .upright_height = 64, .upright_rgb24_sha256 = "f725b589226a3938d4a5c81501c7e5849cd65466883463a8615daaa2d97cefc3", .x86_64_upright_rgb24_sha256 = "faf12997968f05cc60b957e8fcc86a244e675d09ebea5bf7c0f79dafe35e16f9" },
    .{ .name = "sample_orientation_7.jpg", .bytes = @embedFile("samples/sample_orientation_7.jpg"), .media_type = .image, .upright_width = 48, .upright_height = 64, .upright_rgb24_sha256 = "54edba9b523ee587b9821806b8d855be8a3452f43ca701ca085adf65facc712c", .x86_64_upright_rgb24_sha256 = "ed65e5aafd47e15ba307fd0f894471f7731fa45cd7c6c39ec3a5d08ad984c6bf" },
    .{ .name = "sample_orientation_8.jpg", .bytes = @embedFile("samples/sample_orientation_8.jpg"), .media_type = .image, .upright_width = 48, .upright_height = 64, .upright_rgb24_sha256 = "2ad876ac85b1f59720bc210704d46736486c00e5a36ce226ae847974915930ba", .x86_64_upright_rgb24_sha256 = "d5e167a077e83be0c3083896ad1d3869aafac4289eb3ff33154bf04951368b0d" },
    .{ .name = "sample_rotated_90.mp4", .bytes = @embedFile("samples/sample_rotated_90.mp4"), .media_type = .video, .upright_width = 48, .upright_height = 64, .upright_rgb24_sha256 = "20226a96f3c461631a0d6ffd677ed6fc17cba1488a67f38a8e7d7047f93ce71c", .x86_64_upright_rgb24_sha256 = "bf39738ed3d9b87b4456ea8445df79af43ad27942fbd925b124536751b31b3cb" },
};
