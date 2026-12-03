//! Decodes every sample and compares with the reference ffmpeg's decode.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const conformance = @import("conformance");

const audio = @import("audio");
const av = @import("av");
const converter = @import("converter");
const media = @import("media");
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

test "av1 decodes through dav1d to the frames ffmpeg produces" {
    // The zig build's ffmpeg has no dav1d, only an AV1 decoder that needs a hwaccel;
    // //src/av:components_test checks Bazel's decodes AV1 with dav1d.
    const decoder = try av.Codec.find_decoder(.AV1);
    if (!std.mem.eql(u8, std.mem.span(decoder.name), "libdav1d")) {
        return error.SkipZigTest;
    }

    for (conformance.av1_samples) |sample| {
        var hash_buffer: [64 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
        try decodeInto(sample, &hashing.writer);

        const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
        try testing.expectEqualStrings(sample.decoded_sha256, &digest);
    }
}

test "each resize filter scales as ffmpeg's scale filter does" {
    inline for (conformance.resized_samples) |resized| {
        const frame = try image.Decoder.decodeFirst(conformance.sample_png);

        var pixel_converter: converter.Pixel = converter.Pixel.init(.{ .width = 224, .height = 224, .pixel_format = .RGB24 }) catch |err| {
            media.stage.free(frame);
            return err;
        };
        defer pixel_converter.deinit();
        pixel_converter.setFilter(resized.filter) catch |err| {
            media.stage.free(frame);
            return err;
        };

        const scaled = try pixel_converter.convert(frame);
        defer media.stage.free(scaled);

        var hash_buffer: [64 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
        try image.raw.writeFrame(&hashing.writer, scaled);
        try hashing.writer.flush();

        const digest = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
        try testing.expectEqualStrings(resized.rgb24_sha256, &digest);
    }
}

test "opus decodes within a float step of ffmpeg on every architecture" {
    try expectDecodedHeadWithin(conformance.sample4_opus, conformance.opus_head_f32le, conformance.opus_tolerance);
}

test "mp3 decodes within a few float steps of ffmpeg on every architecture" {
    try expectDecodedHeadWithin(conformance.sample_mp3, conformance.mp3_head_f32le, conformance.mp3_tolerance);
}

fn expectDecodedHeadWithin(bytes: []const u8, reference_head_f32le: []const u8, tolerance: f32) !void {
    var decoded: Io.Writer.Allocating = .init(testing.allocator);
    defer decoded.deinit();

    try audio.testing.decoding.into(bytes, .default, null, &decoded.writer);
    try testing.expect(decoded.written().len >= reference_head_f32le.len);

    const reference_samples = std.mem.bytesAsSlice(f32, reference_head_f32le);
    const decoded_samples = std.mem.bytesAsSlice(f32, decoded.written()[0..reference_head_f32le.len]);
    for (reference_samples, decoded_samples) |reference_sample, decoded_sample| {
        try testing.expectApproxEqAbs(reference_sample, decoded_sample, tolerance);
    }
}

test "oriented pictures turn upright as their orientation says" {
    for (conformance.oriented_samples) |sample| {
        const frame = try decodeFirst(sample);
        const turned_width, const turned_height = media.Orientation.ofFrame(frame).turnedSize(@intCast(frame.width), @intCast(frame.height));
        try testing.expectEqual(sample.upright_width, turned_width);
        try testing.expectEqual(sample.upright_height, turned_height);

        var pixel_converter: converter.Pixel = try .initUpright(.{
            .width = sample.upright_width,
            .height = sample.upright_height,
            .pixel_format = .RGB24,
        });
        defer pixel_converter.deinit();

        const upright = try pixel_converter.convert(frame);
        defer media.stage.free(upright);

        try testing.expect(media.Orientation.ofFrame(upright).isUpright());

        var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
        const row_size = sample.upright_width * 3;
        for (0..sample.upright_height) |row| {
            const row_start = row * @as(usize, @intCast(upright.linesize[0]));
            hasher.update(upright.data[0][row_start..][0..row_size]);
        }
        const digest = std.fmt.bytesToHex(hasher.finalResult(), .lower);
        if (!std.mem.eql(u8, sample.expectedSha256(), &digest)) {
            std.debug.print("{s}: turned to {s}, ffmpeg to {s}\n", .{ sample.name, &digest, sample.expectedSha256() });
            return error.TestExpectedEqual;
        }
    }
}

fn decodeFirst(sample: conformance.OrientedSample) !*av.Frame {
    return switch (sample.media_type) {
        .video => video.testing.decoding.first(sample.bytes),
        .image => image.Decoder.decodeFirst(sample.bytes),
    };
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
