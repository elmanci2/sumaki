//! Modelo de datos (port de Project.swift, Story.swift, SegmentTake.swift, LayerCue.swift).
//! Todo vive en `Library`, que se guarda entero como JSON. Las cadenas y listas se reservan en el
//! arena de la biblioteca; al guardar se compacta (se serializa y se vuelve a leer en un arena nuevo).
const std = @import("std");
const script = @import("script.zig");
const text = @import("text.zig");

const Allocator = std.mem.Allocator;

pub const WordTiming = struct {
    text: []const u8,
    start: f64,
    end: f64,
};

/// Una versión generada del audio de un segmento (o de un efecto de la capa).
pub const Take = struct {
    /// Nombre del archivo de audio (UUID en mayúsculas, como en la app Swift).
    takeID: []const u8,
    segmentId: []const u8,
    /// Texto con el que se generó (si cambia, la toma queda desactualizada).
    text: []const u8,
    createdAt: f64,
    duration: f64,
    /// Forma de onda normalizada 0…1, ~10 valores por segundo.
    peaks: []const f32 = &.{},
    modelId: []const u8 = "",
    voiceId: []const u8 = "",
    isActive: bool = true,
    wordTexts: []const []const u8 = &.{},
    wordStarts: []const f64 = &.{},
    wordEnds: []const f64 = &.{},
    /// Extensión del archivo ("mp3" o "wav").
    ext: []const u8 = "mp3",

    pub fn wordCount(t: Take) usize {
        return @min(t.wordTexts.len, @min(t.wordStarts.len, t.wordEnds.len));
    }

    pub fn word(t: Take, i: usize) WordTiming {
        return .{ .text = t.wordTexts[i], .start = t.wordStarts[i], .end = t.wordEnds[i] };
    }
};

/// Un efecto puntual de la capa de sonido, anclado a una palabra de la voz (o a una pausa).
pub const LayerCue = struct {
    id: []const u8,
    /// Segmento donde va: voz ("b3-s2") o pausa ("b3-p1").
    anchorId: []const u8,
    wordIndex: ?i64 = null,
    /// Segundos desde el inicio de esa palabra (puede ser negativo).
    offset: f64 = 0,
    duration: ?f64 = null,
    volume: f64 = 0.7,
    label: []const u8 = "",
    prompt: []const u8 = "",
    ambient: ?bool = null,

    pub const volume_min: f64 = 0.1;
    pub const volume_max: f64 = 1.0;

    pub fn isAmbient(c: LayerCue) bool {
        return c.ambient == true;
    }

    /// Como segmento de efecto (reutiliza tomas, estados y la línea de tiempo).
    pub fn segment(c: LayerCue, a: Allocator) !script.Segment {
        const t = if (c.isAmbient()) try std.fmt.allocPrint(a, "{s} ⟨loop⟩", .{c.prompt}) else c.prompt;
        return .{ .id = c.id, .index = 0, .text = t, .kind = .effect, .effectDuration = c.duration };
    }

    pub fn generationKey(c: LayerCue, a: Allocator) ![]const u8 {
        return (try c.segment(a)).generationKey(a);
    }

    pub fn newId(a: Allocator) ![]const u8 {
        var bytes: [4]u8 = undefined;
        std.crypto.random.bytes(&bytes);
        return std.fmt.allocPrint(a, "L-{x:0>8}", .{std.mem.readInt(u32, &bytes, .big)});
    }
};

pub const Story = struct {
    id: []const u8,
    theme: []const u8 = "",
    beginning: []const u8 = "",
    problem: []const u8 = "",
    resolution: []const u8 = "",
    genre: []const u8 = "",
    createdAt: f64 = 0,
    /// Respuesta en texto tal como la devolvió la IA.
    script: []const u8 = "",
    /// Guion procesado.
    document: ?script.Document = null,
    wasTruncated: bool = false,
    providerName: []const u8 = "",
    model: []const u8 = "",
    videoFileName: []const u8 = "",
    videoRenderedAt: ?f64 = null,
    metadataTitles: []const []const u8 = &.{},
    metadataTitle: []const u8 = "",
    metadataDescription: []const u8 = "",
    soundLayer: []LayerCue = &.{},
    soundBible: []const u8 = "",
    /// Idioma de esta versión. Vacío = el guion original (español latinoamericano).
    language: []const u8 = "",
    /// Bloques que faltan por dirigir (dirección de sonido en pausa).
    layerQueue: []const i64 = &.{},
    /// Adaptación a otro idioma por partes (cabecera + bloques).
    translationParts: []const []const u8 = &.{},
    translationDone: bool = true,
    takes: []Take = &.{},

    pub fn isTranslation(s: Story) bool {
        return s.language.len > 0;
    }

    pub fn doc(s: *const Story) script.Document {
        return s.document orelse .{};
    }

    pub fn displayTitle(s: *const Story) []const u8 {
        const d = s.doc();
        return if (d.title.len == 0) s.theme else d.title;
    }

    /// La toma que suena: la última activa o, si no hay, la última.
    pub fn activeTake(s: *const Story, segment_id: []const u8) ?*Take {
        var last_active: ?*Take = null;
        var last: ?*Take = null;
        for (s.takes) |*t| {
            if (!std.mem.eql(u8, t.segmentId, segment_id)) continue;
            if (last == null or t.createdAt >= last.?.createdAt) last = t;
            if (t.isActive and (last_active == null or t.createdAt >= last_active.?.createdAt)) last_active = t;
        }
        return last_active orelse last;
    }

    pub fn takesFor(s: *const Story, a: Allocator, segment_id: []const u8) ![]*Take {
        var list: std.ArrayList(*Take) = .empty;
        for (s.takes) |*t| if (std.mem.eql(u8, t.segmentId, segment_id)) try list.append(a, t);
        std.mem.sort(*Take, list.items, {}, struct {
            fn lt(_: void, x: *Take, y: *Take) bool {
                return x.createdAt < y.createdAt;
            }
        }.lt);
        return list.toOwnedSlice(a);
    }

    pub fn findCue(s: *const Story, id: []const u8) ?*LayerCue {
        for (s.soundLayer) |*c| if (std.mem.eql(u8, c.id, id)) return c;
        return null;
    }
};

pub const Progress = struct {
    voiceReady: usize = 0,
    voiceTotal: usize = 0,
    layerReady: usize = 0,
    layerTotal: usize = 0,
    hasVideo: bool = false,
    hasMetadata: bool = false,

    pub fn voiceDone(p: Progress) bool {
        return p.voiceTotal > 0 and p.voiceReady == p.voiceTotal;
    }
    pub fn soundDone(p: Progress) bool {
        return p.layerTotal > 0 and p.layerReady == p.layerTotal;
    }
};

pub const Project = struct {
    id: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    createdAt: f64 = 0,
    updatedAt: f64 = 0,
    videoImageName: []const u8 = "",
    stories: []Story = &.{},

    /// Hasta dos iniciales: "Bosque Nocturno" → "BN".
    pub fn initials(p: Project, buf: []u8) []const u8 {
        var n: usize = 0;
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, p.name, " \t\n");
        while (it.next()) |w| {
            if (count == 2) break;
            const r = text.firstCp(w) orelse continue;
            const upper: []const u8 = if (r.len == 1) &[_]u8{std.ascii.toUpper(w[0])} else w[0..r.len];
            if (n + upper.len > buf.len) break;
            @memcpy(buf[n .. n + upper.len], upper);
            n += upper.len;
            count += 1;
        }
        if (n == 0) {
            buf[0] = '?';
            return buf[0..1];
        }
        return upperUtf8(buf[0..n]);
    }

    fn upperUtf8(s: []u8) []const u8 {
        // Mayúsculas de las tildes más comunes (á → Á) en el sitio: mismo tamaño en UTF-8.
        var i: usize = 0;
        while (i + 1 < s.len) : (i += 1) {
            if (s[i] == 0xC3 and s[i + 1] >= 0xA0 and s[i + 1] <= 0xBE and s[i + 1] != 0xB7) s[i + 1] -= 0x20;
        }
        return s;
    }

    /// Índice estable de color derivado del nombre (como `Project.color`).
    pub fn colorIndex(p: Project) usize {
        var sum: usize = 0;
        var i: usize = 0;
        while (text.firstCp(p.name[i..])) |r| : (i += r.len) sum +%= r.cp;
        return sum % 8;
    }

    /// El guion original más reciente.
    pub fn mainStory(p: *const Project) ?*Story {
        var best: ?*Story = null;
        for (p.stories) |*s| {
            if (s.isTranslation()) continue;
            if (best == null or s.createdAt > best.?.createdAt) best = s;
        }
        return best;
    }

    pub fn versionCount(p: Project) usize {
        var n: usize = 0;
        for (p.stories) |s| if (s.isTranslation()) {
            n += 1;
        };
        return n;
    }
};

pub const Library = struct {
    version: i64 = 1,
    projects: []Project = &.{},

    pub fn findProject(l: *const Library, id: []const u8) ?*Project {
        for (l.projects) |*p| if (std.mem.eql(u8, p.id, id)) return p;
        return null;
    }

    pub fn findStory(l: *const Library, id: []const u8) ?*Story {
        for (l.projects) |*p| for (p.stories) |*s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        };
        return null;
    }

    pub fn projectOf(l: *const Library, story_id: []const u8) ?*Project {
        for (l.projects) |*p| for (p.stories) |s| {
            if (std.mem.eql(u8, s.id, story_id)) return p;
        };
        return null;
    }
};

// MARK: - Utilidades

pub fn now() f64 {
    return @as(f64, @floatFromInt(std.time.milliTimestamp())) / 1000.0;
}

pub fn newUUID(a: Allocator) ![]const u8 {
    var b: [16]u8 = undefined;
    std.crypto.random.bytes(&b);
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    const hex = std.fmt.bytesToHex(b, .upper);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

/// Devuelve una copia del slice con `item` añadido al final.
pub fn appended(comptime T: type, a: Allocator, items: []const T, item: T) ![]T {
    const out = try a.alloc(T, items.len + 1);
    @memcpy(out[0..items.len], items);
    out[items.len] = item;
    return out;
}

/// Copia sin el elemento `index`.
pub fn removedAt(comptime T: type, a: Allocator, items: []const T, index: usize) ![]T {
    const out = try a.alloc(T, items.len - 1);
    @memcpy(out[0..index], items[0..index]);
    @memcpy(out[index..], items[index + 1 ..]);
    return out;
}

/// Avance de cada paso de un guion.
pub fn progress(a: Allocator, s: *const Story, video_exists: bool) !Progress {
    var p: Progress = .{};
    const d = s.doc();
    for (d.blocks) |b| for (b.segments) |seg| {
        if (seg.kind != .narration) continue;
        p.voiceTotal += 1;
        if (s.activeTake(seg.id)) |t| {
            if (std.mem.eql(u8, t.text, try seg.generationKey(a))) p.voiceReady += 1;
        }
    };
    for (s.soundLayer) |c| {
        p.layerTotal += 1;
        if (s.activeTake(c.id)) |t| {
            if (std.mem.eql(u8, t.text, try c.generationKey(a))) p.layerReady += 1;
        }
    }
    p.hasVideo = video_exists;
    p.hasMetadata = s.metadataTitle.len > 0;
    return p;
}

/// Agrupa caracteres alineados en palabras y quita las etiquetas `[whispers]`.
pub fn wordsFromCharacters(a: Allocator, chars: []const []const u8, starts: []const f64, ends: []const f64) ![]WordTiming {
    const count = @min(chars.len, @min(starts.len, ends.len));
    var words: std.ArrayList(WordTiming) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var start: f64 = 0;
    var end: f64 = 0;
    var depth: usize = 0;
    const Flush = struct {
        fn run(al: Allocator, w: *std.ArrayList(WordTiming), cur: *std.ArrayList(u8), s: f64, e: f64) !void {
            const clean = text.trimSet(cur.items, &.{ ' ', '\t', '.', ',', ';', ':', '!', '?', '¡', '¿', '"', '\'', '-', 0x2026, 0x2014, 0x2013, '(', ')', 0xAB, 0xBB, 0x201C, 0x201D });
            if (clean.len > 0) try w.append(al, .{ .text = try al.dupe(u8, cur.items), .start = s, .end = e });
            cur.clearRetainingCapacity();
        }
    };
    for (0..count) |i| {
        const c = chars[i];
        if (std.mem.eql(u8, c, "[")) {
            try Flush.run(a, &words, &current, start, end);
            depth += 1;
            continue;
        }
        if (std.mem.eql(u8, c, "]")) {
            depth -|= 1;
            continue;
        }
        if (depth > 0) continue;
        if (text.trim(c).len == 0) {
            try Flush.run(a, &words, &current, start, end);
            continue;
        }
        if (current.items.len == 0) start = starts[i];
        try current.appendSlice(a, c);
        end = ends[i];
    }
    try Flush.run(a, &words, &current, start, end);
    return words.toOwnedSlice(a);
}

/// Palabras del texto (sin etiquetas), como las cuenta `wordsFromCharacters`.
pub fn plainWords(a: Allocator, s: []const u8) ![][]const u8 {
    var chars: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (text.firstCp(s[i..])) |r| : (i += r.len) try chars.append(a, s[i .. i + r.len]);
    const zeros = try a.alloc(f64, chars.items.len);
    @memset(zeros, 0);
    const w = try wordsFromCharacters(a, chars.items, zeros, zeros);
    const out = try a.alloc([]const u8, w.len);
    for (w, 0..) |x, j| out[j] = x.text;
    return out;
}

/// Reparto aproximado por longitud cuando no hay alineación real.
pub fn estimatedWords(a: Allocator, s: []const u8, duration: f64) ![]WordTiming {
    const plain = try plainWords(a, s);
    var total: f64 = 0;
    for (plain) |w| total += @floatFromInt(text.charCount(w) + 1);
    total = @max(total, 1);
    var t: f64 = 0;
    const out = try a.alloc(WordTiming, plain.len);
    for (plain, 0..) |w, i| {
        const len = duration * @as(f64, @floatFromInt(text.charCount(w) + 1)) / total;
        out[i] = .{ .text = w, .start = t, .end = t + len * 0.9 };
        t += len;
    }
    return out;
}

test "palabras desde caracteres" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try plainWords(a, "[whispers] Hola, amor… ¿cómo estás?");
    try std.testing.expectEqual(@as(usize, 4), w.len);
    try std.testing.expectEqualStrings("Hola,", w[0]);
    var buf: [16]u8 = undefined;
    const p: Project = .{ .id = "x", .name = "ángel nocturno" };
    try std.testing.expectEqualStrings("ÁN", p.initials(&buf));
}
