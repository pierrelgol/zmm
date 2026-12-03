//! Raw video as bytes: each frame's planes packed one after another, like `ffmpeg -f rawvideo`.

const image = @import("image");

/// Video frames are images, laid out the same way.
pub const writeFrame = image.raw.writeFrame;
