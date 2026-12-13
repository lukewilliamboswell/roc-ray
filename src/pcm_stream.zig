//! Bounded PCM transfer from the frame thread to the native audio mixer,
//! with exact rational linear resampling from each block's input sample rate
//! to the mixer's fixed 48 kHz output rate.

const std = @import("std");

/// Output sample rate opened on the native audio mixer, in frames per second.
pub const output_sample_rate: u32 = 48_000;
/// Alias for the default input and mixer output rate.
pub const sample_rate: u32 = output_sample_rate;
/// Lowest accepted input sample rate, in frames per second.
pub const min_sample_rate: u32 = 8_000;
/// Highest accepted input sample rate, in frames per second.
pub const max_sample_rate: u32 = 192_000;
/// Interleaved left and right samples per frame.
pub const channels: usize = 2;
/// Stereo frames admitted in one submission.
pub const block_frames: usize = 512;
/// Signed samples admitted in one submission.
pub const block_samples: usize = block_frames * channels;
const capacity_blocks = 4;
const mask = capacity_blocks - 1;
comptime {
    std.debug.assert(std.math.isPowerOfTwo(capacity_blocks));
    std.debug.assert(max_sample_rate / output_sample_rate < block_frames);
}

/// Whether `rate` lies in the accepted input sample-rate range.
pub fn isValidSampleRate(rate: u32) bool {
    return rate >= min_sample_rate and rate <= max_sample_rate;
}

const Block = struct {
    samples: [block_samples]i16 = undefined,
    sample_rate: u32 = output_sample_rate,
};

/// The frame thread produces and the native mixer consumes. Headless runs
/// consume from the frame thread between updates instead. Each side publishes
/// its block cursor only after finishing its work on the slot, so the two
/// threads never race on sample or sample-rate storage.
pub const Queue = struct {
    blocks: [capacity_blocks]Block = undefined,
    read_block: std.atomic.Value(u32) = .init(0),
    write_block: std.atomic.Value(u32) = .init(0),
    /// Consumer-only frame cursor within the current head block (`0..block_frames - 1`).
    frame_index: usize = 0,
    /// Consumer-only rational fractional phase in `[0, output_sample_rate)`.
    phase_num: u64 = 0,

    /// Admit one complete stereo block tagged with its input sample rate.
    pub fn submit(self: *Queue, block: *const [block_samples]i16, rate: u32) bool {
        if (!isValidSampleRate(rate)) return false;
        const written = self.write_block.load(.monotonic);
        const read = self.read_block.load(.acquire);
        if (written -% read >= capacity_blocks) return false;
        const slot = &self.blocks[written & mask];
        @memcpy(&slot.samples, block);
        slot.sample_rate = rate;
        self.write_block.store(written +% 1, .release);
        return true;
    }

    /// Consume one whole queued block without resampling, for headless runs
    /// that pace consumption by host cycles rather than wall-clock audio.
    pub fn consumeBlock(self: *Queue) bool {
        const read = self.read_block.load(.monotonic);
        const written = self.write_block.load(.acquire);
        if (read == written) return false;
        self.frame_index = 0;
        self.phase_num = 0;
        self.read_block.store(read +% 1, .release);
        return true;
    }

    /// Fill `output` with 48 kHz interleaved stereo samples, resampling each
    /// queued block from its tagged input sample rate and zero-filling any
    /// underrun tail.
    pub fn consume(self: *Queue, output: []align(1) i16) void {
        const out_frames = output.len / channels;
        var read = self.read_block.load(.monotonic);
        const written = self.write_block.load(.acquire);
        var out_frame: usize = 0;

        while (out_frame < out_frames and read != written) {
            const head = &self.blocks[read & mask];
            if (head.sample_rate == output_sample_rate and self.phase_num == 0) {
                const avail = block_frames - self.frame_index;
                const take = @min(out_frames - out_frame, avail);
                @memcpy(
                    output[out_frame * channels ..][0 .. take * channels],
                    head.samples[self.frame_index * channels ..][0 .. take * channels],
                );
                out_frame += take;
                self.frame_index += take;
                if (self.frame_index == block_frames) {
                    self.frame_index = 0;
                    read +%= 1;
                }
                continue;
            }

            const s0 = head.samples[self.frame_index * channels ..][0..channels];
            const s1: *const [channels]i16 = if (self.frame_index + 1 < block_frames)
                head.samples[(self.frame_index + 1) * channels ..][0..channels]
            else if (written -% read > 1)
                self.blocks[(read +% 1) & mask].samples[0..channels]
            else
                s0;

            inline for (0..channels) |ch| {
                const a: i64 = s0[ch];
                const b: i64 = s1[ch];
                const diff = (b - a) * @as(i64, @intCast(self.phase_num));
                const half: i64 = @intCast(output_sample_rate / 2);
                const rounded = @divTrunc(diff + (if (diff >= 0) half else -half), @as(i64, output_sample_rate));
                output[out_frame * channels + ch] = @intCast(std.math.clamp(
                    a + rounded,
                    std.math.minInt(i16),
                    std.math.maxInt(i16),
                ));
            }

            const old_rate: u64 = head.sample_rate;
            const next = self.phase_num + old_rate;
            self.frame_index += @intCast(next / output_sample_rate);
            self.phase_num = next % output_sample_rate;
            out_frame += 1;

            if (self.frame_index >= block_frames) {
                const overshoot_frames: u64 = self.frame_index - block_frames;
                const overshoot_a = overshoot_frames * output_sample_rate + self.phase_num;
                read +%= 1;
                if (read != written) {
                    const new_rate: u64 = self.blocks[read & mask].sample_rate;
                    if (new_rate == old_rate) {
                        self.frame_index = @intCast(overshoot_frames);
                    } else {
                        const overshoot_b = (overshoot_a * new_rate) / old_rate;
                        self.frame_index = @intCast(overshoot_b / output_sample_rate);
                        self.phase_num = overshoot_b % output_sample_rate;
                    }
                } else {
                    self.frame_index = 0;
                    self.phase_num = 0;
                }
            }
        }

        @memset(output[out_frame * channels ..], 0);
        self.read_block.store(read, .release);
    }

    pub fn isEmpty(self: *const Queue) bool {
        return self.write_block.load(.monotonic) == self.read_block.load(.acquire);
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
    // Start at the last block index to also exercise u32 cursor overflow.
    queue.read_block.store(0 -% @as(u32, 1), .monotonic);
    queue.write_block.store(0 -% @as(u32, 1), .monotonic);
    for (0..capacity_blocks) |_| try std.testing.expect(queue.submit(&block, output_sample_rate));
    try std.testing.expect(!queue.submit(&next, output_sample_rate));

    var output: [block_samples + 2]i16 = undefined;
    queue.consume(output[0..2]);
    try std.testing.expectEqualSlices(i16, block[0..2], output[0..2]);
    try std.testing.expect(!queue.submit(&next, output_sample_rate));
    queue.consume(output[0..block_samples]);
    try std.testing.expectEqualSlices(i16, block[2..], output[0 .. block_samples - 2]);
    try std.testing.expectEqualSlices(i16, block[0..2], output[block_samples - 2 .. block_samples]);
    try std.testing.expect(queue.submit(&next, output_sample_rate));

    for (0..capacity_blocks - 2) |_| queue.consume(output[0..block_samples]);
    queue.consume(output[0 .. block_samples - 2]);
    queue.consume(&output);
    try std.testing.expectEqualSlices(i16, &next, output[0..block_samples]);
    try std.testing.expectEqualSlices(i16, &.{ 0, 0 }, output[block_samples..]);
    try std.testing.expect(queue.isEmpty());
}

test "PCM queue resamples 24 kHz up to 48 kHz and 96 kHz down to 48 kHz accurately" {
    var queue: Queue = .{};
    var block: [block_samples]i16 = undefined;
    for (0..block_frames) |frame| {
        const value: i16 = @intCast(frame * 20);
        block[frame * 2] = value;
        block[frame * 2 + 1] = -value;
    }

    // 24 kHz -> 48 kHz doubles the frame count (1024 output frames per 512-frame block)
    // and linearly interpolates midpoint values.
    try std.testing.expect(queue.submit(&block, 24_000));
    var up: [block_samples * 2 + 2]i16 = undefined;
    queue.consume(&up);
    try std.testing.expectEqual(@as(i16, 0), up[0]);
    try std.testing.expectEqual(@as(i16, 10), up[2]);
    try std.testing.expectEqual(@as(i16, -10), up[3]);
    try std.testing.expectEqual(@as(i16, 20), up[4]);
    try std.testing.expectEqual(@as(i16, @intCast((block_frames - 1) * 20)), up[(block_frames * 2 - 1) * 2]);
    try std.testing.expectEqualSlices(i16, &.{ 0, 0 }, up[block_samples * 2 ..]);
    try std.testing.expect(queue.isEmpty());

    // 96 kHz -> 48 kHz halves the frame count (256 output frames per 512-frame block).
    try std.testing.expect(queue.submit(&block, 96_000));
    var down: [block_samples / 2 + 2]i16 = undefined;
    queue.consume(&down);
    try std.testing.expectEqual(@as(i16, 0), down[0]);
    try std.testing.expectEqual(@as(i16, 40), down[2]);
    try std.testing.expectEqual(@as(i16, -40), down[3]);
    try std.testing.expectEqualSlices(i16, &.{ 0, 0 }, down[block_samples / 2 ..]);
    try std.testing.expect(queue.isEmpty());
}

test "PCM resampling has zero rational drift at 44.1 kHz and preserves queued block rates across switches" {
    var queue: Queue = .{};
    var block_a: [block_samples]i16 = undefined;
    var block_b: [block_samples]i16 = undefined;
    for (0..block_frames) |frame| {
        block_a[frame * 2] = 1000;
        block_a[frame * 2 + 1] = -1000;
        block_b[frame * 2] = 2000;
        block_b[frame * 2 + 1] = -2000;
    }

    // 147 blocks at 44,100 Hz must produce exactly 160 * 512 = 81,920 output frames at 48,000 Hz.
    var produced_frames: usize = 0;
    var submitted: usize = 0;
    var out: [128 * channels]i16 = undefined;
    while (submitted < 147 or !queue.isEmpty()) {
        while (submitted < 147 and queue.submit(&block_a, 44_100)) {
            submitted += 1;
        }
        queue.consume(&out);
        for (0..128) |f| {
            if (out[f * 2] != 0) produced_frames += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 160 * block_frames), produced_frames);

    // Queued block_a at 24 kHz (1024 output frames) followed by block_b at 96 kHz (256 output frames)
    // must keep block_a at 24 kHz and switch to 96 kHz at the block boundary.
    try std.testing.expect(queue.submit(&block_a, 24_000));
    try std.testing.expect(queue.submit(&block_b, 96_000));
    var combined: [(1024 + 256 + 1) * channels]i16 = undefined;
    queue.consume(&combined);
    try std.testing.expectEqual(@as(i16, 1000), combined[0]);
    try std.testing.expectEqual(@as(i16, 1500), combined[1023 * channels]);
    try std.testing.expectEqual(@as(i16, 2000), combined[1024 * channels]);
    try std.testing.expectEqual(@as(i16, 2000), combined[(1024 + 255) * channels]);
    try std.testing.expectEqual(@as(i16, 0), combined[(1024 + 256) * channels]);
    try std.testing.expect(queue.isEmpty());
}

test "PCM rejects out-of-range sample rates and headless consumeBlock drains whole blocks" {
    var queue: Queue = .{};
    const block: [block_samples]i16 = @splat(42);
    try std.testing.expect(!queue.submit(&block, min_sample_rate - 1));
    try std.testing.expect(!queue.submit(&block, max_sample_rate + 1));
    try std.testing.expect(queue.submit(&block, min_sample_rate));
    try std.testing.expect(queue.submit(&block, max_sample_rate));
    try std.testing.expect(queue.consumeBlock());
    try std.testing.expect(!queue.isEmpty());
    try std.testing.expect(queue.consumeBlock());
    try std.testing.expect(queue.isEmpty());
    try std.testing.expect(!queue.consumeBlock());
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
        while (!transfer.queue.submit(&block, output_sample_rate)) std.atomic.spinLoopHint();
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
