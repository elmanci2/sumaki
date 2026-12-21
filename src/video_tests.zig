const std = @import("std");
const app = @import("app.zig");
const model = @import("core/model.zig");
const script = @import("core/script.zig");
const Input = @import("video/mix_input.zig").Input;

const CGRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
extern "c" fn CGImageRelease(?*anyopaque) void;
extern "c" fn CGColorSpaceCreateWithName(?*anyopaque) ?*anyopaque;
extern "c" fn CGColorSpaceRelease(?*anyopaque) void;
extern "c" var kCGColorSpaceSRGB: ?*anyopaque;
extern "c" fn CGBitmapContextCreate([*]u8, usize, usize, usize, usize, ?*anyopaque, u32) ?*anyopaque;
extern "c" fn CGContextRelease(?*anyopaque) void;
extern "c" fn CGContextDrawImage(?*anyopaque, CGRect, ?*anyopaque) void;

test "export conserva silencios y tomas desactualizadas como Swift" {
    const g = std.testing.allocator;
    app.state = .{ .gpa = g, .lib = .init(g), .prefs = .init(g) };
    defer app.state.lib.deinit();
    defer app.state.prefs.deinit();
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    var segments = [_]script.Segment{
        .{ .id = "b1-s1", .index = 1, .text = "Texto cambiado" },
        .{ .id = "b1-p1", .index = 1, .text = "", .kind = .pause, .pauseDuration = 2 },
        .{ .id = "b1-s2", .index = 2, .text = "Voz sin generar" },
    };
    var blocks = [_]script.Block{.{ .index = 1, .title = "Inicio", .summary = "", .text = "", .segments = &segments }};
    var takes = [_]model.Take{.{ .takeID = "snapshot-test", .segmentId = "b1-s1", .text = "Texto anterior", .createdAt = 0, .duration = 5 }};
    var story: model.Story = .{ .id = "test", .document = .{ .blocks = &blocks }, .takes = &takes };
    const input = try Input.snapshot(arena.allocator(), &story);
    try std.testing.expectEqual(@as(usize, 1), input.sources.len);
    try std.testing.expectEqual(@as(f64, 5), input.sources[0].duration);
    try std.testing.expect(input.duration > 7);
    try std.testing.expect(std.mem.endsWith(u8, input.files[0], "snapshot-test.mp3"));
    // La instantánea no depende de referencias mutables a las tomas.
    takes[0].duration = 12;
    takes[0].takeID = "otro";
    try std.testing.expectEqual(@as(f64, 5), input.sources[0].duration);
    try std.testing.expect(std.mem.endsWith(u8, input.files[0], "snapshot-test.mp3"));
}

test "CoreImage carga el fondo y CoreGraphics dibuja las barras desde Zig" {
    const background = @import("video/background.zig");
    var image = try background.load(std.testing.allocator, @import("assets").logo_png, .{ .width = 320, .height = 180 });
    defer image.deinit();
    try std.testing.expectEqual(@as(usize, 320 * 180 * 4), image.pixels.len);
    var bands: [32]f32 = undefined;
    @import("video/visualizer.zig").previewBands(&bands);
    var preview = try background.frame(std.testing.allocator, image, &bands);
    defer preview.deinit();
    try std.testing.expect(!std.mem.eql(u8, image.pixels, preview.pixels));
    // Las barras no deben modificar el margen exterior.
    try std.testing.expectEqualSlices(u8, image.pixels[0 .. 320 * 4], preview.pixels[0 .. 320 * 4]);
    try std.testing.expectError(error.InvalidImage, background.load(std.testing.allocator, "no es imagen", .{}));
}

test "vista previa coincide píxel a píxel con VideoRenderer.swift" {
    const background = @import("video/background.zig");
    var image = try background.load(std.testing.allocator, @import("assets").logo_png, .{ .width = 320, .height = 180 });
    defer image.deinit();
    var bands: [32]f32 = undefined;
    @import("video/visualizer.zig").previewBands(&bands);
    var preview = try background.frame(std.testing.allocator, image, &bands);
    defer preview.deinit();
    const reference = @embedFile("video/testdata/swift-preview.bgra");
    try std.testing.expectEqual(reference.len, preview.pixels.len);
    var max_difference: u8 = 0;
    var different: usize = 0;
    for (reference, preview.pixels) |expected, actual| {
        const difference = @max(expected, actual) - @min(expected, actual);
        max_difference = @max(max_difference, difference);
        if (difference > 0) different += 1;
    }
    if (max_difference > 1) std.debug.print("preview: {d} componentes difieren, máximo {d}/255\n", .{ different, max_difference });
    // Una unidad admite el redondeo entre formatos de CGContext.
    try std.testing.expect(max_difference <= 1);
}

test "export nativo produce MP4 con pistas de video y audio y admite cancelación" {
    const audio = @import("audio.zig");
    const renderer = @import("video/renderer.zig");
    const background = @import("video/background.zig");
    const m = @import("platform/objc.zig");
    const g = std.testing.allocator;
    audio.init(g);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const dir = try temp.dir.realpathAlloc(g, ".");
    defer g.free(dir);
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    const wav = try std.fs.path.join(a, &.{ dir, "audio.wav" });
    const m4a = try std.fs.path.join(a, &.{ dir, "audio.m4a" });
    const silent = try std.fs.path.join(a, &.{ dir, "silent.mov" });
    const output = try std.fs.path.join(a, &.{ dir, "video.mp4" });
    var cancelled: std.atomic.Value(bool) = .init(false);
    var progress: std.atomic.Value(u32) = .init(0);
    try audio.renderWav(wav, &.{}, &.{}, 0.5, &cancelled, &progress);
    try renderer.encodeAudio(a, wav, m4a, &cancelled);
    var image = try background.load(g, @import("assets").logo_png, .{ .width = 320, .height = 180 });
    defer image.deinit();
    try renderer.render(a, wav, m4a, image, silent, output, &cancelled, &progress);
    try std.testing.expectEqual(@as(u32, 1000), progress.load(.acquire));
    const pool = m.pool();
    defer m.action(pool, "drain");
    const asset = m.send(fn (m.Obj, m.Sel, m.Obj) callconv(.c) m.Obj)(m.cls("AVURLAsset"), m.sel("assetWithURL:"), try m.url(a, output));
    const tracks = m.get(asset, "tracks");
    try std.testing.expectEqual(@as(isize, 2), m.integer(tracks, "count"));
    // Un fotograma posterior al primero debe verse como el fondo (no magenta: búferes leídos como YUV).
    const Time = extern struct { value: i64, timescale: i32, flags: u32 = 1, epoch: i64 = 0 };
    const zero: Time = .{ .value = 0, .timescale = 600 };
    const generator = m.send(fn (m.Obj, m.Sel, m.Obj) callconv(.c) m.Obj)(m.cls("AVAssetImageGenerator"), m.sel("assetImageGeneratorWithAsset:"), asset);
    m.send(fn (m.Obj, m.Sel, Time) callconv(.c) void)(generator, m.sel("setRequestedTimeToleranceBefore:"), zero);
    m.send(fn (m.Obj, m.Sel, Time) callconv(.c) void)(generator, m.sel("setRequestedTimeToleranceAfter:"), zero);
    var err: m.Obj = null;
    const frame = m.send(fn (m.Obj, m.Sel, Time, ?*Time, *m.Obj) callconv(.c) m.Obj)(generator, m.sel("copyCGImageAtTime:actualTime:error:"), .{ .value = 240, .timescale = 600 }, null, &err) orelse return error.NoFrame;
    defer CGImageRelease(frame);
    const decoded = try a.alloc(u8, 320 * 180 * 4);
    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse return error.ColorSpace;
    defer CGColorSpaceRelease(space);
    const ctx = CGBitmapContextCreate(decoded.ptr, 320, 180, 8, 320 * 4, space, (2 << 12) | 2) orelse return error.BitmapContext;
    defer CGContextRelease(ctx);
    CGContextDrawImage(ctx, .{ .x = 0, .y = 0, .w = 320, .h = 180 }, frame);
    const at = (45 * 320 + 80) * 4;
    for (0..3) |c| {
        const diff = @abs(@as(i32, decoded[at + c]) - @as(i32, image.pixels[at + c]));
        if (diff > 16) std.debug.print("fotograma: canal {d} = {d}, fondo = {d}\n", .{ c, decoded[at + c], image.pixels[at + c] });
        try std.testing.expect(diff <= 16);
    }
    cancelled.store(true, .release);
    try std.testing.expectError(error.Cancelled, renderer.render(a, wav, m4a, image, silent, try std.fs.path.join(a, &.{ dir, "cancelled.mp4" }), &cancelled, &progress));
    try std.testing.expectError(error.FileNotFound, temp.dir.access("cancelled.mp4", .{}));
}
