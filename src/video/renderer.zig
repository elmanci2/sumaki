//! H.264/AAC con AVFoundation desde Zig, sin procesos ni codificadores externos.
const std = @import("std");
const m = @import("../platform/objc.zig");
const bg = @import("background.zig");
const visualizer = @import("visualizer.zig");
const Obj = m.Obj;
const Sel = m.Sel;
const Time = extern struct { value: i64, timescale: i32, flags: u32 = 1, epoch: i64 = 0 };
const Range = extern struct { start: Time, duration: Time };
const zero: Time = .{ .value = 0, .timescale = 44100 };
extern "c" fn CMTimeMakeWithSeconds(f64, i32) Time;
extern "c" fn CVPixelBufferCreate(Obj, usize, usize, u32, Obj, *Obj) i32;
const kCVPixelFormatType_32BGRA: u32 = 0x42475241;
extern "c" fn CVPixelBufferLockBaseAddress(Obj, u64) i32;
extern "c" fn CVPixelBufferUnlockBaseAddress(Obj, u64) i32;
extern "c" fn CVPixelBufferGetBaseAddress(Obj) ?[*]u8;
extern "c" fn CVPixelBufferGetBytesPerRow(Obj) usize;
extern "c" fn CVPixelBufferRelease(Obj) void;
extern "c" var AVMediaTypeVideo: Obj;
extern "c" var AVMediaTypeAudio: Obj;
extern "c" var AVFileTypeQuickTimeMovie: Obj;
extern "c" var AVFileTypeMPEG4: Obj;
extern "c" var AVFileTypeAppleM4A: Obj;
extern "c" var AVAssetExportPresetAppleM4A: Obj;
extern "c" var AVAssetExportPresetPassthrough: Obj;
extern "c" var AVVideoCodecKey: Obj;
extern "c" var AVVideoCodecTypeH264: Obj;
extern "c" var AVVideoWidthKey: Obj;
extern "c" var AVVideoHeightKey: Obj;
extern "c" var AVVideoCompressionPropertiesKey: Obj;
extern "c" var AVVideoAverageBitRateKey: Obj;
extern "c" var AVVideoExpectedSourceFrameRateKey: Obj;
extern "c" var AVVideoMaxKeyFrameIntervalKey: Obj;
extern "c" var kCVPixelBufferPixelFormatTypeKey: Obj;
extern "c" var kCVPixelBufferWidthKey: Obj;
extern "c" var kCVPixelBufferHeightKey: Obj;

pub threadlocal var last_error: [1024]u8 = undefined;
pub threadlocal var last_error_len: usize = 0;
pub fn errorMessage() []const u8 {
    return last_error[0..last_error_len];
}
fn fail(obj: Obj, fallback: []const u8) error{NativeVideo} {
    const desc = m.utf8(m.get(m.get(obj, "error"), "localizedDescription"));
    const msg = if (desc.len > 0) desc else fallback;
    last_error_len = @min(msg.len, last_error.len);
    @memcpy(last_error[0..last_error_len], msg[0..last_error_len]);
    return error.NativeVideo;
}
fn asset(url: Obj) Obj {
    return m.send(fn (Obj, Sel, Obj) callconv(.c) Obj)(m.cls("AVURLAsset"), m.sel("assetWithURL:"), url);
}
fn track(a: Obj, media: Obj) Obj {
    const tracks = m.send(fn (Obj, Sel, Obj) callconv(.c) Obj)(a, m.sel("tracksWithMediaType:"), media);
    return m.get(tracks, "firstObject");
}
fn check(cancel: *const std.atomic.Value(bool)) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
}

fn exportAsset(a: Obj, preset: Obj, output: Obj, kind: Obj, cancel: *const std.atomic.Value(bool)) !void {
    const session = m.send(fn (Obj, Sel, Obj, Obj) callconv(.c) Obj)(m.cls("AVAssetExportSession"), m.sel("exportSessionWithAsset:presetName:"), a, preset) orelse return error.ExportSession;
    m.set(session, "setOutputURL:", output);
    m.set(session, "setOutputFileType:", kind);
    var completion: m.Completion = .{};
    var block = completion.block();
    m.send(fn (Obj, Sel, *m.Completion.Block) callconv(.c) void)(session, m.sel("exportAsynchronouslyWithCompletionHandler:"), &block);
    while (!completion.done.load(.acquire)) {
        if (cancel.load(.acquire)) m.action(session, "cancelExport");
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    try check(cancel);
    if (m.integer(session, "status") != 3) return fail(session, "No se pudo exportar el video.");
}

pub fn encodeAudio(a: std.mem.Allocator, wav_path: []const u8, m4a_path: []const u8, cancel: *const std.atomic.Value(bool)) !void {
    const pool = m.pool();
    defer m.action(pool, "drain");
    try check(cancel);
    try exportAsset(asset(try m.url(a, wav_path)), AVAssetExportPresetAppleM4A, try m.url(a, m4a_path), AVFileTypeAppleM4A, cancel);
}

pub fn render(a: std.mem.Allocator, wav_path: []const u8, audio_path: []const u8, background: bg.Image, silent_path: []const u8, output_path: []const u8, cancel: *const std.atomic.Value(bool), progress: *std.atomic.Value(u32)) !void {
    last_error_len = 0;
    const pool = m.pool();
    defer m.action(pool, "drain");
    defer std.fs.cwd().deleteFile(silent_path) catch {};
    errdefer std.fs.cwd().deleteFile(output_path) catch {};
    try renderFrames(a, wav_path, background, try m.url(a, silent_path), cancel, progress);
    try check(cancel);
    const composition = m.get(m.cls("AVMutableComposition"), "composition");
    const video_asset = asset(try m.url(a, silent_path));
    const audio_asset = asset(try m.url(a, audio_path));
    const duration = m.send(fn (Obj, Sel) callconv(.c) Time)(audio_asset, m.sel("duration"));
    inline for (.{ true, false }) |video| {
        const source = track(if (video) video_asset else audio_asset, if (video) AVMediaTypeVideo else AVMediaTypeAudio) orelse return error.MissingTrack;
        const target = m.send(fn (Obj, Sel, Obj, i32) callconv(.c) Obj)(composition, m.sel("addMutableTrackWithMediaType:preferredTrackID:"), if (video) AVMediaTypeVideo else AVMediaTypeAudio, 0);
        var err: Obj = null;
        if (!m.send(fn (Obj, Sel, Range, Obj, Time, *Obj) callconv(.c) bool)(target, m.sel("insertTimeRange:ofTrack:atTime:error:"), .{ .start = zero, .duration = duration }, source, zero, &err)) return error.InsertTrack;
    }
    try exportAsset(composition, AVAssetExportPresetPassthrough, try m.url(a, output_path), AVFileTypeMPEG4, cancel);
    progress.store(1000, .release);
}

fn renderFrames(a: std.mem.Allocator, wav_path: []const u8, background: bg.Image, output: Obj, cancel: *const std.atomic.Value(bool), progress: *std.atomic.Value(u32)) !void {
    const style = background.style;
    if (style.fps == 0 or style.fps > 44100 or style.bar_count != 64) return error.InvalidVideoStyle;
    var wav = try std.fs.cwd().openFile(wav_path, .{});
    defer wav.close();
    var header: [44]u8 = undefined;
    if (try wav.readAll(&header) != 44 or !std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[36..40], "data") or std.mem.readInt(u32, header[24..28], .little) != 44100 or std.mem.readInt(u16, header[22..24], .little) != 2 or std.mem.readInt(u16, header[34..36], .little) != 16) return error.InvalidMix;
    const samples: u64 = std.mem.readInt(u32, header[40..44], .little) / 4;
    if (samples == 0) return error.EmptyAudio;
    const frames = (samples * style.fps + 44099) / 44100;
    var native_error: Obj = null;
    const writer = m.send(fn (Obj, Sel, Obj, Obj, *Obj) callconv(.c) Obj)(m.cls("AVAssetWriter"), m.sel("assetWriterWithURL:fileType:error:"), output, AVFileTypeQuickTimeMovie, &native_error) orelse return error.VideoWriter;
    errdefer m.action(writer, "cancelWriting");
    const compression = m.dict(&.{ AVVideoAverageBitRateKey, AVVideoExpectedSourceFrameRateKey, AVVideoMaxKeyFrameIntervalKey }, &.{ m.number(8_000_000), m.number(style.fps), m.number(style.fps * 2) });
    const settings = m.dict(&.{ AVVideoCodecKey, AVVideoWidthKey, AVVideoHeightKey, AVVideoCompressionPropertiesKey }, &.{ AVVideoCodecTypeH264, m.number(style.width), m.number(style.height), compression });
    const input = m.send(fn (Obj, Sel, Obj, Obj) callconv(.c) Obj)(m.cls("AVAssetWriterInput"), m.sel("assetWriterInputWithMediaType:outputSettings:"), AVMediaTypeVideo, settings);
    m.setBool(input, "setExpectsMediaDataInRealTime:", false);
    const attrs = m.dict(&.{ kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey }, &.{ m.number(kCVPixelFormatType_32BGRA), m.number(style.width), m.number(style.height) });
    const adaptor = m.send(fn (Obj, Sel, Obj, Obj) callconv(.c) Obj)(m.cls("AVAssetWriterInputPixelBufferAdaptor"), m.sel("assetWriterInputPixelBufferAdaptorWithAssetWriterInput:sourcePixelBufferAttributes:"), input, attrs);
    m.set(writer, "addInput:", input);
    if (!m.boolean(writer, "startWriting")) return fail(writer, "No se pudo iniciar el video.");
    m.send(fn (Obj, Sel, Time) callconv(.c) void)(writer, m.sel("startSessionAtSourceTime:"), zero);
    var analyzer = try visualizer.Spectrum(32).init(44100);
    var window: visualizer.Window = .{};
    const max_samples = (44100 + style.fps - 1) / style.fps;
    const raw = try a.alloc(u8, max_samples * 4);
    defer a.free(raw);
    const pcm = try a.alloc(f32, max_samples * 2);
    defer a.free(pcm);
    var sample_cursor: u64 = 0;
    for (0..@intCast(frames)) |frame_index| {
        const frame_pool = m.pool();
        defer m.action(frame_pool, "drain");
        try check(cancel);
        const target = @min(samples, (@as(u64, @intCast(frame_index)) + 1) * 44100 / style.fps);
        const count: usize = @intCast(target - sample_cursor);
        const bytes = raw[0 .. count * 4];
        if (try wav.readAll(bytes) != bytes.len) return error.TruncatedMix;
        for (pcm[0 .. count * 2], 0..) |*value, i| value.* = @as(f32, @floatFromInt(std.mem.readInt(i16, bytes[i * 2 ..][0..2], .little))) / 32768;
        sample_cursor = target;
        window.append(pcm[0 .. count * 2], 2);
        const bands = analyzer.analyze(&window.samples);
        var image = try bg.frame(a, background, &bands);
        defer image.deinit();
        var buffer: Obj = null;
        // Búfer propio por fotograma: los del pool del adaptador (IOSurface) llegan al codificador
        // leídos como YUV a partir del segundo fotograma (video magenta). El codificador lo retiene
        // mientras lo usa, así que se puede liberar en cuanto se añade.
        if (CVPixelBufferCreate(null, style.width, style.height, kCVPixelFormatType_32BGRA, null, &buffer) != 0) return error.PixelBuffer;
        defer CVPixelBufferRelease(buffer);
        if (CVPixelBufferLockBaseAddress(buffer, 0) != 0) return error.PixelBuffer;
        const base = CVPixelBufferGetBaseAddress(buffer) orelse return error.PixelBuffer;
        const stride = CVPixelBufferGetBytesPerRow(buffer);
        const row_bytes = @as(usize, style.width) * 4;
        for (0..style.height) |row| @memcpy(base[row * stride ..][0..row_bytes], image.pixels[row * row_bytes ..][0..row_bytes]);
        _ = CVPixelBufferUnlockBaseAddress(buffer, 0);
        while (!m.boolean(input, "isReadyForMoreMediaData")) {
            try check(cancel);
            if (m.integer(writer, "status") != 1) return fail(writer, "El codificador se detuvo.");
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        if (!m.send(fn (Obj, Sel, Obj, Time) callconv(.c) bool)(adaptor, m.sel("appendPixelBuffer:withPresentationTime:"), buffer, .{ .value = @intCast(frame_index), .timescale = @intCast(style.fps) })) return fail(writer, "No se pudo añadir el fotograma.");
        progress.store(@intCast(frame_index * 970 / frames), .release);
    }
    m.action(input, "markAsFinished");
    var completion: m.Completion = .{};
    var block = completion.block();
    m.send(fn (Obj, Sel, *m.Completion.Block) callconv(.c) void)(writer, m.sel("finishWritingWithCompletionHandler:"), &block);
    while (!completion.done.load(.acquire)) {
        if (cancel.load(.acquire)) m.action(writer, "cancelWriting");
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    try check(cancel);
    if (m.integer(writer, "status") != 2) return fail(writer, "No se pudo terminar el video.");
}
