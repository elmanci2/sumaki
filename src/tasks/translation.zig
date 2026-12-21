//! Adaptación de un guion a otro idioma, parte a parte (cabecera + un bloque cada vez), en otro hilo.
//! Cada parte se guarda en `translationParts` al llegar: se puede pausar, cerrar la app y reanudar.
const std = @import("std");
const jobs = @import("../jobs.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const ai = @import("../services/ai.zig");
const writer = @import("../services/writer.zig");

const Language = writer.Language;

/// Adaptación en marcha (solo una a la vez).
pub const Running = struct {
    project_id: []u8,
    story_id: []u8,
    language: Language,
    done: usize,
    total: usize,
    token: *jobs.Token,
};

pub var running: ?Running = null;
/// "Adaptación al inglés en pausa por un error: …"
pub var error_message: ?[]u8 = null;

pub fn isRunning() bool {
    return running != null;
}

pub fn clearError() void {
    if (error_message) |e| jobs.allocator().free(e);
    error_message = null;
}

/// Crea la versión en ese idioma (o la rehace desde cero) y empieza a adaptarla.
pub fn start(project: *model.Project, lang: Language) void {
    if (running != null) return;
    const s = &app.state;
    const original = project.mainStory() orelse return;
    const a = s.alloc();
    // Quita la versión anterior en ese idioma.
    var i: usize = 0;
    while (i < project.stories.len) {
        if (std.mem.eql(u8, project.stories[i].language, lang.code())) {
            var arena = std.heap.ArenaAllocator.init(s.gpa);
            app.deleteStoryFiles(arena.allocator(), &project.stories[i]);
            arena.deinit();
            project.stories = model.removedAt(model.Story, a, project.stories, i) catch return;
        } else i += 1;
    }
    const orig = project.mainStory() orelse return;
    _ = original;
    const version: model.Story = .{
        .id = model.newUUID(a) catch return,
        .theme = orig.theme,
        .beginning = orig.beginning,
        .problem = orig.problem,
        .resolution = orig.resolution,
        .genre = orig.genre,
        .createdAt = model.now(),
        .language = lang.code(),
        .translationDone = false,
    };
    project.stories = model.appended(model.Story, a, project.stories, version) catch return;
    project.updatedAt = model.now();
    s.setLanguage(lang.code());
    s.setStep(.script);
    s.changed();
    run(project, &project.stories[project.stories.len - 1], lang);
}

/// Sigue adaptando una versión en pausa desde la última parte guardada.
pub fn resumeVersion(project: *model.Project, version: *model.Story) void {
    if (running != null) return;
    const lang = Language.fromCode(version.language) orelse return;
    run(project, version, lang);
}

/// Pausa: deja de esperar ya. Lo adaptado está guardado; al reanudar sigue desde ahí.
pub fn pause() void {
    const r = running orelse return;
    r.token.cancel();
    finish();
}

fn finish() void {
    const r = running orelse return;
    const g = jobs.allocator();
    g.free(r.project_id);
    g.free(r.story_id);
    r.token.release();
    running = null;
}

fn run(project: *model.Project, version: *model.Story, lang: Language) void {
    const s = &app.state;
    const original = project.mainStory() orelse return;
    const g = jobs.allocator();
    clearError();

    // Todo lo que usa el hilo, copiado en su propia memoria.
    const arena = g.create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(g);
    const a = arena.allocator();
    const doc = original.doc().clone(a) catch return;
    const settings = ai.Settings.current(a, &s.prefs) catch return;
    var existing: std.ArrayList([]const u8) = .empty;
    for (version.translationParts) |p| existing.append(a, a.dupe(u8, p) catch return) catch return;

    const token = jobs.Token.create();
    running = .{
        .project_id = jobs.dupe(project.id),
        .story_id = jobs.dupe(version.id),
        .language = lang,
        .done = version.translationParts.len,
        .total = doc.blocks.len + 1,
        .token = token,
    };
    jobs.spawn(worker, .{ Job{
        .arena = arena,
        .doc = doc,
        .settings = settings,
        .lang = lang,
        .parts = existing,
        .token = token.retain(),
        .story_id = a.dupe(u8, version.id) catch "",
    } });
}

const Job = struct {
    arena: *std.heap.ArenaAllocator,
    doc: script.Document,
    settings: ai.Settings,
    lang: Language,
    parts: std.ArrayList([]const u8),
    token: *jobs.Token,
    story_id: []const u8,
};

fn worker(job_in: Job) void {
    var job = job_in;
    const a = job.arena.allocator();
    defer {
        job.token.release();
        job.arena.deinit();
        jobs.allocator().destroy(job.arena);
    }
    work(&job, a) catch |e| {
        if (job.token.isCancelled()) return;
        const msg = if (ai.last_error_len > 0) ai.errorMessage() else @errorName(e);
        jobs.post(Failed, .{ .token = job.token.retain(), .message = jobs.dupe(std.fmt.allocPrint(a, "Adaptación al {s} en pausa por un error: {s}", .{ job.lang.lower(a) catch "", msg }) catch "error") });
    };
}

fn work(job: *Job, a: std.mem.Allocator) !void {
    if (job.parts.items.len == 0) {
        const prompt = try writer.translatorHeaderPrompt(a, job.lang, job.doc);
        const r = try ai.complete(a, job.settings, writer.translator_header_system, prompt);
        if (job.token.isCancelled()) return;
        const t = std.mem.trim(u8, r.text, " \t\r\n");
        try job.parts.append(a, t);
        jobs.post(Part, .{ .token = job.token.retain(), .story_id = jobs.dupe(job.story_id), .text = jobs.dupe(t), .truncated = r.truncated });
    }
    const system = try writer.translatorSystem(a, job.lang);
    const skip = job.parts.items.len - 1;
    for (job.doc.blocks, 0..) |b, i| {
        if (i < skip) continue;
        if (job.token.isCancelled()) return;
        const previous: ?[]const u8 = if (job.parts.items.len > 1) job.parts.items[job.parts.items.len - 1] else null;
        const prompt = try writer.translatorBlockPrompt(a, job.lang, job.doc, b, previous);
        const r = try ai.complete(a, job.settings, system, prompt);
        if (job.token.isCancelled()) return;
        const t = try writer.fixTranslatedBlock(a, r.text, b);
        try job.parts.append(a, t);
        jobs.post(Part, .{ .token = job.token.retain(), .story_id = jobs.dupe(job.story_id), .text = jobs.dupe(t), .truncated = r.truncated });
    }
    jobs.post(Done, .{ .token = job.token.retain(), .story_id = jobs.dupe(job.story_id), .provider = jobs.dupe(job.settings.provider.title()), .model = jobs.dupe(job.settings.model) });
}

fn current(token: *jobs.Token) bool {
    const r = running orelse return false;
    return r.token == token and !token.isCancelled();
}

/// Llega una parte adaptada: se guarda ya.
const Part = struct {
    token: *jobs.Token,
    story_id: []u8,
    text: []u8,
    truncated: bool,

    pub fn apply(p: *Part) void {
        if (!current(p.token)) return;
        const s = &app.state;
        const story = s.library().findStory(p.story_id) orelse return;
        const a = s.alloc();
        story.translationParts = model.appended([]const u8, a, story.translationParts, a.dupe(u8, p.text) catch return) catch return;
        if (p.truncated) story.wasTruncated = true;
        if (running) |*r| r.done = story.translationParts.len;
        s.changed();
    }

    pub fn deinit(p: *Part) void {
        const g = jobs.allocator();
        p.token.release();
        g.free(p.story_id);
        g.free(p.text);
    }
};

/// Todas las partes listas: se une y se procesa el guion adaptado.
const Done = struct {
    token: *jobs.Token,
    story_id: []u8,
    provider: []u8,
    model: []u8,

    pub fn apply(d: *Done) void {
        if (!current(d.token)) return;
        defer finish();
        const s = &app.state;
        const story = s.library().findStory(d.story_id) orelse return;
        const a = s.alloc();
        const text = writer.assembleTranslation(a, story.translationParts) catch return;
        const parsed = script.Parser.parse(a, text, writer.segmentSize(&s.prefs)) catch return;
        story.script = text;
        story.document = parsed;
        story.wasTruncated = story.wasTruncated or !parsed.isComplete;
        story.providerName = a.dupe(u8, d.provider) catch "";
        story.model = a.dupe(u8, d.model) catch "";
        story.translationParts = &.{};
        story.translationDone = true;
        if (s.library().projectOf(d.story_id)) |p| p.updatedAt = model.now();
        s.changed();
    }

    pub fn deinit(d: *Done) void {
        const g = jobs.allocator();
        d.token.release();
        g.free(d.story_id);
        g.free(d.provider);
        g.free(d.model);
    }
};

const Failed = struct {
    token: *jobs.Token,
    message: []u8,

    pub fn apply(f: *Failed) void {
        if (!current(f.token)) return;
        finish();
        clearError();
        error_message = jobs.dupe(f.message);
    }

    pub fn deinit(f: *Failed) void {
        f.token.release();
        jobs.allocator().free(f.message);
    }
};
