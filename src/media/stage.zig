//! Shared rules for pipeline stages connected by queues of references.
//!
//! A queue item is an owned reference: `send` hands it to the next stage, which
//! must free it. Every stage, on every exit path, closes its outputs and its
//! inputs, then frees what is left in its inputs, so neither neighbour can block forever.

const std = @import("std");
const Io = std.Io;
const av = @import("av");
const testing = std.testing;

pub const PacketQueue = Io.Queue(*av.Packet);
pub const FrameQueue = Io.Queue(*av.Frame);

/// Packets and frames allocated through this file and not yet freed; tests expect zero
/// once a pipeline has finished.
pub var live_items: std.atomic.Value(isize) = .init(0);

pub fn allocPacket() error{OutOfMemory}!*av.Packet {
    const packet = try av.Packet.alloc();
    _ = live_items.fetchAdd(1, .monotonic);
    return packet;
}

pub fn allocFrame() error{OutOfMemory}!*av.Frame {
    const frame = try av.Frame.alloc();
    _ = live_items.fetchAdd(1, .monotonic);
    return frame;
}

pub fn free(item: anytype) void {
    switch (@TypeOf(item)) {
        *av.Packet => item.free(),
        *av.Frame => item.free(),
        else => @compileError("not a queue item"),
    }
    _ = live_items.fetchSub(1, .monotonic);
}

/// Hands `item` to the next stage. Returns false when that stage has stopped,
/// in which case `item` is freed and the caller should stop too.
pub fn send(io: Io, queue: anytype, item: anytype) Io.Cancelable!bool {
    queue.putOne(io, item) catch |err| {
        free(item);
        switch (err) {
            error.Closed => {
                return false;
            },
            error.Canceled => {
                return error.Canceled;
            },
        }
    };
    return true;
}

/// Next item, or null once the previous stage has finished.
pub fn receive(comptime Item: type, io: Io, queue: *Io.Queue(Item)) Io.Cancelable!?Item {
    return queue.getOne(io) catch |err| switch (err) {
        error.Closed => null,
        error.Canceled => error.Canceled,
    };
}

/// Stops the previous stage and frees what it had already sent.
pub fn closeInput(io: Io, queue: anytype) void {
    queue.close(io);
    while (queue.getOneUncancelable(io)) |item| {
        free(item);
    } else |_| {}
}

test "a failing consumer stops a producer that is blocked on a full queue" {
    const io = testing.io;

    var buffer: [2]*av.Packet = undefined;
    var queue: PacketQueue = .init(&buffer);

    const Producer = struct {
        fn run(producer_io: Io, output: *PacketQueue) (Io.Cancelable || error{OutOfMemory})!usize {
            defer output.close(producer_io);

            var sent_count: usize = 0;
            while (sent_count < 100) : (sent_count += 1) {
                const delivered = try send(producer_io, output, try allocPacket());
                if (!delivered) {
                    break;
                }
            }
            return sent_count;
        }
    };

    var producer = try io.concurrent(Producer.run, .{ io, &queue });

    const first = (try receive(*av.Packet, io, &queue)) orelse return error.TestExpectedPacket;
    free(first);
    closeInput(io, &queue);

    const sent_count = try producer.await(io);
    try testing.expect(sent_count < 100);
    try testing.expectEqual(0, live_items.load(.monotonic));
}

test "items flow through a queue smaller than the stream" {
    const io = testing.io;

    var buffer: [3]*av.Packet = undefined;
    var queue: PacketQueue = .init(&buffer);

    const Producer = struct {
        fn run(producer_io: Io, output: *PacketQueue) (Io.Cancelable || error{OutOfMemory})!void {
            defer output.close(producer_io);

            for (0..50) |index| {
                const packet = try allocPacket();
                packet.pts = @intCast(index);
                if (!try send(producer_io, output, packet)) {
                    return;
                }
            }
        }
    };

    var producer = try io.concurrent(Producer.run, .{ io, &queue });

    var expected_pts: i64 = 0;
    while (try receive(*av.Packet, io, &queue)) |packet| {
        try testing.expectEqual(expected_pts, packet.pts);
        expected_pts += 1;
        free(packet);
    }

    try producer.await(io);
    try testing.expectEqual(50, expected_pts);
    try testing.expectEqual(0, live_items.load(.monotonic));
}
