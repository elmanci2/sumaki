//! Paso Video: una imagen de fondo difuminada y la onda del audio en barras blancas, en 16:9
//! (VideoView.swift + VideoExport.swift).
const std = @import("std");
const dvui = @import("dvui");
const kit = @import("../ui/kit.zig");
const T = @import("../ui/theme.zig");
const model = @import("../core/model.zig");
const store = @import("../core/store.zig");
const text = @import("../core/text.zig");
const app = @import("../app.zig");
const jobs = @import("../jobs.zig");
const studio = @import("../studio/studio.zig");
const bg = @import("../video/background.zig");
const visualizer = @import("../video/visualizer.zig");
const center = @import("../video/render_center.zig");
const native = @import("../platform/native.zig");
const studio_view = @import("studio.zig");

const Rect = dvui.Rect;
const style: visualizer.Style = .{};

// MARK: - Imagen de fondo (cargada en otro hilo)

const Loaded = struct {
    /// Nombre del archivo de imagen del que salió.
    name: []u8,
    background: bg.Image,
    /// Vista previa en RGBA premultiplicado (para la textura).
    preview: []u8,
};

var loaded: ?Loaded = null;
/// Imagen que se está cargando ahora (para no repetir).
var loading: ?[]u8 = null;
var image_error: ?[]u8 = null;
/// "Ver el video": el reproductor está abierto (por guion).
var player_story: ?[]u8 = null;

fn g() std.mem.Allocator {
    return jobs.allocator();
}

fn setImageError(msg: ?[]const u8) void {
    if (image_error) |e| g().free(e);
    image_error = if (msg) |m| jobs.dupe(m) else null;
}

fn freeLoaded() void {
    if (loaded) |*l| {
        g().free(l.name);
        l.background.deinit();
        g().free(l.preview);
    }
    loaded = null;
}

fn isLoaded(name: []const u8) bool {
    const l = loaded orelse return false;
    return std.mem.eql(u8, l.name, name);
}

fn isLoading(name: []const u8) bool {
    const l = loading orelse return false;
    return std.mem.eql(u8, l, name);
}

/// Carga (si hace falta) el fondo difuminado y la vista previa de esa imagen.
fn ensureBackground(name: []const u8) void {
    if (name.len == 0) {
        freeLoaded();
        return;
    }
    if (isLoaded(name) or isLoading(name)) return;
    if (loading) |l| g().free(l);
    loading = jobs.dupe(name);
    const path = (store.videoPath(g(), name) catch return) orelse return;
    jobs.spawn(loadWorker, .{ path, jobs.dupe(name) });
}

fn loadWorker(path: []u8, name: []u8) void {
    defer g().free(path);
    const bytes = store.readFile(g(), path, 200 << 20) catch {
        jobs.post(LoadDone, .{ .name = name, .failed = true });
        return;
    };
    defer g().free(bytes);
    var image = bg.load(g(), bytes, style) catch {
        jobs.post(LoadDone, .{ .name = name, .failed = true });
        return;
    };
    var bands: [64]f32 = undefined;
    visualizer.previewBands(bands[0..style.bar_count]);
    var frame = bg.frame(g(), image, bands[0..style.bar_count]) catch {
        image.deinit();
        jobs.post(LoadDone, .{ .name = name, .failed = true });
        return;
    };
    // BGRA → RGBA (los dos premultiplicados).
    var i: usize = 0;
    while (i + 3 < frame.pixels.len) : (i += 4) std.mem.swap(u8, &frame.pixels[i], &frame.pixels[i + 2]);
    jobs.post(LoadDone, .{ .name = name, .background = image, .preview = frame.pixels });
}

const LoadDone = struct {
    name: []u8,
    failed: bool = false,
    background: ?bg.Image = null,
    preview: ?[]u8 = null,

    pub fn apply(d: *LoadDone) void {
        if (!isLoading(d.name)) return;
        g().free(loading.?);
        loading = null;
        if (d.failed) {
            setImageError("No se pudo leer la imagen.");
            return;
        }
        freeLoaded();
        loaded = .{ .name = d.name, .background = d.background.?, .preview = d.preview.? };
        d.name = &.{};
        d.background = null;
        d.preview = null;
        setImageError(null);
    }
    pub fn deinit(d: *LoadDone) void {
        g().free(d.name);
        if (d.background) |*b| b.deinit();
        if (d.preview) |p| g().free(p);
    }
};

fn setImage(p: *model.Project, path: []const u8) void {
    const a = kit.frameAlloc();
    const bytes = store.readFile(a, path, 200 << 20) catch {
        setImageError("No se pudo leer la imagen.");
        return;
    };
    const dir = store.subdir(a, "Video") catch return;
    std.fs.cwd().makePath(dir) catch {};
    var rb: [16]u8 = undefined;
    std.crypto.random.bytes(&rb);
    const name = std.fmt.allocPrint(app.state.alloc(), "image-{X}.img", .{std.mem.readInt(u128, &rb, .big)}) catch return;
    const dest = std.fs.path.join(a, &.{ dir, name }) catch return;
    store.writeFileAtomic(dest, bytes) catch |e| {
        setImageError(@errorName(e));
        return;
    };
    removeImageFile(p);
    p.videoImageName = name;
    app.state.changed();
    setImageError(null);
}

fn removeImageFile(p: *model.Project) void {
    if (store.videoPath(kit.frameAlloc(), p.videoImageName) catch null) |old| store.deleteFile(old);
}

fn removeImage(p: *model.Project) void {
    removeImageFile(p);
    p.videoImageName = "";
    freeLoaded();
    app.state.changed();
}

fn chooseImage(p: *model.Project) void {
    if (native.openImage(kit.frameAlloc())) |path| setImage(p, path);
}

// MARK: - Vista

pub fn view(p: *model.Project, s: *model.Story) void {
    studio.bind(s, .voice);
    ensureBackground(p.videoImageName);
    if (native.takeDrop()) |path| setImage(p, path);
    if (center.isRunning() or loading != null) dvui.refresh(null, @src(), null);

    toolbar(p, s);
    kit.divider(@src(), .{});
    var sa = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both, .background = false });
    defer sa.deinit();
    var col = kit.column(@src(), 860, Rect.all(24), .{});
    defer col.deinit();
    previewCard(p, s);
    kit.gap(@src(), 1, 20);
    notes(s);
    if (videoPath(s)) |path| if (!center.isRendering(s.id)) {
        kit.gap(@src(), 1, 20);
        result(s, path);
    };
}

fn videoPath(s: *model.Story) ?[]const u8 {
    const path = (store.videoPath(kit.frameAlloc(), s.videoFileName) catch return null) orelse return null;
    return if (store.fileExists(path)) path else null;
}

fn canRender(s: *model.Story) bool {
    const c = studio.counts(s, kit.frameAlloc());
    return loaded != null and c.voice_ready > 0 and !center.isRunning();
}

fn render(s: *model.Story) void {
    if (!canRender(s)) return;
    native.hidePlayer();
    clearPlayer();
    // La primera vez, pregunta dónde guardar los videos (luego se cambia en Ajustes → Export).
    if (center.exportFolder() == null) _ = center.chooseFolder();
    center.start(s, &loaded.?.background);
}

fn clearPlayer() void {
    if (player_story) |x| g().free(x);
    player_story = null;
}

fn toolbar(p: *model.Project, s: *model.Story) void {
    const l = studio.layout(s, kit.frameAlloc());
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 60 }, .max_size_content = .height(60) });
    defer row.deinit();
    kit.statValue(@src(), "Formato", kit.fmt("{d}×{d}", .{ style.width, style.height }), 15, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 16, 1);
    var tb: [16]u8 = undefined;
    kit.statValue(@src(), "Duración", text.formatTime(&tb, l.totalDuration()), 15, .{ .gravity_y = 0.5 });
    kit.spacer(@src());
    kit.gap(@src(), 12, 1);

    const working = center.isRendering(s.id);
    const phase = center.phaseFor(s.id);
    if (working and phase != null and phase.? == .mixing) {
        studio_view.spinner(14);
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "Mezclando audio…", 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        if (kit.button(@src(), .compact, "Detener", .{ .icon = "square-fill" }, .{ .gravity_y = 0.5 })) center.cancel();
    } else if (working and phase != null and phase.? == .rendering) {
        const v = center.renderProgress();
        kit.progressBar(@src(), v, 1, T.video, 6, .{ .expand = .none, .min_size_content = .{ .w = 140, .h = 6 }, .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        kit.text(@src(), kit.fmt("{d} %", .{@as(i64, @intFromFloat(v * 100))}), 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        if (kit.button(@src(), .compact, "Detener", .{ .icon = "square-fill" }, .{ .gravity_y = 0.5 })) center.cancel();
    } else if (working and phase != null and phase.? == .saving) {
        studio_view.spinner(14);
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "Guardando…", 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    } else {
        if (p.videoImageName.len > 0) {
            if (kit.button(@src(), .compact, "Cambiar imagen", .{ .icon = "image" }, .{ .gravity_y = 0.5 })) chooseImage(p);
            kit.gap(@src(), 10, 1);
        }
        if (videoPath(s) == null) {
            if (kit.button(@src(), .primary, "Generar video", .{ .icon = "film", .tint = T.video, .enabled = canRender(s) }, .{ .gravity_y = 0.5 })) render(s);
        } else {
            if (kit.button(@src(), .compact, "Generar de nuevo", .{ .icon = "rotate-cw", .enabled = canRender(s) }, .{ .gravity_y = 0.5 })) render(s);
            kit.gap(@src(), 10, 1);
            if (kit.button(@src(), .primary, "Siguiente: Publicar", .{ .icon = "arrow-right" }, .{ .gravity_y = 0.5 })) app.state.setStep(.publish);
        }
    }
}

// MARK: - Vista previa

fn previewCard(p: *model.Project, s: *model.Story) void {
    const col_w = dvui.parentGet().data().contentRect().w;
    const w = if (col_w > 0) col_w else 812;
    const h = w * 9 / 16;
    var card = dvui.overlay(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 10, .h = h }, .max_size_content = .height(h), .background = true, .color_fill = T.surface, .corner_radius = Rect.all(12) });
    defer card.deinit();
    if (loaded) |l| {
        _ = dvui.image(@src(), .{ .source = .{ .pixelsPMA = .{ .rgba = @ptrCast(l.preview), .width = style.width, .height = style.height } } }, .{ .expand = .both, .corner_radius = Rect.all(12), .padding = .{}, .margin = .{} });
        if (!center.isRendering(s.id)) {
            if (kit.button(@src(), .compact, "", .{ .icon = "x" }, .{ .gravity_x = 1, .gravity_y = 0, .margin = Rect.all(10) })) removeImage(p);
        }
        return;
    }
    if (loading != null) {
        var c = kit.vstack(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        defer c.deinit();
        studio_view.spinner(20);
        return;
    }
    var v = kit.vstack(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5, .padding = Rect.all(20), .max_size_content = .width(360) });
    defer v.deinit();
    kit.iconTile(@src(), "image", T.video, 52, .{ .gravity_x = 0.5 });
    kit.gap(@src(), 1, 12);
    kit.text(@src(), "Sube la imagen de fondo", 16, .semibold, T.text_primary, .{ .gravity_x = 0.5 });
    kit.gap(@src(), 1, 12);
    kit.centeredParagraph(@src(), "Se mostrará muy difuminada, con la onda del audio en barras blancas en el centro.", 13, .regular, T.text_muted, .{});
    kit.gap(@src(), 1, 12);
    if (kit.button(@src(), .primary, "Elegir imagen", .{ .icon = "image" }, .{ .gravity_x = 0.5 })) chooseImage(p);
}

// MARK: - Avisos

fn note(str: []const u8, icon: []const u8, color: dvui.Color, id: usize) void {
    var row = kit.hstack(@src(), .{ .id_extra = id, .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(14), .padding = Rect.all(10), .margin = .{ .h = 8 } });
    defer row.deinit();
    kit.iconTile(@src(), icon, color, 22, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 10, 1);
    kit.paragraph(@src(), str, 13, .regular, T.text_primary, .{ .gravity_y = 0.5 });
}

/// Qué entra en el video, según los interruptores de los pasos Voz y Sonido.
fn contents(s: *model.Story) []const u8 {
    const a = kit.frameAlloc();
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(a, "la voz") catch {};
    parts.append(a, if (studio.showsLayer() and s.soundLayer.len > 0) "la capa de sonido" else "sin capa de sonido") catch {};
    if (s.doc().counts().effects > 0) parts.append(a, if (studio.showsEffects()) "los @SONIDO" else "sin @SONIDO") catch {};
    parts.append(a, if (studio.showsPauses()) "las pausas" else "sin pausas") catch {};
    parts.append(a, if (studio.showsQuestionPauses()) "las esperas en las preguntas" else "sin esperas en las preguntas") catch {};
    // "a, b, c y d" (ListFormatter en español).
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "El video llevará ") catch {};
    for (parts.items, 0..) |x, i| {
        if (i > 0) out.appendSlice(a, if (i == parts.items.len - 1) " y " else ", ") catch {};
        out.appendSlice(a, x) catch {};
    }
    out.append(a, '.') catch {};
    return out.items;
}

fn notes(s: *model.Story) void {
    var v = kit.vstack(@src(), .{ .expand = .horizontal });
    defer v.deinit();
    note(contents(s), "sliders-horizontal", T.text_muted, 0);
    const c = studio.counts(s, kit.frameAlloc());
    if (c.voice_ready == 0) {
        note("Genera primero la voz en el paso Voz.", "audio-waveform", T.layer, 1);
    } else if (c.voice_total > c.voice_ready) {
        var missing: usize = 0;
        for (s.doc().blocks) |b| for (b.segments) |seg| if (seg.kind == .narration and s.activeTake(seg.id) == null) {
            missing += 1;
        };
        if (missing > 0) note(kit.fmt("Faltan {d} segmentos de voz: en el video serán silencio.", .{missing}), "triangle-alert", T.layer, 1);
    }
    if (image_error) |e| note(e, "x", T.danger, 2);
    if (center.phaseFor(s.id)) |ph| switch (ph) {
        .failed => |msg| note(msg, "x", T.danger, 3),
        .done => |saved| if (saved) |path| note(kit.fmt("Guardado en {s}", .{path}), "check", T.create, 4),
        else => {},
    };
    if (videoPath(s) != null and center.exportFolder() == null) {
        note("Elige en Ajustes → Export la carpeta donde se guardarán los videos.", "folder", T.text_muted, 5);
    }
    if (center.isRendering(s.id)) {
        note("Puedes seguir usando la app. Un audio de 30 minutos tarda unos minutos en renderizarse.", "info", T.accent, 6);
    }
}

// MARK: - Resultado

fn fileSize(buf: []u8, path: []const u8) []const u8 {
    const st = std.fs.cwd().statFile(path) catch return "";
    const b: f64 = @floatFromInt(st.size);
    // ByteCountFormatter (.file): base 1000.
    if (b >= 1e9) return std.fmt.bufPrint(buf, "{d:.2} GB", .{b / 1e9}) catch "";
    if (b >= 1e6) return std.fmt.bufPrint(buf, "{d:.1} MB", .{b / 1e6}) catch "";
    return std.fmt.bufPrint(buf, "{d:.0} KB", .{b / 1e3}) catch "";
}

extern "c" fn localtime_r(t: *const i64, out: *anyopaque) ?*anyopaque;
extern "c" fn strftime(buf: [*]u8, max: usize, format: [*:0]const u8, tm: *const anyopaque) usize;

/// "15 dic 2026, 17:42" (`.formatted(date: .abbreviated, time: .shortened)` en español).
fn renderedDate(buf: []u8, unix: f64) []const u8 {
    const months = [_][]const u8{ "ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sept", "oct", "nov", "dic" };
    var tm: [128]u8 align(16) = undefined;
    const t: i64 = @intFromFloat(unix);
    if (localtime_r(&t, &tm) == null) return "";
    var parts: [32]u8 = undefined;
    const n = strftime(&parts, parts.len, "%d %m %Y %H:%M", &tm);
    var it = std.mem.tokenizeScalar(u8, parts[0..n], ' ');
    const d = std.fmt.parseInt(u32, it.next() orelse "1", 10) catch 1;
    const mo = std.fmt.parseInt(usize, it.next() orelse "1", 10) catch 1;
    const y = it.next() orelse "";
    const hm = it.next() orelse "";
    return std.fmt.bufPrint(buf, "{d} {s} {s}, {s}", .{ d, months[@min(mo, 12) - 1], y, hm }) catch "";
}

fn result(s: *model.Story, path: []const u8) void {
    var card = kit.card(@src(), .{ .padding = Rect.all(16), .corner_radius = Rect.all(12) });
    defer card.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.iconTile(@src(), "check", T.create, 24, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        kit.text(@src(), "Video listo", 15, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
        if (s.videoRenderedAt) |date| {
            kit.gap(@src(), 8, 1);
            var db: [64]u8 = undefined;
            var sb: [32]u8 = undefined;
            kit.text(@src(), kit.fmt("· {s} · {s}", .{ renderedDate(&db, date), fileSize(&sb, path) }), 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        }
        kit.spacer(@src());
        if (kit.button(@src(), .compact, "Mostrar en Finder", .{ .icon = "folder" }, .{ .gravity_y = 0.5 })) {
            const a = kit.frameAlloc();
            if (center.phaseFor(s.id)) |ph| switch (ph) {
                .done => |saved| if (saved) |x| native.reveal(a, x) else revealDefault(a, path),
                else => revealDefault(a, path),
            } else revealDefault(a, path);
        }
        kit.gap(@src(), 8, 1);
        if (kit.button(@src(), .compact, "Guardar…", .{ .icon = "download" }, .{ .gravity_y = 0.5 })) save(s, path);
    }
    kit.gap(@src(), 1, 12);
    const open = if (player_story) |x| std.mem.eql(u8, x, s.id) else false;
    if (open) {
        // Hueco 16:9 donde se coloca el reproductor nativo.
        const w = card.data().contentRect().w;
        const h = (if (w > 0) w else 780) * 9 / 16;
        var slot = kit.vstack(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 10, .h = h }, .max_size_content = .height(h), .background = true, .color_fill = T.ink, .corner_radius = Rect.all(12) });
        const r = slot.data().borderRectScale().r.toNatural();
        slot.deinit();
        // Solo si el hueco está a la vista (dentro del área con scroll).
        const visible = dvui.clipGet().toNatural();
        if (visible.intersect(r).h >= r.h - 1) native.showPlayer(kit.frameAlloc(), path, r);
    } else {
        if (kit.button(@src(), .secondary, "Ver el video", .{ .icon = "play-fill" }, .{})) {
            clearPlayer();
            player_story = jobs.dupe(s.id);
        }
    }
}

fn revealDefault(a: std.mem.Allocator, path: []const u8) void {
    if (center.exportFolder()) |f| native.reveal(a, f) else native.reveal(a, path);
}

fn save(s: *model.Story, path: []const u8) void {
    const a = kit.frameAlloc();
    const base = center.fileName(a, s.displayTitle()) catch "Sumaki";
    const dest = native.savePanel(a, center.exportFolder(), kit.fmt("{s}.mp4", .{base})) orelse return;
    std.fs.cwd().deleteFile(dest) catch {};
    std.fs.cwd().copyFile(path, std.fs.cwd(), dest, .{}) catch {};
}
