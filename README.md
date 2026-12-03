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

- a Zig toolchain from `rules_zig` and the `llvm` C toolchain, as zml and
  monorepo already register;
- `--@rules_zig//zig/settings:use_cc_common_link=true`, so Zig links through
  the C toolchain and finds the macOS frameworks.

`zig build` still links the `../ffmpeg` fork (FFmpeg 8.1.3) through the fork's
own bindings; `src/av` follows the 9.0.1 that Bazel builds, and
`//src/av:layout_test` checks it against the translated headers.
