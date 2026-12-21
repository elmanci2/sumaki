//! VideoRenderer.swift: estilo, geometría y espectro de las barras.
//! FFT radix-2 en Zig; no necesita Accelerate ni reserva memoria por fotograma.
const std = @import("std");

pub const Style = struct {
    width: u32 = 1920,
    height: u32 = 1080,
    fps: u32 = 30,
    bar_count: usize = 64,
    blur: f64 = 45,
    dim: f64 = 0.3,
};

pub const Bar = struct { x: f64, y: f64, width: f64, height: f64, radius: f64 };

/// Índice en el conjunto completo: graves al centro, agudos a los lados.
pub fn bar(style: Style, bands: []const f32, index: usize) Bar {
    std.debug.assert(bands.len > 0 and index < bands.len * 2);
    const value = bands[if (index < bands.len) bands.len - 1 - index else index - bands.len];
    const width: f64 = @floatFromInt(style.width);
    const height: f64 = @floatFromInt(style.height);
    const margin = width * 0.04;
    const slot = (width - margin * 2) / @as(f64, @floatFromInt(bands.len * 2));
    const bw = slot * 0.6;
    const bh = bw + (height * 0.42 - bw) * std.math.clamp(@as(f64, value), 0, 1);
    return .{ .x = margin + slot * @as(f64, @floatFromInt(index)) + (slot - bw) / 2, .y = (height - bh) / 2, .width = bw, .height = bh, .radius = bw / 2 };
}

pub fn previewBands(out: []f32) void {
    for (out, 0..) |*value, i| {
        const x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(@max(out.len -| 1, 1)));
        const shape = @exp(-x * 2.2) * (0.65 + 0.35 * @sin(@as(f32, @floatFromInt(i)) * 1.3));
        value.* = 0.08 + 0.75 * @max(0, shape);
    }
}

pub fn Spectrum(comptime bands: usize) type {
    std.debug.assert(bands > 0 and bands <= 1024);
    return struct {
        const Self = @This();
        pub const size = 2048;
        const Range = struct { start: usize, end: usize };
        ranges: [bands]Range,
        window: [size]f32,
        smoothed: [bands]f32 = @splat(0),
        peak: f32 = 0,

        pub fn init(sample_rate: f64) !Self {
            if (!std.math.isFinite(sample_rate) or sample_rate < 280) return error.InvalidSampleRate;
            var result: Self = undefined;
            result.smoothed = @splat(0);
            result.peak = 0;
            const low: f64 = 140;
            const high = @min(9000, sample_rate / 2);
            var previous: usize = @max(1, @as(usize, @intFromFloat(low * size / sample_rate)));
            previous = @min(previous, size / 2 - 1);
            for (&result.ranges, 0..) |*range, i| {
                const frequency = low * std.math.pow(f64, high / low, @as(f64, @floatFromInt(i + 1)) / bands);
                const end = @min(size / 2, @max(previous + 1, @as(usize, @intFromFloat(frequency * size / sample_rate))));
                range.* = .{ .start = previous, .end = end };
                previous = @min(end, size / 2 - 1);
            }
            for (&result.window, 0..) |*value, i| value.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / size));
            return result;
        }

        pub fn analyze(self: *Self, samples: *const [size]f32) [bands]f32 {
            var real: [size]f64 = undefined;
            var imaginary: [size]f64 = @splat(0);
            // Bit-reversed input for the iterative Cooley–Tukey transform.
            for (samples, 0..) |sample, i| {
                const reversed = @bitReverse(@as(u11, @intCast(i)));
                real[reversed] = sample * self.window[i];
            }
            var length: usize = 2;
            while (length <= size) : (length *= 2) {
                const angle = -2 * std.math.pi / @as(f64, @floatFromInt(length));
                const wr_step = @cos(angle);
                const wi_step = @sin(angle);
                var start: usize = 0;
                while (start < size) : (start += length) {
                    var wr: f64 = 1;
                    var wi: f64 = 0;
                    for (0..length / 2) |j| {
                        const even = start + j;
                        const odd = even + length / 2;
                        const tr = wr * real[odd] - wi * imaginary[odd];
                        const ti = wr * imaginary[odd] + wi * real[odd];
                        real[odd] = real[even] - tr;
                        imaginary[odd] = imaginary[even] - ti;
                        real[even] += tr;
                        imaginary[even] += ti;
                        const next_wr = wr * wr_step - wi * wi_step;
                        wi = wr * wi_step + wi * wr_step;
                        wr = next_wr;
                    }
                }
            }
            var magnitudes: [size / 2]f32 = undefined;
            for (&magnitudes, 0..) |*m, i| m.* = @floatCast(2 * @sqrt(real[i] * real[i] + imaginary[i] * imaginary[i]));
            var raw: [bands]f32 = undefined;
            var loudest: f32 = 0;
            for (self.ranges, 0..) |range, i| {
                var sum: f32 = 0;
                for (magnitudes[range.start..range.end]) |m| sum += m;
                raw[i] = sum / @as(f32, @floatFromInt(range.end - range.start)) * (1 + 1.5 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(@max(bands - 1, 1))));
                loudest = @max(loudest, raw[i]);
            }
            self.peak = @max(self.peak * 0.998, loudest);
            for (&self.smoothed, raw) |*previous, value| {
                const normalized = if (self.peak > 0) std.math.pow(f32, value / self.peak, 0.7) else 0;
                previous.* = if (normalized > previous.*) previous.* * 0.35 + normalized * 0.65 else previous.* * 0.85;
            }
            return self.smoothed;
        }
    };
}

/// Ventana deslizante: un fotograma consume sus muestras, promediando los canales.
pub const Window = struct {
    samples: [2048]f32 = @splat(0),
    pub fn append(self: *Window, interleaved: []const f32, channels: usize) void {
        std.debug.assert(channels > 0 and interleaved.len % channels == 0);
        const frames = interleaved.len / channels;
        const count = @min(frames, self.samples.len);
        std.mem.copyForwards(f32, self.samples[0 .. self.samples.len - count], self.samples[count..]);
        for (0..count) |i| {
            var sum: f32 = 0;
            const start = (frames - count + i) * channels;
            for (interleaved[start .. start + channels]) |sample| sum += sample;
            self.samples[self.samples.len - count + i] = sum / @as(f32, @floatFromInt(channels));
        }
    }
};

test "barras reflejadas y dimensiones de Swift" {
    var bands: [32]f32 = undefined;
    previewBands(&bands);
    for (0..32) |i| {
        const left = bar(.{}, &bands, i);
        const right = bar(.{}, &bands, 63 - i);
        try std.testing.expectApproxEqAbs(left.height, right.height, 0.000001);
        try std.testing.expectApproxEqAbs(@as(f64, 1920), left.x + right.x + left.width, 0.000001);
        try std.testing.expectApproxEqAbs(@as(f64, 1080), left.y * 2 + left.height, 0.000001);
    }
    const maximum = bar(.{}, &.{1}, 0);
    try std.testing.expectApproxEqAbs(@as(f64, 453.6), maximum.height, 0.000001);
}

test "ventana estéreo conserva las muestras finales y promedia canales" {
    var window: Window = .{};
    window.append(&.{ 1, -1, 0.5, 0.25 }, 2);
    try std.testing.expectEqual(@as(f32, 0), window.samples[2046]);
    try std.testing.expectEqual(@as(f32, 0.375), window.samples[2047]);
    window.append(&.{1}, 1);
    try std.testing.expectEqual(@as(f32, 0.375), window.samples[2046]);
    try std.testing.expectEqual(@as(f32, 1), window.samples[2047]);
}

test "silencio y caída del espectro" {
    var analyzer = try Spectrum(32).init(44100);
    const silence: [2048]f32 = @splat(0);
    for (analyzer.analyze(&silence)) |v| try std.testing.expectEqual(@as(f32, 0), v);
    var tone: [2048]f32 = undefined;
    for (&tone, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * (2 * std.math.pi * 1000 / 44100.0));
    const first = analyzer.analyze(&tone);
    const decay = analyzer.analyze(&silence);
    var peak: f32 = 0;
    for (first, decay) |before, after| {
        peak = @max(peak, before);
        try std.testing.expectApproxEqAbs(before * 0.85, after, 0.000001);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), peak, 0.000001);
    try std.testing.expectError(error.InvalidSampleRate, Spectrum(32).init(0));
}

test "paridad numérica con SpectrumAnalyzer original de Swift y Accelerate" {
    const Frame = struct { samples: [2048]f32, expected: [32]f32 };
    const fixture = try std.json.parseFromSlice([]Frame, std.testing.allocator, @embedFile("testdata/swift-spectrum.json"), .{});
    defer fixture.deinit();
    var analyzer = try Spectrum(32).init(44100);
    for (fixture.value) |frame| {
        const actual = analyzer.analyze(&frame.samples);
        for (actual, frame.expected) |value, expected| try std.testing.expectApproxEqAbs(expected, value, 0.0001);
    }
}
