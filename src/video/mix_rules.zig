//! AudioMixdown.swift distingue los fundidos del export de los del reproductor.
const std = @import("std");

/// Ambiente exportado: fundidos simétricos de 1,5 s, o un tercio si es corto.
pub fn loopGain(elapsed: f64, duration: f64, source_duration: f64) f32 {
    if (source_duration <= 0.2 or duration <= 0.2 or elapsed < 0 or elapsed >= duration) return 0;
    const fade = @min(1.5, duration / 3);
    return @floatCast(@min(1, elapsed / fade) * @min(1, (duration - elapsed) / fade));
}

/// Swift agrupa efectos puntuales en pistas con volumen redondeado a décimas.
/// El ambiente conserva su volumen exacto.
pub fn effectVolume(volume: f64, master: f64, loops: bool) f32 {
    const level = std.math.clamp(volume, 0, 1);
    return @floatCast(master * if (loops) level else @round(level * 10) / 10);
}

test "fundidos del ambiente exportado coinciden con AudioMixdown" {
    try std.testing.expectEqual(@as(f32, 0), loopGain(0, 12, 3));
    try std.testing.expectEqual(@as(f32, 0.5), loopGain(0.75, 12, 3));
    try std.testing.expectEqual(@as(f32, 1), loopGain(1.5, 12, 3));
    try std.testing.expectEqual(@as(f32, 0.5), loopGain(11.25, 12, 3));
    try std.testing.expectEqual(@as(f32, 0), loopGain(12, 12, 3));
    try std.testing.expectEqual(@as(f32, 0.5), loopGain(0.15, 0.9, 3));
    try std.testing.expectEqual(@as(f32, 0), loopGain(0.1, 0.2, 3));
    try std.testing.expectEqual(@as(f32, 0), loopGain(1, 12, 0.2));
}

test "volumen de export: décimas en puntuales, continuo en ambiente" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), effectVolume(0.76, 0.5, false), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.38), effectVolume(0.76, 0.5, true), 0.000001);
    try std.testing.expectEqual(@as(f32, 0), effectVolume(-1, 0.5, false));
    try std.testing.expectEqual(@as(f32, 0.5), effectVolume(2, 0.5, false));
}
