//! Paso Publicar, equivalente a MetadataView.swift.
const std = @import("std");
const dvui = @import("dvui");
const kit = @import("../ui/kit.zig");
const T = @import("../ui/theme.zig");
const model = @import("../core/model.zig");
const text = @import("../core/text.zig");
const app = @import("../app.zig");
const studio = @import("../studio/studio.zig");
const writer = @import("../services/writer.zig");
const ai = @import("../services/ai.zig");
const jobs = @import("../jobs.zig");
const notice = @import("story.zig").notice;
const Rect = dvui.Rect;

/// SF Mono 13 es un 8 % más ancha que Hack 13; se agranda Hack y se ajusta el interlineado (16 pt por línea).
const chapters_font = blk: {
    var f = T.mono(13 * 1.08, false);
    f.line_height_factor *= 0.951;
    break :blk f;
};
var title_buffer: std.ArrayList(u8) = .empty;
var description_buffer: std.ArrayList(u8) = .empty;
var bound_id: []const u8 = "";
var running: ?*jobs.Token = null;
var error_message: ?[]u8 = null;
var copied: []const u8 = "";
var copied_at: i64 = 0;
var visible_this_frame = false;

pub fn beginFrame() void {
    visible_this_frame = false;
}
pub fn endFrame() void {
    if (!visible_this_frame) leave();
}

pub fn leave() void {
    if (running) |token| {
        token.cancel();
        token.release();
        running = null;
    }
}

fn sync(buffer: *std.ArrayList(u8), value: []const u8) void {
    if (std.mem.eql(u8, buffer.items, value)) return;
    buffer.clearRetainingCapacity();
    buffer.appendSlice(app.state.gpa, value) catch {};
}

fn clearError() void {
    if (error_message) |e| jobs.allocator().free(e);
    error_message = null;
}

pub fn view(p: *model.Project, s: *model.Story) void {
    visible_this_frame = true;
    if (!std.mem.eql(u8, bound_id, s.id)) {
        leave();
        clearError();
        if (bound_id.len > 0) app.state.gpa.free(bound_id);
        bound_id = app.state.gpa.dupe(u8, s.id) catch "";
        copied = "";
    }
    sync(&title_buffer, s.metadataTitle);
    sync(&description_buffer, s.metadataDescription);
    if (copied.len > 0) {
        if (std.time.milliTimestamp() - copied_at >= 1500) copied = "" else dvui.refresh(null, @src(), null);
    }
    const chapters = chapterText(s);
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 60 }, .max_size_content = .height(60) });
        defer row.deinit();
        kit.statValue(@src(), "Título", if (s.metadataTitle.len == 0) "—" else kit.fmt("{d}/100", .{text.charCount(s.metadataTitle)}), 15, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 16, 1);
        kit.statValue(@src(), "Capítulos", if (chapters) |c| kit.fmt("{d}", .{std.mem.count(u8, c, "\n") + 1}) else "—", 15, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        if (running != null) {
            kit.text(@src(), "Pensando títulos…", 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 10, 1);
            if (kit.button(@src(), .compact, "Detener", .{ .icon = "square" }, .{ .gravity_y = 0.5 })) leave();
        } else {
            if (kit.button(@src(), if (s.metadataTitles.len == 0) .primary else .compact, if (s.metadataTitles.len == 0) "Generar con IA" else "Generar otros", .{ .icon = "sparkles", .tint = T.publish }, .{ .gravity_y = 0.5 })) generate(s);
            if (s.metadataTitles.len > 0) {
                kit.gap(@src(), 10, 1);
                copyButton(@src(), kit.fmt("{s}\n\n{s}", .{ s.metadataTitle, fullDescription(s, chapters) }), "all", "Copiar todo", .primary, s.metadataTitle.len > 0);
            }
        }
    }
    kit.divider(@src(), .{});
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = kit.column(@src(), 860, Rect.all(24), .{});
    defer col.deinit();
    if (error_message) |e| {
        notice(@src(), "x", T.danger, e, .{});
        kit.gap(@src(), 1, 24);
    }
    if (s.metadataTitles.len == 0 and s.metadataTitle.len == 0 and running == null) {
        if (kit.emptyState(@src(), "send", T.publish, "Listo para publicar", "La IA te sugerirá varios títulos (máx. 100 caracteres, siempre con «ASMR Roleplay») y la descripción del video, con capítulos calculados del audio.", "Generar con IA", .{ .min_size_content = .{ .w = 10, .h = 380 } })) generate(s);
        return;
    }
    {
        var card = kit.card(@src(), .{ .padding = Rect.all(18), .corner_radius = Rect.all(12) });
        defer card.deinit();
        heading(@src(), "Título", "a-large-small", T.ink); // SF "textformat"
        kit.gap(@src(), 1, 12);
        const valid = s.metadataTitle.len == 0 or (text.charCount(s.metadataTitle) <= 100 and writer.containsRequired(s.metadataTitle));
        var field = kit.textArea(@src(), &title_buffer, "Elige una sugerencia o escribe tu título", 16, 24, .{ .color_fill = T.content, .border = Rect.all(1), .color_border = if (valid) T.divider else T.danger });
        field.deinit();
        saveField(p, &s.metadataTitle, title_buffer.items);
        kit.gap(@src(), 1, 6);
        {
            var row = kit.hstack(@src(), .{ .expand = .horizontal });
            defer row.deinit();
            counter(text.charCount(s.metadataTitle), 100);
            if (s.metadataTitle.len > 0 and !writer.containsRequired(s.metadataTitle)) {
                kit.gap(@src(), 10, 1);
                kit.text(@src(), "Falta «ASMR Roleplay»", 12, .regular, T.danger, .{ .gravity_y = 0.5 });
            }
            kit.spacer(@src());
            copyButton(@src(), s.metadataTitle, "title", "Copiar", .compact, s.metadataTitle.len > 0);
        }
        if (s.metadataTitles.len > 0) {
            kit.gap(@src(), 1, 18);
            kit.sectionLabel(@src(), "Sugerencias", .{});
            for (s.metadataTitles, 0..) |title, i| {
                kit.gap(@src(), 1, 6);
                const chosen = std.mem.eql(u8, title, s.metadataTitle);
                var b = kit.pressable(@src(), .{ .id_extra = i, .expand = .horizontal, .background = true, .color_fill = if (chosen) T.active_fill else T.content, .corner_radius = Rect.all(10), .padding = .{ .x = 14, .w = 14, .y = 11, .h = 11 } });
                if (b.clicked()) saveField(p, &s.metadataTitle, title);
                var row = kit.hstack(@src(), .{ .expand = .horizontal });
                kit.icon(@src(), if (chosen) "circle-check-fill" else "circle", 16, if (chosen) T.active_text else T.field_border, .{ .gravity_y = 0.5 });
                kit.gap(@src(), 10, 1);
                kit.paragraph(@src(), title, 14, .regular, T.text_primary, .{ .expand = .horizontal });
                kit.gap(@src(), 10, 1);
                kit.text(@src(), kit.fmt("{d}", .{text.charCount(title)}), 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
                row.deinit();
                b.deinit();
            }
        }
    }
    kit.gap(@src(), 1, 24);
    {
        var card = kit.card(@src(), .{ .padding = Rect.all(18), .corner_radius = Rect.all(12) });
        defer card.deinit();
        {
            var row = kit.hstack(@src(), .{ .expand = .horizontal });
            defer row.deinit();
            heading(@src(), "Descripción", "align-left", T.publish);
            kit.spacer(@src());
            copyButton(@src(), fullDescription(s, chapters), "description", "Copiar", .compact, fullDescription(s, chapters).len > 0);
        }
        kit.gap(@src(), 1, 12);
        // TextEditor con .padding(12) + los 5 pt de margen de línea de NSTextView.
        var field = kit.textArea(@src(), &description_buffer, "", 14, 236, .{ .color_fill = T.content, .padding = .{ .x = 17, .y = 11, .w = 17, .h = 11 } });
        field.deinit();
        saveField(p, &s.metadataDescription, description_buffer.items);
        kit.gap(@src(), 1, 12);
        {
            var box = kit.card(@src(), .{ .padding = Rect.all(14), .color_fill = T.content, .corner_radius = Rect.all(10) });
            defer box.deinit();
            {
                // Icono de lista, "Capítulos" y la ayuda (ⓘ), como en la app Swift.
                var head = kit.hstack(@src(), .{});
                defer head.deinit();
                kit.icon(@src(), "list-ordered", 13, T.text_muted, .{ .gravity_y = 0.5 });
                kit.gap(@src(), 6, 1);
                kit.text(@src(), "Capítulos", 13, .semibold, T.text_muted, .{ .gravity_y = 0.5 });
                kit.gap(@src(), 6, 1);
                @import("studio.zig").infoTip("Se calculan con el audio (inicio de cada bloque) y se añaden al final al copiar la descripción. YouTube los convierte en capítulos del video.", 12);
            }
            kit.gap(@src(), 1, 6);
            const counts = studio.counts(s, kit.frameAlloc());
            if (chapters) |c| {
                dvui.labelNoFmt(@src(), c, .{}, .{ .font = chapters_font, .color_text = T.text_primary, .padding = .{}, .margin = .{} });
            } else {
                kit.paragraph(@src(), if (counts.voice_ready < counts.voice_total) "Aparecerán cuando todo el audio esté generado." else "YouTube necesita al menos 3 capítulos de 10 s o más.", 13, .regular, T.text_muted, .{});
            }
        }
        kit.gap(@src(), 1, 12);
        counter(text.charCount(fullDescription(s, chapters)), 5000);
    }
}

fn saveField(p: *model.Project, target: *[]const u8, value: []const u8) void {
    if (std.mem.eql(u8, target.*, value)) return;
    target.* = app.state.alloc().dupe(u8, value) catch return;
    p.updatedAt = model.now();
    app.state.changed();
}
fn heading(src: std.builtin.SourceLocation, title: []const u8, icon: []const u8, color: dvui.Color) void {
    var row = kit.hstack(src, .{});
    defer row.deinit();
    kit.iconTile(@src(), icon, color, 24, .{});
    kit.gap(@src(), 8, 1);
    kit.text(@src(), title, 16, .bold, T.text_primary, .{ .gravity_y = 0.5 });
}
fn counter(count: usize, limit: usize) void {
    kit.text(@src(), kit.fmt("{d} / {d}", .{ count, limit }), 12, .regular, if (count > limit) T.danger else T.text_muted, .{});
}
fn copyButton(src: std.builtin.SourceLocation, value: []const u8, id: []const u8, label: []const u8, kind: kit.ButtonKind, enabled: bool) void {
    const done = std.mem.eql(u8, copied, id);
    if (kit.button(src, kind, if (done) "Copiado" else label, .{ .icon = if (done) "check" else "copy", .enabled = enabled }, .{ .gravity_y = 0.5 })) {
        dvui.clipboardTextSet(value);
        copied = id;
        copied_at = std.time.milliTimestamp();
    }
}
fn chapterText(s: *model.Story) ?[]const u8 {
    const a = kit.frameAlloc();
    const counts = studio.counts(s, a);
    if (counts.voice_ready != counts.voice_total) return null;
    const layout = studio.layout(s, a);
    var starts: std.ArrayList(writer.Chapter) = .empty;
    for (layout.clips) |clip| {
        const title = if (clip.block_title.len > 0) clip.block_title else kit.fmt("Parte {d}", .{clip.block_index});
        var exists = false;
        for (starts.items) |c| if (std.mem.eql(u8, c.title, title)) {
            exists = true;
            break;
        };
        if (!exists) starts.append(a, .{ .title = title, .start = clip.start }) catch return null;
    }
    return writer.chapters(a, starts.items, layout.totalDuration()) catch null;
}
fn fullDescription(s: *model.Story, chapters: ?[]const u8) []const u8 {
    const clean = text.trim(s.metadataDescription);
    const ch = chapters orelse return clean;
    return if (clean.len == 0) ch else kit.fmt("{s}\n\n{s}", .{ clean, ch });
}

fn generate(s: *model.Story) void {
    if (running != null) return;
    clearError();
    prepare(s) catch |e| {
        error_message = jobs.dupe(@errorName(e));
    };
}
fn prepare(s: *model.Story) !void {
    const g = jobs.allocator();
    const arena = try g.create(std.heap.ArenaAllocator);
    arena.* = .init(g);
    errdefer {
        arena.deinit();
        g.destroy(arena);
    }
    const a = arena.allocator();
    const doc = s.doc();
    var blocks: std.ArrayList([]const u8) = .empty;
    for (doc.blocks) |b| try blocks.append(a, if (b.summary.len == 0) b.title else try std.fmt.allocPrint(a, "{s}: {s}", .{ b.title, b.summary }));
    const counts = studio.counts(s, a);
    const duration = studio.layout(s, a).totalDuration();
    const prompt = try writer.metadataPrompt(a, .{ .title = s.displayTitle(), .synopsis = doc.synopsis, .theme = s.theme, .genre = s.genre, .blocks = blocks.items, .minutes = if (counts.voice_ready == counts.voice_total and duration > 0) @max(1, @as(i64, @intFromFloat(@round(duration / 60)))) else try doc.estimatedMinutes(a), .has_effects = doc.counts().effects > 0 and studio.showsEffects() });
    const settings = try ai.Settings.current(a, &app.state.prefs);
    const id = try a.dupe(u8, s.id);
    const token = jobs.Token.create();
    errdefer token.release();
    const thread = std.Thread.spawn(.{ .stack_size = 8 << 20 }, worker, .{Job{ .arena = arena, .settings = settings, .prompt = prompt, .id = id, .token = token }}) catch |e| return e;
    running = token.retain();
    thread.detach();
}
const Job = struct {
    arena: *std.heap.ArenaAllocator,
    settings: ai.Settings,
    prompt: []const u8,
    id: []const u8,
    token: *jobs.Token,
    metadata: writer.Metadata = .{ .titles = &.{}, .description = "" },
    failure: ?[]const u8 = null,
    pub fn apply(j: *Job) void {
        if (running != j.token or j.token.isCancelled()) return;
        running.?.release();
        running = null;
        if (j.failure) |e| {
            clearError();
            error_message = jobs.dupe(e);
            return;
        }
        const s = app.state.library().findStory(j.id) orelse return;
        const a = app.state.alloc();
        const titles = a.alloc([]const u8, j.metadata.titles.len) catch return;
        for (j.metadata.titles, 0..) |t, i| titles[i] = a.dupe(u8, t) catch return;
        s.metadataTitles = titles;
        if (s.metadataTitle.len == 0) s.metadataTitle = titles[0];
        if (j.metadata.description.len > 0) s.metadataDescription = a.dupe(u8, j.metadata.description) catch return;
        if (app.state.library().projectOf(j.id)) |p| p.updatedAt = model.now();
        app.state.changed();
    }
    pub fn deinit(j: *Job) void {
        j.token.release();
        j.arena.deinit();
        jobs.allocator().destroy(j.arena);
    }
};
fn worker(input: Job) void {
    var job = input;
    const a = job.arena.allocator();
    work(&job, a) catch |e| {
        job.failure = if (ai.last_error_len > 0) ai.errorMessage() else @errorName(e);
    };
    // The provider error buffer belongs to this worker thread.
    if (job.failure) |e| job.failure = a.dupe(u8, e) catch "No se pudo generar la metadata.";
    jobs.post(Job, job);
}
fn work(job: *Job, a: std.mem.Allocator) !void {
    const response = try ai.complete(a, job.settings, try writer.metadataSystem(a), job.prompt);
    if (job.token.isCancelled()) return;
    job.metadata = try writer.parseMetadata(a, response.text);
    if (job.metadata.titles.len == 0) job.failure = "La IA no devolvió títulos con el formato esperado. Prueba otra vez.";
}
