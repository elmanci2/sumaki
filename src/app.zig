//! Estado global de la app: biblioteca, ajustes, selección y ventana modal abierta.
const std = @import("std");
const model = @import("core/model.zig");
const store = @import("core/store.zig");
const T = @import("ui/theme.zig");

pub const Modal = enum { none, new_project, settings, generate };

/// Pasos de un proyecto (ProjectStep).
pub const Step = enum {
    script,
    voice,
    sound,
    video,
    publish,

    pub const all = [_]Step{ .script, .voice, .sound, .video, .publish };

    pub fn title(s: Step) []const u8 {
        return switch (s) {
            .script => "Guion",
            .voice => "Voz",
            .sound => "Sonido",
            .video => "Video",
            .publish => "Publicar",
        };
    }

    pub fn icon(s: Step) []const u8 {
        return switch (s) {
            .script => "file-text",
            .voice => "audio-waveform",
            .sound => "layers",
            .video => "film",
            .publish => "send",
        };
    }

    pub fn color(s: Step) @import("dvui").Color {
        return switch (s) {
            .script => T.ink,
            .voice => T.voice,
            .sound => T.layer,
            .video => T.video,
            .publish => T.publish,
        };
    }

    pub fn homeDetail(s: Step) []const u8 {
        return switch (s) {
            .script => "La IA escribe el roleplay.",
            .voice => "ElevenLabs le da voz.",
            .sound => "Capa de efectos y ambiente.",
            .video => "Imagen + mezcla final.",
            .publish => "Títulos y descripción.",
        };
    }

    pub fn next(s: Step) ?Step {
        const i = @intFromEnum(s);
        return if (i + 1 < all.len) all[i + 1] else null;
    }

    pub const Status = struct { text: []const u8, done: bool };

    /// Texto de estado del paso ("12/40", "Listo"…). `buf` guarda el texto con números.
    pub fn status(s: Step, p: ?model.Progress, buf: []u8) Status {
        const pr = p orelse return .{ .text = if (s == .script) "Por hacer" else "—", .done = false };
        return switch (s) {
            .script => .{ .text = "Listo", .done = true },
            .voice => if (pr.voiceDone()) .{ .text = "Lista", .done = true } else .{ .text = std.fmt.bufPrint(buf, "{d}/{d}", .{ pr.voiceReady, pr.voiceTotal }) catch "", .done = false },
            .sound => if (pr.layerTotal == 0) .{ .text = "Por hacer", .done = false } else if (pr.soundDone()) .{ .text = "Listo", .done = true } else .{ .text = std.fmt.bufPrint(buf, "{d}/{d}", .{ pr.layerReady, pr.layerTotal }) catch "", .done = false },
            .video => if (pr.hasVideo) .{ .text = "Listo", .done = true } else .{ .text = "Por hacer", .done = false },
            .publish => if (pr.hasMetadata) .{ .text = "Listo", .done = true } else .{ .text = "Por hacer", .done = false },
        };
    }

    pub fn fromString(str: []const u8) Step {
        return std.meta.stringToEnum(Step, str) orelse .script;
    }
};

pub const App = struct {
    gpa: std.mem.Allocator,
    lib: store.LibraryStore,
    prefs: store.Prefs,
    /// Proyecto abierto (id, en memoria propia).
    selected: ?[]u8 = null,
    modal: Modal = .none,
    shows_sidebar: bool = true,
    /// Proyecto pendiente de confirmar su borrado.
    pending_delete: ?[]u8 = null,
    search: std.ArrayList(u8) = .empty,
    /// Versión elegida del proyecto abierto: "" = original; si no, el código del idioma.
    language: []u8 = &.{},
    /// Confirmar el borrado de la versión abierta.
    confirms_delete_version: bool = false,

    pub fn library(a: *App) *model.Library {
        return &a.lib.lib;
    }

    pub fn alloc(a: *App) std.mem.Allocator {
        return a.lib.allocator();
    }

    pub fn selectedProject(a: *App) ?*model.Project {
        const id = a.selected orelse return null;
        return a.lib.lib.findProject(id);
    }

    pub fn select(a: *App, id: ?[]const u8) void {
        if (a.selected) |old| a.gpa.free(old);
        a.selected = if (id) |i| a.gpa.dupe(u8, i) catch null else null;
        a.setLanguage("");
    }

    pub fn setLanguage(a: *App, code: []const u8) void {
        if (a.language.len > 0) a.gpa.free(a.language);
        a.language = if (code.len > 0) a.gpa.dupe(u8, code) catch &.{} else &.{};
    }

    pub fn step(a: *App) Step {
        return Step.fromString(a.prefs.str("project.step", "script"));
    }

    pub fn setStep(a: *App, s: Step) void {
        a.prefs.setStr("project.step", @tagName(s));
    }

    pub fn changed(a: *App) void {
        a.lib.markDirty();
    }

    /// Proyectos ordenados por fecha de cambio (más reciente primero).
    pub fn sortedProjects(a: *App, arena: std.mem.Allocator) ![]*model.Project {
        const list = try arena.alloc(*model.Project, a.lib.lib.projects.len);
        for (a.lib.lib.projects, 0..) |*p, i| list[i] = p;
        std.mem.sort(*model.Project, list, {}, struct {
            fn lt(_: void, x: *model.Project, y: *model.Project) bool {
                return x.updatedAt > y.updatedAt;
            }
        }.lt);
        return list;
    }

    pub fn createProject(a: *App, name: []const u8, summary: []const u8) !void {
        const al = a.alloc();
        const p: model.Project = .{
            .id = try model.newUUID(al),
            .name = try al.dupe(u8, name),
            .summary = try al.dupe(u8, summary),
            .createdAt = model.now(),
            .updatedAt = model.now(),
        };
        a.lib.lib.projects = try model.appended(model.Project, al, a.lib.lib.projects, p);
        a.select(p.id);
        a.changed();
    }

    /// Borra el proyecto con sus audios y videos.
    pub fn deleteProject(a: *App, id: []const u8) void {
        const lib = &a.lib.lib;
        for (lib.projects, 0..) |*p, i| {
            if (!std.mem.eql(u8, p.id, id)) continue;
            var arena = std.heap.ArenaAllocator.init(a.gpa);
            defer arena.deinit();
            for (p.stories) |*s| deleteStoryFiles(arena.allocator(), s);
            if (store.videoPath(arena.allocator(), p.videoImageName) catch null) |vp| store.deleteFile(vp);
            if (a.selected) |sel| if (std.mem.eql(u8, sel, id)) a.select(null);
            lib.projects = model.removedAt(model.Project, a.alloc(), lib.projects, i) catch return;
            a.changed();
            return;
        }
    }
};

/// Borra del disco los audios y el video de un guion.
pub fn deleteStoryFiles(arena: std.mem.Allocator, s: *const model.Story) void {
    for (s.takes) |t| {
        const p = store.audioPath(arena, t) catch continue;
        store.deleteFile(p);
    }
    if (store.videoPath(arena, s.videoFileName) catch null) |vp| store.deleteFile(vp);
}

pub var state: App = undefined;

/// "hace 5 minutos", "ayer", "hace 3 días" (como `.relative(presentation: .named)` en español).
pub fn relativeDate(buf: []u8, t: f64) []const u8 {
    const diff = model.now() - t;
    if (diff < 0) return "ahora";
    const mins = diff / 60;
    const hours = mins / 60;
    const days = hours / 24;
    if (mins < 1) return std.fmt.bufPrint(buf, "hace {d} segundos", .{@as(i64, @intFromFloat(@max(1, diff)))}) catch "";
    if (mins < 60) {
        const m: i64 = @intFromFloat(mins);
        return if (m == 1) "hace 1 minuto" else std.fmt.bufPrint(buf, "hace {d} minutos", .{m}) catch "";
    }
    if (hours < 24) {
        const h: i64 = @intFromFloat(hours);
        return if (h == 1) "hace 1 hora" else std.fmt.bufPrint(buf, "hace {d} horas", .{h}) catch "";
    }
    if (days < 2) return "ayer";
    if (days < 7) return std.fmt.bufPrint(buf, "hace {d} días", .{@as(i64, @intFromFloat(days))}) catch "";
    if (days < 14) return "la semana pasada";
    if (days < 30) return std.fmt.bufPrint(buf, "hace {d} semanas", .{@as(i64, @intFromFloat(days / 7))}) catch "";
    if (days < 60) return "el mes pasado";
    if (days < 365) return std.fmt.bufPrint(buf, "hace {d} meses", .{@as(i64, @intFromFloat(days / 30))}) catch "";
    return std.fmt.bufPrint(buf, "hace {d} años", .{@as(i64, @intFromFloat(days / 365))}) catch "";
}
