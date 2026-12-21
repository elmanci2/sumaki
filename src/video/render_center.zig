//! Render de video en curso (uno a la vez). Es global para que el aviso flotante lo siga aunque
//! cambies de proyecto o de paso (RenderCenter.swift + VideoStore.swift + ExportFolder.swift).
const std = @import("std");
const jobs = @import("../jobs.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const store = @import("../core/store.zig");
const audio = @import("../audio.zig");
const bg = @import("background.zig");
const renderer = @import("renderer.zig");
const visualizer = @import("visualizer.zig");
const native = @import("../platform/native.zig");
const MixInput = @import("mix_input.zig").Input;

pub const folder_key = "export.videoFolder";

pub const Phase = union(enum) {
    mixing,
    rendering,
    saving,
    /// Terminado. `saved`: carpeta con video, audio y miniatura (null si no hay carpeta de videos).
    done: ?[]u8,
    failed: []u8,
};

pub const Job = struct {
    story_id: []u8,
    title: []u8,
    phase: Phase,
};

pub var job: ?Job = null;
/// El hilo sigue vivo (aunque se haya pedido detener).
var alive = std.atomic.Value(bool).init(false);
var cancel_flag = std.atomic.Value(bool).init(false);
/// Por mil: mezcla y luego fotogramas.
var mix_progress = std.atomic.Value(u32).init(0);
var frame_progress = std.atomic.Value(u32).init(0);

pub fn isRunning() bool {
    return alive.load(.acquire);
}

fn g() std.mem.Allocator {
    return jobs.allocator();
}

/// 0…1 de todo el proceso.
pub fn progress() f64 {
    const j = job orelse return 0;
    return switch (j.phase) {
        .mixing => 0.02,
        .rendering => 0.03 + renderProgress() * 0.95,
        .saving => 0.99,
        .done => 1,
        .failed => 0,
    };
}

/// 0…1 de los fotogramas.
pub fn renderProgress() f64 {
    return @as(f64, @floatFromInt(@min(frame_progress.load(.acquire), 1000))) / 1000;
}

pub fn isRendering(story_id: []const u8) bool {
    const j = job orelse return false;
    return isRunning() and std.mem.eql(u8, j.story_id, story_id);
}

pub fn phaseFor(story_id: []const u8) ?Phase {
    const j = job orelse return null;
    return if (std.mem.eql(u8, j.story_id, story_id)) j.phase else null;
}

fn setPhase(p: Phase) void {
    if (job) |*j| {
        freePhase(j.phase);
        j.phase = p;
    }
}

fn freePhase(p: Phase) void {
    switch (p) {
        .done => |s| if (s) |x| g().free(x),
        .failed => |s| g().free(s),
        else => {},
    }
}

fn clearJob() void {
    const j = job orelse return;
    freePhase(j.phase);
    g().free(j.story_id);
    g().free(j.title);
    job = null;
}

pub fn cancel() void {
    cancel_flag.store(true, .release);
}

/// Cierra el aviso de "terminado" o "error".
pub fn dismiss() void {
    if (isRunning()) return;
    clearJob();
}

// MARK: - Carpeta de videos

/// Carpeta donde se guardan los videos (Ajustes → Export), si existe.
pub fn exportFolder() ?[]const u8 {
    const p = app.state.prefs.str(folder_key, "");
    if (p.len == 0) return null;
    std.fs.cwd().access(p, .{}) catch return null;
    return p;
}

/// Pide la carpeta con el panel del sistema y la guarda.
pub fn chooseFolder() ?[]const u8 {
    const a = app.state.alloc();
    const p = native.chooseFolder(a, "Elegir carpeta") orelse return null;
    app.state.prefs.setStr(folder_key, p);
    return app.state.prefs.str(folder_key, "");
}

/// Título sin caracteres que no valen en un nombre de archivo.
pub fn fileName(a: std.mem.Allocator, title: []const u8) ![]const u8 {
    var cleaned: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, title, "/:\\?%*|\"<>\n\r\t ");
    while (it.next()) |w| {
        if (cleaned.items.len > 0) try cleaned.append(a, ' ');
        try cleaned.appendSlice(a, w);
    }
    if (cleaned.items.len == 0) return "Sumaki";
    // 120 caracteres como máximo.
    var i: usize = 0;
    var n: usize = 0;
    while (i < cleaned.items.len and n < 120) : (n += 1) i += std.unicode.utf8ByteSequenceLength(cleaned.items[i]) catch 1;
    return cleaned.items[0..@min(i, cleaned.items.len)];
}

fn tempPath(a: std.mem.Allocator, ext: []const u8) ![]u8 {
    const dir = std.posix.getenv("TMPDIR") orelse "/tmp";
    var bytes: [8]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    return std.fmt.allocPrint(a, "{s}{s}sumaki-{x}.{s}", .{ dir, if (std.mem.endsWith(u8, dir, "/")) "" else "/", std.mem.readInt(u64, &bytes, .big), ext });
}

// MARK: - Render

/// Empieza a renderizar: copia todo lo que necesita (el guion puede cambiar mientras tanto).
pub fn start(story: *model.Story, background: *const bg.Image) void {
    if (isRunning()) return;
    clearJob();
    const arena = g().create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(g());
    const a = arena.allocator();
    const input = MixInput.snapshot(a, story) catch return;
    const pixels = a.dupe(u8, background.pixels) catch return;
    const video_dir = store.subdir(a, "Video") catch return;
    std.fs.cwd().makePath(video_dir) catch {};
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const name = std.fmt.allocPrint(a, "video-{X}.mp4", .{std.mem.readInt(u128, &bytes, .big)}) catch return;
    const folder: ?[]const u8 = if (exportFolder()) |f| (a.dupe(u8, f) catch null) else null;

    job = .{ .story_id = jobs.dupe(story.id), .title = jobs.dupe(story.displayTitle()), .phase = .mixing };
    cancel_flag.store(false, .release);
    mix_progress.store(0, .release);
    frame_progress.store(0, .release);
    alive.store(true, .release);
    jobs.spawn(worker, .{Work{
        .arena = arena,
        .story_id = a.dupe(u8, story.id) catch "",
        .title = a.dupe(u8, story.displayTitle()) catch "",
        .input = input,
        .background = .{ .allocator = a, .style = background.style, .pixels = pixels },
        .name = name,
        .output = std.fs.path.join(a, &.{ video_dir, name }) catch return,
        .folder = folder,
    }});
}

const Work = struct {
    arena: *std.heap.ArenaAllocator,
    story_id: []const u8,
    title: []const u8,
    input: MixInput,
    background: bg.Image,
    name: []const u8,
    output: []const u8,
    folder: ?[]const u8,
};

fn worker(w: Work) void {
    defer {
        w.arena.deinit();
        g().destroy(w.arena);
        alive.store(false, .release);
        jobs.post(Ended, .{});
    }
    const a = w.arena.allocator();
    const wav = tempPath(a, "wav") catch return;
    const m4a = tempPath(a, "m4a") catch return;
    const silent = tempPath(a, "mov") catch return;
    defer std.fs.cwd().deleteFile(wav) catch {};
    defer std.fs.cwd().deleteFile(m4a) catch {};
    run(a, w, wav, m4a, silent) catch |e| {
        if (cancel_flag.load(.acquire) or e == error.Cancelled) {
            jobs.post(Update, .{ .kind = .cancelled });
            return;
        }
        const msg = if (renderer.last_error_len > 0) renderer.errorMessage() else @errorName(e);
        jobs.post(Update, .{ .kind = .failed, .text = jobs.dupe(msg) });
    };
}

fn run(a: std.mem.Allocator, w: Work, wav: []const u8, m4a: []const u8, silent: []const u8) !void {
    try audio.renderWav(wav, w.input.files, w.input.sources, w.input.duration, &cancel_flag, &mix_progress);
    try renderer.encodeAudio(a, wav, m4a, &cancel_flag);
    if (cancel_flag.load(.acquire)) return error.Cancelled;
    jobs.post(Update, .{ .kind = .rendering });
    try renderer.render(a, wav, m4a, w.background, silent, w.output, &cancel_flag, &frame_progress);
    if (cancel_flag.load(.acquire)) return error.Cancelled;
    jobs.post(Update, .{ .kind = .rendered, .text = jobs.dupe(w.name), .story_id = jobs.dupe(w.story_id) });

    jobs.post(Update, .{ .kind = .saving });
    var saved: ?[]const u8 = null;
    if (w.folder) |folder| {
        saved = save(a, folder, w, m4a) catch |e| {
            const msg = std.fmt.allocPrint(a, "El video se creó, pero no se pudo guardar en la carpeta: {s}", .{@errorName(e)}) catch "error";
            jobs.post(Update, .{ .kind = .failed, .text = jobs.dupe(msg) });
            return;
        };
    }
    jobs.post(Update, .{ .kind = .done, .text = if (saved) |s| jobs.dupe(s) else null });
}

/// Crea en la carpeta de videos una carpeta con el título ("Título", "Título 2"…) y guarda dentro
/// el video, el audio y la miniatura.
fn save(a: std.mem.Allocator, folder: []const u8, w: Work, m4a: []const u8) ![]const u8 {
    const base = try fileName(a, w.title);
    var dest = try std.fs.path.join(a, &.{ folder, base });
    var number: usize = 2;
    while (true) : (number += 1) {
        std.fs.cwd().access(dest, .{}) catch break;
        dest = try std.fmt.allocPrint(a, "{s}/{s} {d}", .{ folder, base, number });
    }
    try std.fs.cwd().makePath(dest);
    const video_dest = try std.fmt.allocPrint(a, "{s}/{s}.mp4", .{ dest, base });
    try std.fs.cwd().copyFile(w.output, std.fs.cwd(), video_dest, .{});
    const audio_dest = try std.fmt.allocPrint(a, "{s}/{s}.m4a", .{ dest, base });
    try std.fs.cwd().copyFile(m4a, std.fs.cwd(), audio_dest, .{});
    var bands: [64]f32 = undefined;
    visualizer.previewBands(bands[0..w.background.style.bar_count]);
    var thumb = try bg.frame(a, w.background, bands[0..w.background.style.bar_count]);
    defer thumb.deinit();
    const thumb_dest = try std.fmt.allocPrint(a, "{s}/{s} - miniatura.jpg", .{ dest, base });
    try native.writeJPEG(a, thumb.pixels, w.background.style.width, w.background.style.height, thumb_dest);
    return dest;
}

const Update = struct {
    kind: enum { rendering, rendered, saving, done, failed, cancelled },
    text: ?[]u8 = null,
    story_id: ?[]u8 = null,

    pub fn apply(u: *Update) void {
        switch (u.kind) {
            .rendering => setPhase(.rendering),
            .saving => setPhase(.saving),
            .rendered => {
                const s = app.state.library().findStory(u.story_id.?) orelse return;
                const a = app.state.alloc();
                // El video anterior se borra.
                if (store.videoPath(a, s.videoFileName) catch null) |old| store.deleteFile(old);
                s.videoFileName = a.dupe(u8, u.text.?) catch return;
                s.videoRenderedAt = model.now();
                app.state.changed();
            },
            .done => {
                setPhase(.{ .done = if (u.text) |t| jobs.dupe(t) else null });
            },
            .failed => setPhase(.{ .failed = jobs.dupe(u.text orelse "error") }),
            .cancelled => clearJob(),
        }
    }
    pub fn deinit(u: *Update) void {
        if (u.text) |t| g().free(t);
        if (u.story_id) |t| g().free(t);
    }
};

/// El hilo terminó: refresca la interfaz.
const Ended = struct {
    pub fn apply(_: *Ended) void {}
    pub fn deinit(_: *Ended) void {}
};
