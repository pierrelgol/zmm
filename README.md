# zmm
zig multi media library

## Bazel

`bazel test //...` builds FFmpeg from the Bazel Central Registry with only the
components listed in `bazel/ffmpeg.bzl`: no protocols, and H.264 encoding only
through the platform's hardware encoder: VideoToolbox on macOS, NVENC on Linux
(loads `libcuda` at runtime). Neither x264 nor openh264 ships. `video.Decoder.initAccelerated`, which the
Transcoder uses, decodes H.264, HEVC, VP9 and AV1 on the same hardware and falls back to
the CPU, dav1d for AV1. Intel and AMD (VA-API, QSV, AMF) are not wired yet.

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
          "//:ffmpeg_av1_after_dav1d.patch",
      ],
  )
  ```

  and, to remove undefined behaviour from MP3 encoding (without it MP3 still
  works, as every distribution ships LAME; the fork's zig build instead turns off
  only that sanitizer check for LAME):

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

- Images: `image.Decoder.decodeFirst(bytes)` gives the picture, HEIC tile grids
  composed, and refuses anything over `media.codec.max_pixel_count` (8192 x 8192);
  `media.Orientation.ofFrame(frame).turnedSize(width, height)` its upright size to
  pick a target from, and `converter.Pixel.initUpright(target)` scales and turns it,
  with `setFilter` choosing the processor's resampling (bilinear, bicubic, ...).
- Audio: `audio.Decoder.decodeInto(bytes, .{ .sample_rate = 16_000, .channel_count = 1,
  .sample_format = .FLT }, writer)` writes the samples where the caller wants them;
  nothing caps their length, so give it a bounded writer such as `Io.Writer.fixed`.
- Video: `Demuxer` → `video.Decoder` → `video.Sampler` → `converter.Pixel`, with
  `Sampler.spreadInterval(rate, duration, cap)`, with the duration from
  `demuxer.maybeDuration()`, to spread the frames over the whole clip. `video.Decoder.initOnDevice(options, &device, .device)` on a
  shared `media.HardwareDevice` leaves frames on the GPU until `Pixel` takes them.
- Speech out: `audio.Encoder.encodeAll(io, samples, codec, options, &muxer)` on a
  `media.Muxer` over memory or a stream, as WAV, raw PCM, G.711, Opus, MP3, AAC or FLAC.
- Video out: `video.Encoder.encodeAll` the same way, RGB or YUV frames read in place,
  to H.264 on the platform's hardware encoder.

AV1 decodes on a device through ffmpeg's own decoder, which only works through a
hwaccel; where the hardware refuses the stream (no AV1, as Apple M1 and M2, or a
profile such as 4:4:4) the decoder reopens on the CPU with dav1d at the first packet.

`zig build` still links the `../ffmpeg` fork (FFmpeg 8.1.3) through the fork's
own bindings; `src/av` follows the 9.0.1 that Bazel builds, and
`//src/av:layout_test` checks it against the translated headers. The fork has
no dav1d or libopus, so AV1 decodes there only on VideoToolbox, and the libopus tests
run under Bazel only.
