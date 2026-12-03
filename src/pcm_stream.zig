//! Bounded PCM transfer from the frame thread to the native audio mixer.

const std = @import("std");

/// PCM sample frames per second.
pub const sample_rate = 48_000;
/// Interleaved left and right samples per frame.
pub const channels = 2;
/// Stereo frames admitted in one submission.
const block_frames = 512;
/// Signed samples admitted in one submission.
pub const block_samples = block_frames * channels;
const capacity_blocks = 4;
const capacity = capacity_blocks * block_samples;
const mask = capacity - 1;
comptime {
    std.debug.assert(std.math.isPowerOfTwo(capacity));
}

/// The frame thread produces and the native mixer consumes. Headless runs
/// consume from the frame thread between updates instead. Each side publishes
/// its cursor only after finishing the corresponding copy.
pub const Queue = struct {
    samples: [capacity]i16 = undefined,
    read_cursor: std.atomic.Value(u32) = .init(0),
    write_cursor: std.atomic.Value(u32) = .init(0),

    pub fn submit(self: *Queue, block: *const [block_samples]i16) bool {
        const written = self.write_cursor.load(.monotonic);
        const read = self.read_cursor.load(.acquire);
        if (written -% read > capacity - block_samples) return false;
        const start = written & mask;
        @memcpy(self.samples[start..][0..block_samples], block);
        self.write_cursor.store(written +% block_samples, .release);
        return true;
    }

    pub fn consume(self: *Queue, output: []align(1) i16) void {
        const read = self.read_cursor.load(.monotonic);
        const written = self.write_cursor.load(.acquire);
        const count = @min(output.len, written -% read);
        const start = read & mask;
        const first = @min(count, capacity - start);
        @memcpy(output[0..first], self.samples[start..][0..first]);
        @memcpy(output[first..count], self.samples[0 .. count - first]);
        @memset(output[count..], 0);
        self.read_cursor.store(read +% @as(u32, @intCast(count)), .release);
    }

    pub fn isEmpty(self: *const Queue) bool {
        return self.write_cursor.load(.monotonic) == self.read_cursor.load(.acquire);
    }
};

test "PCM admission is atomic, ordered across wrap, and fills underruns with silence" {
    var queue: Queue = .{};
    var block: [block_samples]i16 = undefined;
    var next: [block_samples]i16 = undefined;
    for (0..block_frames) |frame| {
        block[frame * 2] = @intCast(frame + 1);
        block[frame * 2 + 1] = -block[frame * 2];
        next[frame * 2] = 700;
        next[frame * 2 + 1] = -700;
    }
    // Start at the last block to also exercise u32 cursor overflow.
    queue.read_cursor.store(0 -% @as(u32, block_samples), .monotonic);
    queue.write_cursor.store(0 -% @as(u32, block_samples), .monotonic);
    for (0..capacity_blocks) |_| try std.testing.expect(queue.submit(&block));
    try std.testing.expect(!queue.submit(&next));

    var output: [block_samples + 2]i16 = undefined;
    queue.consume(output[0..2]);
    try std.testing.expectEqualSlices(i16, block[0..2], output[0..2]);
    try std.testing.expect(!queue.submit(&next));
    queue.consume(output[0..block_samples]);
    try std.testing.expectEqualSlices(i16, block[2..], output[0 .. block_samples - 2]);
    try std.testing.expectEqualSlices(i16, block[0..2], output[block_samples - 2 .. block_samples]);
    try std.testing.expect(queue.submit(&next));

    for (0..capacity_blocks - 2) |_| queue.consume(output[0..block_samples]);
    queue.consume(output[0 .. block_samples - 2]);
    queue.consume(&output);
    try std.testing.expectEqualSlices(i16, &next, output[0..block_samples]);
    try std.testing.expectEqualSlices(i16, &.{ 0, 0 }, output[block_samples..]);
    try std.testing.expect(queue.isEmpty());
}

test "producer and mixer share only published samples" {
    const Transfer = struct {
        queue: Queue = .{},
        output: [32 * block_samples]i16 = undefined,

        fn mix(self: *@This()) void {
            var received: usize = 0;
            while (received < self.output.len) {
                var frame: [channels]i16 = undefined;
                self.queue.consume(&frame);
                if (frame[0] == 0) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                self.output[received..][0..channels].* = frame;
                received += channels;
            }
        }
    };
    var transfer: Transfer = .{};
    const mixer = try std.Thread.spawn(.{}, Transfer.mix, .{&transfer});
    for (0..32) |sequence| {
        var block: [block_samples]i16 = undefined;
        const value: i16 = @intCast(sequence + 1);
        for (0..block_frames) |frame| block[frame * channels ..][0..channels].* = .{ value, -value };
        while (!transfer.queue.submit(&block)) std.atomic.spinLoopHint();
    }
    mixer.join();
    for (0..32) |sequence| {
        const value: i16 = @intCast(sequence + 1);
        for (0..block_frames) |frame| {
            const offset = sequence * block_samples + frame * channels;
            try std.testing.expectEqualSlices(i16, &.{ value, -value }, transfer.output[offset..][0..channels]);
        }
    }
}
