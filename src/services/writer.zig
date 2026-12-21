//! Escritura con IA: guion (ScriptGenerator + PromptLibrary), adaptación a otros idiomas
//! (ScriptTranslator) y textos de YouTube (MetadataGenerator).
const std = @import("std");
const ai = @import("ai.zig");
const P = @import("prompts_gen.zig");
const script = @import("../core/script.zig");
const text = @import("../core/text.zig");
const store = @import("../core/store.zig");

const Allocator = std.mem.Allocator;

// MARK: - Guion

pub const prompt_storage_key = "prompt.system";
pub const default_system_prompt = P.PromptLibrary_defaultSystemPrompt;

pub const variable_help = [_][2][]const u8{
    .{ "{{minutos}}", "Duración objetivo en minutos" },
    .{ "{{palabras}}", "Palabras totales aproximadas" },
    .{ "{{bloques}}", "Número de bloques" },
    .{ "{{palabras_por_bloque}}", "Palabras por bloque" },
};

pub const Brief = struct {
    theme: []const u8 = "",
    beginning: []const u8 = "",
    problem: []const u8 = "",
    resolution: []const u8 = "",
    genre: []const u8 = "",
};

pub const Options = struct {
    whisper: bool = true,
    audio_tags: bool = true,
    effects: bool = false,

    pub fn current(prefs: *store.Prefs) Options {
        return .{
            .whisper = prefs.boolean("narration.whisper", true),
            .audio_tags = prefs.boolean("narration.audioTags", true),
            .effects = prefs.boolean("effects.scriptMarkers", false),
        };
    }
};

pub fn segmentSize(prefs: *store.Prefs) i64 {
    return prefs.int("narration.segmentSize", 1000);
}

pub fn plan(prefs: *store.Prefs) script.Plan {
    return .{ .minutes = prefs.int("script.minutes", script.Plan.default_minutes) };
}

/// Prompt guardado en Ajustes o, si está vacío, el predeterminado.
pub fn currentTemplate(prefs: *store.Prefs) []const u8 {
    const saved = prefs.str(prompt_storage_key, "");
    return if (std.mem.trim(u8, saved, " \t\r\n").len == 0) default_system_prompt else saved;
}

fn planVars(a: Allocator, p: script.Plan) ![4][2][]const u8 {
    return .{
        .{ "minutos", try std.fmt.allocPrint(a, "{d}", .{p.minutes}) },
        .{ "palabras", try std.fmt.allocPrint(a, "{d}", .{p.totalWords()}) },
        .{ "bloques", try std.fmt.allocPrint(a, "{d}", .{p.blockCount()}) },
        .{ "palabras_por_bloque", try std.fmt.allocPrint(a, "{d}", .{script.Plan.words_per_block}) },
    };
}

pub fn systemPrompt(a: Allocator, template: []const u8, p: script.Plan, o: Options) ![]const u8 {
    const vars = try planVars(a, p);
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, try ai.render(a, template, &vars));
    var extra: std.ArrayList([]const u8) = .empty;
    if (o.whisper) try extra.append(a, "- La voz habla casi todo el tiempo en susurros: usa [whispers], [softly] o una dirección como [Warm, intimate narration] al inicio de los párrafos.");
    if (!o.audio_tags) try extra.append(a, "- IMPORTANTE: NO uses etiquetas de audio entre corchetes. Expresa la emoción solo con las palabras y la puntuación.");
    if (extra.items.len > 0) try parts.append(a, try std.fmt.allocPrint(a, "# Preferencias de narración\n{s}", .{try std.mem.join(a, "\n", extra.items)}));
    try parts.append(a, P.ScriptGenerator_latinAmericanRule);
    if (o.effects) try parts.append(a, P.PromptLibrary_effectsGuide);
    var format = try ai.render(a, P.PromptLibrary_outputFormat, &vars);
    if (o.effects) {
        format = try std.mem.replaceOwned(u8, a, format, "\n- Termina siempre con @FIN.", try std.fmt.allocPrint(a, "\n{s}\n- Termina siempre con @FIN.", .{P.PromptLibrary_effectsFormatRule}));
    } else {
        format = try std.fmt.allocPrint(a, "{s}\n- No escribas efectos de sonido (@SONIDO): solo voz y pausas.", .{format});
    }
    try parts.append(a, format);
    return std.mem.join(a, "\n\n", parts.items);
}

pub fn userPrompt(a: Allocator, b: Brief) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, try std.fmt.allocPrint(a, "Tema principal: {s}", .{b.theme}));
    try lines.append(a, try std.fmt.allocPrint(a, "Temática del roleplay: {s}", .{b.genre}));
    if (b.beginning.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Comienzo: {s}", .{b.beginning}));
    if (b.problem.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Problema: {s}", .{b.problem}));
    if (b.resolution.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Resolución: {s}", .{b.resolution}));
    try lines.append(a, "\nEscribe el guion completo siguiendo el formato de salida.");
    return std.mem.join(a, "\n", lines.items);
}

// MARK: - Idiomas

pub const Language = enum {
    english,
    portuguese,
    french,
    german,
    italian,
    japanese,
    korean,
    chinese,
    russian,
    spanish_spain,

    pub const all = [_]Language{ .english, .portuguese, .french, .german, .italian, .japanese, .korean, .chinese, .russian, .spanish_spain };

    pub fn code(l: Language) []const u8 {
        return switch (l) {
            .english => "en",
            .portuguese => "pt-BR",
            .french => "fr",
            .german => "de",
            .italian => "it",
            .japanese => "ja",
            .korean => "ko",
            .chinese => "zh",
            .russian => "ru",
            .spanish_spain => "es-ES",
        };
    }

    pub fn title(l: Language) []const u8 {
        return switch (l) {
            .english => "Inglés",
            .portuguese => "Portugués (Brasil)",
            .french => "Francés",
            .german => "Alemán",
            .italian => "Italiano",
            .japanese => "Japonés",
            .korean => "Coreano",
            .chinese => "Chino (mandarín)",
            .russian => "Ruso",
            .spanish_spain => "Español (España)",
        };
    }

    /// Título en minúsculas ("inglés", "español (españa)").
    pub fn lower(l: Language, a: Allocator) ![]const u8 {
        const t = try a.dupe(u8, l.title());
        var i: usize = 0;
        while (i < t.len) : (i += 1) {
            if (t[i] < 0x80) t[i] = std.ascii.toLower(t[i]) else if (t[i] == 0xC3 and i + 1 < t.len and t[i + 1] >= 0x80 and t[i + 1] <= 0x9E) {
                t[i + 1] += 0x20;
                i += 1;
            }
        }
        return t;
    }

    pub fn guidance(l: Language) []const u8 {
        return switch (l) {
            .english => "Inglés natural y contemporáneo (estadounidense neutro). Apelativos propios del ASMR en inglés (sweetheart, love, darling…), contracciones naturales.",
            .portuguese => "Portugués de Brasil natural y cercano (você). Apelativos naturales (meu bem, querido/querida, amor…).",
            .french => "Francés natural y actual (tu o vous según la relación del original). Apelativos naturales (mon cœur, chéri·e…).",
            .german => "Alemán natural y actual (du o Sie según la relación del original). Apelativos naturales (Schatz, Liebling…).",
            .italian => "Italiano natural y actual (tu o Lei según la relación). Apelativos naturales (tesoro, amore…).",
            .japanese => "Japonés natural de ASMR roleplay: registro y keigo según el personaje (p. ej. una maid usa 丁寧語 y ご主人様), muletillas y onomatopeyas propias, nada de traducción literal.",
            .korean => "Coreano natural: nivel de cortesía según la relación del original (존댓말/반말), apelativos propios (자기야, 주인님…).",
            .chinese => "Chino mandarín (caracteres simplificados) natural y cercano, apelativos propios (宝贝, 主人…).",
            .russian => "Ruso natural y actual (ты o вы según la relación), apelativos naturales (милый/милая, солнышко…).",
            .spanish_spain => "Español de España natural (vosotros, expresiones peninsulares).",
        };
    }

    pub fn fromCode(c: []const u8) ?Language {
        for (all) |l| if (std.mem.eql(u8, l.code(), c)) return l;
        return null;
    }
};

pub fn translatorSystem(a: Allocator, l: Language) ![]const u8 {
    return ai.render(a, P.ScriptTranslator_systemPrompt, &.{
        .{ "language.title.lowercased()", try l.lower(a) },
        .{ "language.guidance", l.guidance() },
    });
}

pub const translator_header_system = P.ScriptTranslator_headerSystem;

pub fn translatorHeaderPrompt(a: Allocator, l: Language, d: script.Document) ![]const u8 {
    return std.fmt.allocPrint(a, "Idioma: {s}\n\n@TITULO: {s}\n@SINOPSIS: {s}", .{ l.title(), d.title, d.synopsis });
}

/// Prompt de un bloque; `previous` = la última parte ya adaptada (null si es el primer bloque).
pub fn translatorBlockPrompt(a: Allocator, l: Language, d: script.Document, b: script.Block, previous: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Guion: {s}\nHistoria: {s}\nIdioma de destino: {s}\n\n", .{ d.title, d.synopsis, l.title() });
    if (previous) |prev| {
        try out.print(a, "BLOQUE ANTERIOR YA ADAPTADO (solo referencia, no lo repitas):\n{s}\n\n", .{suffixChars(prev, 2500)});
    }
    try out.print(a, "BLOQUE A ADAPTAR:\n@BLOQUE {d}: {s}\n@RESUMEN: {s}\n{s}", .{ b.index, b.title, b.summary, b.text });
    return out.toOwnedSlice(a);
}

/// Si la IA omite la cabecera del bloque, se añade.
pub fn fixTranslatedBlock(a: Allocator, raw: []const u8, b: script.Block) ![]const u8 {
    const t = text.trim(raw);
    if (text.startsWithIgnoreCase(t, "@BLOQUE")) return t;
    return std.fmt.allocPrint(a, "@BLOQUE {d}: {s}\n@RESUMEN: {s}\n{s}", .{ b.index, b.title, b.summary, t });
}

pub fn assembleTranslation(a: Allocator, parts: []const []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}\n\n@FIN\n", .{try std.mem.join(a, "\n\n", parts)});
}

/// Los últimos `n` caracteres (code points).
pub fn suffixChars(s: []const u8, n: usize) []const u8 {
    const count = text.charCount(s);
    if (count <= n) return s;
    var skip = count - n;
    var i: usize = 0;
    while (skip > 0) : (skip -= 1) {
        const r = text.firstCp(s[i..]) orelse break;
        i += r.len;
    }
    return s[i..];
}

// MARK: - Metadata de YouTube

pub const required_phrase = "ASMR Roleplay";
pub const max_title_length = 100;
pub const max_description_length = 5000;
pub const title_count = 8;

pub fn metadataSystem(a: Allocator) ![]const u8 {
    return ai.render(a, P.MetadataGenerator_systemPrompt, &.{
        .{ "titleCount", "8" },
        .{ "requiredPhrase", required_phrase },
        .{ "maxTitleLength", "100" },
    });
}

pub const MetadataBrief = struct {
    title: []const u8,
    synopsis: []const u8,
    theme: []const u8,
    genre: []const u8,
    blocks: []const []const u8,
    minutes: i64,
    has_effects: bool,
};

pub fn metadataPrompt(a: Allocator, b: MetadataBrief) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Título del guion: {s}\nTema: {s}\nTemática: {s}\nDuración aproximada: {d} minutos", .{ b.title, b.theme, b.genre, b.minutes });
    if (b.synopsis.len > 0) try out.print(a, "\nSinopsis: {s}", .{b.synopsis});
    if (b.has_effects) try out.appendSlice(a, "\nEl audio incluye efectos de sonido.");
    if (b.blocks.len > 0) {
        try out.appendSlice(a, "\nPartes de la historia:");
        for (b.blocks) |x| try out.print(a, "\n- {s}", .{x});
    }
    try out.appendSlice(a, "\n\nEscribe los títulos y la descripción siguiendo el formato de salida.");
    return out.toOwnedSlice(a);
}

pub const Metadata = struct { titles: []const []const u8, description: []const u8 };

pub fn parseMetadata(a: Allocator, raw: []const u8) !Metadata {
    var titles: std.ArrayList([]const u8) = .empty;
    var desc: std.ArrayList([]const u8) = .empty;
    var in_desc = false;
    for (try text.lines(a, raw)) |raw_line| {
        const line = text.trimSpaces(raw_line);
        const marker = try text.foldUpper(a, text.trimSet(line, &.{ '#', '*', '_', ' ' }));
        if (std.mem.startsWith(u8, marker, "@TITULO")) {
            in_desc = false;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (try fixTitle(a, line[colon + 1 ..])) |t| try titles.append(a, t);
        } else if (std.mem.startsWith(u8, marker, "@DESCRIPCION")) {
            in_desc = true;
            if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                const v = text.trimSpaces(line[colon + 1 ..]);
                if (v.len > 0) try desc.append(a, v);
            }
        } else if (std.mem.startsWith(u8, marker, "@FIN")) {
            break;
        } else if (in_desc) {
            try desc.append(a, try text.replace(a, raw_line, "**", ""));
        }
    }
    var unique: std.ArrayList([]const u8) = .empty;
    outer: for (titles.items) |t| {
        for (unique.items) |u| if (std.ascii.eqlIgnoreCase(u, t)) continue :outer;
        try unique.append(a, t);
    }
    const body = text.trim(try std.mem.join(a, "\n", desc.items));
    return .{ .titles = try unique.toOwnedSlice(a), .description = prefixChars(body, max_description_length) };
}

pub fn prefixChars(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    var c: usize = 0;
    while (c < n) : (c += 1) {
        const r = text.firstCp(s[i..]) orelse break;
        i += r.len;
    }
    return s[0..i];
}

pub fn titleLength(t: []const u8) usize {
    return text.charCount(t);
}

pub fn containsRequired(t: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(t, required_phrase) != null;
}

/// Limpia el título y garantiza "ASMR Roleplay" y el máximo de 100 caracteres.
pub fn fixTitle(a: Allocator, raw: []const u8) !?[]const u8 {
    var t = text.trimSet(raw, &.{ '*', '_', ' ', '\t' });
    // Numeración: "1. ", "2) ", "- ", "• ".
    {
        var i: usize = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i > 0 and i < t.len and (t[i] == '.' or t[i] == ')') and i + 1 < t.len and t[i + 1] == ' ') {
            t = text.trimSpaces(t[i + 1 ..]);
        } else if (std.mem.startsWith(u8, t, "- ")) {
            t = text.trimSpaces(t[2..]);
        } else if (std.mem.startsWith(u8, t, "• ")) {
            t = text.trimSpaces(t["• ".len..]);
        }
    }
    t = text.trimSet(t, &.{ '"', 0x201C, 0x201D, 0xAB, 0xBB, '\'', '*', ' ', '\t' });
    if (t.len == 0) return null;
    var title: []const u8 = undefined;
    if (std.ascii.indexOfIgnoreCase(t, required_phrase)) |idx| {
        title = try std.mem.concat(a, u8, &.{ t[0..idx], required_phrase, t[idx + required_phrase.len ..] });
    } else {
        title = try std.fmt.allocPrint(a, "{s} | {s}", .{ required_phrase, t });
    }
    if (titleLength(title) <= max_title_length) return title;
    var rest = try text.replace(a, title, required_phrase, "");
    rest = @constCast(text.trimSet(rest, &.{ ' ', '|', '-', 0x2014, 0x2013, ':', 0xB7, '\t' }));
    rest = try text.replace(a, rest, "  ", " ");
    const prefix = required_phrase ++ " | ";
    const budget = max_title_length - titleLength(prefix);
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    while (it.next()) |w| {
        try words.append(a, w);
        if (titleLength(try std.mem.join(a, " ", words.items)) > budget) {
            _ = words.pop();
            break;
        }
    }
    const trimmed = text.trimSet(try std.mem.join(a, " ", words.items), &.{ ',', ';', ':', '-', 0x2014, 0x2013, '|', ' ' });
    if (trimmed.len == 0) return required_phrase;
    return try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, trimmed });
}

pub const Chapter = struct { title: []const u8, start: f64 };

/// Capítulos de YouTube (el primero en 00:00, al menos 3, cada uno de 10 s o más).
pub fn chapters(a: Allocator, starts: []const Chapter, total: f64) !?[]const u8 {
    var list: std.ArrayList(Chapter) = .empty;
    for (starts, 0..) |c, i| {
        const start = if (i == 0) 0 else c.start;
        if (list.items.len > 0 and start - list.items[list.items.len - 1].start < 10) continue;
        try list.append(a, .{ .title = c.title, .start = start });
    }
    if (list.items.len > 1 and total - list.items[list.items.len - 1].start < 10) _ = list.pop();
    if (list.items.len < 3) return null;
    const hours = total >= 3600;
    var out: std.ArrayList(u8) = .empty;
    for (list.items, 0..) |c, i| {
        if (i > 0) try out.append(a, '\n');
        const t: u64 = @intFromFloat(@floor(@max(c.start, 0)));
        if (hours) {
            try out.print(a, "{d}:{d:0>2}:{d:0>2} {s}", .{ t / 3600, (t / 60) % 60, t % 60, c.title });
        } else {
            try out.print(a, "{d:0>2}:{d:0>2} {s}", .{ t / 60, t % 60, c.title });
        }
    }
    return try out.toOwnedSlice(a);
}

test "títulos y metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parseMetadata(a, "@TITULO: 1. «Tu novia te cuida»\n@TITULO: asmr roleplay novia\n@DESCRIPCION:\nHola\n**mundo**\n@FIN");
    try std.testing.expectEqual(@as(usize, 2), m.titles.len);
    try std.testing.expectEqualStrings("ASMR Roleplay | Tu novia te cuida", m.titles[0]);
    try std.testing.expectEqualStrings("ASMR Roleplay novia", m.titles[1]);
    try std.testing.expectEqualStrings("Hola\nmundo", m.description);
    const sys = try translatorSystem(a, .english);
    try std.testing.expect(std.mem.indexOf(u8, sys, "ADAPTA guiones al inglés.") != null);
    const ch = (try chapters(a, &.{ .{ .title = "A", .start = 3 }, .{ .title = "B", .start = 60 }, .{ .title = "C", .start = 125 } }, 300)).?;
    try std.testing.expectEqualStrings("00:00 A\n01:00 B\n02:05 C", ch);
}
