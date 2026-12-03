# zmm
zig multi media library

## Bazel

`bazel test //...` builds FFmpeg from the Bazel Central Registry with only the
components listed in `bazel/ffmpeg.bzl`: no protocols, and H.264 encoding only
through the platform's hardware encoder: VideoToolbox on macOS, NVENC on Linux
(loads `libcuda` at runtime). Neither x264 nor openh264 ships. `video.Decoder.initAccelerated`, which the
Transcoder uses, decodes H.264, HEVC and VP9 on the same hardware and falls back to
the CPU. Intel and AMD (VA-API, QSV, AMF) are not wired yet.

A module that depends on zmm needs, in its own `MODULE.bazel` and `.bazelrc`:

- the FFmpeg patches, copied next to its `MODULE.bazel`, since overrides only
  apply from the root module:

  ```starlark
  single_version_override(
      module_name = "ffmpeg",
      patch_strip = 1,
      patches = [
          "//:ffmpeg_mp3dec_unseekable_size.patch",
          "//:ffmpeg_nvdec.patch",
      ],
  )
  ```

  and, to remove undefined behaviour from MP3 encoding (without it MP3 still
  works, as every distribution ships LAME):

  ```starlark
  single_version_override(
      module_name = "lame",
      patch_strip = 1,
      patches = ["//:lame_undefined_shifts.patch"],
  )
  ```

- a Zig toolchain from `rules_zig` and the `llvm` C toolchain, as zml and
  monorepo already register;
- `--@rules_zig//zig/settings:use_cc_common_link=true`, so Zig links through
  the C toolchain and finds the macOS frameworks.

## For model code

Uploads are bytes in memory; each call below reads them in place.

- Images: `image.Decoder.decodeFirst(bytes)` gives the picture,
  `media.Orientation.ofFrame(frame).turnedSize(width, height)` its upright size to
  pick a target from, and `converter.Pixel.initUpright(target)` scales and turns it.
- Audio: `audio.Decoder.decodeInto(bytes, .{ .sample_rate = 16_000, .channel_count = 1,
  .sample_format = .FLT }, writer)` writes the samples where the caller wants them.
- Video: `Demuxer` → `video.Decoder` → `video.Sampler` → `converter.Pixel`, with
  `Sampler.spreadInterval(rate, duration, cap)`, with the duration from
  `demuxer.maybeDuration()`, to spread the frames over the whole clip. `video.Decoder.initOnDevice(options, &device, .device)` on a
  shared `media.HardwareDevice` leaves frames on the GPU until `Pixel` takes them.
- Speech out: `audio.Encoder` into `media.Muxer.initMemory`, as WAV, raw PCM,
  G.711, Opus, MP3, AAC or FLAC.

`zig build` still links the `../ffmpeg` fork (FFmpeg 8.1.3) through the fork's
own bindings; `src/av` follows the 9.0.1 that Bazel builds, and
`//src/av:layout_test` checks it against the translated headers. The fork has
no dav1d or libopus and an unpatched LAME, so the AV1, libopus and MP3 tests
run under Bazel only.
