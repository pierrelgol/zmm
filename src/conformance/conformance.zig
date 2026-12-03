//! Decodes every sample and compares with the reference ffmpeg's decode.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const conformance = @import("conformance");

const audio = @import("audio");
const image = @import("image");
const video = @import("video");

test "every sample decodes to the samples ffmpeg produces" {
    var failure_count: usize = 0;

    for (conformance.samples) |sample| {
        // Compared within a tolerance by the opus test instead.
        const expected_sha256 = sample.maybeExpectedSha256() orelse continue;

        var hash_buffer: [64 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);

        decodeInto(sample, &hashing.writer) catch |err| {
            std.debug.print("{s}: {t}\n", .{ sample.name, err });
            failure_count += 1;
            continue;
        };

        const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
        if (!std.mem.eql(u8, expected_sha256, &digest)) {
            std.debug.print("{s}: decoded to {s}, ffmpeg to {s}\n", .{ sample.name, &digest, expected_sha256 });
            failure_count += 1;
        }
    }

    try testing.expectEqual(0, failure_count);
}

test "opus decodes within a float step of ffmpeg on every architecture" {
    var decoded: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded.deinit();

    try audio.testing.decoding.into(conformance.sample4_opus, .default, null, &decoded.writer);
    try testing.expect(decoded.written().len >= conformance.opus_head_f32le.len);

    const reference_samples = std.mem.bytesAsSlice(f32, conformance.opus_head_f32le);
    const decoded_samples = std.mem.bytesAsSlice(f32, decoded.written()[0..conformance.opus_head_f32le.len]);
    for (reference_samples, decoded_samples) |reference_sample, decoded_sample| {
        try testing.expectApproxEqAbs(reference_sample, decoded_sample, conformance.opus_tolerance);
    }
}

fn decodeInto(sample: conformance.Sample, output: *Io.Writer) !void {
    switch (sample.media_type) {
        .video => {
            try video.testing.decoding.into(sample.bytes, .default, sample.maybe_frame_limit, output);
        },
        .audio => {
            try audio.testing.decoding.into(sample.bytes, .default, sample.maybe_frame_limit, output);
        },
        .image => {
            try image.testing.decoding.into(sample.bytes, .default, sample.maybe_frame_limit, output);
        },
    }
}
