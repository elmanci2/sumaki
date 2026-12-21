//! Guion procesado (port de ScriptDocument.swift, ScriptParser.swift y ScriptChunker.swift).
//! Todas las funciones reservan en el allocator que reciben; lo normal es usar un arena por documento.
const std = @import("std");
const text = @import("text.zig");

const Allocator = std.mem.Allocator;

pub const Kind = enum { narration, pause, effect };

/// Unidad mínima del guion: un trozo de voz, una pausa o un efecto (@SONIDO antiguo).
pub const Segment = struct {
    /// "b3-s2" (voz), "b3-p1" (pausa) o "b3-e1" (efecto). Enlaza su audio.
    id: []const u8,
    index: i64,
    /// Voz: lo que se dice. Pausa: qué pasa en el silencio. Efecto: prompt.
    text: []const u8,
    kind: Kind = .narration,
    pauseDuration: ?f64 = null,
    effectDuration: ?f64 = null,
    /// Pausa de pregunta (espera respuesta, máx. 3 s). null = sin decidir.
    isQuestion: ?bool = null,
    /// Pausa dentro del segmento de voz anterior, tras esa palabra.
    afterWord: ?i64 = null,

    pub fn isPause(s: Segment) bool {
        return s.kind == .pause;
    }
    pub fn isQuestionPause(s: Segment) bool {
        return s.kind == .pause and s.isQuestion == true;
    }
    pub fn isEffect(s: Segment) bool {
        return s.kind == .effect;
    }
    pub fn isNarration(s: Segment) bool {
        return s.kind == .narration;
    }

    /// Lo que determina el audio generado: si cambia, la toma queda desactualizada.
    pub fn generationKey(s: Segment, a: Allocator) ![]const u8 {
        if (s.kind != .effect) return s.text;
        const d = s.effectDuration orelse return s.text;
        var buf: [32]u8 = undefined;
        return std.fmt.allocPrint(a, "{s} ⟨{s}⟩", .{ s.text, text.secondsText(&buf, d) });
    }
};

pub const Block = struct {
    index: i64,
    title: []const u8,
    summary: []const u8,
    text: []const u8,
    segments: []Segment,

    /// Texto hablado del bloque (sin pausas ni efectos).
    pub fn narration(b: Block, a: Allocator) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        if (b.segments.len == 0) {
            var it = std.mem.splitSequence(u8, b.text, "\n\n");
            while (it.next()) |p| {
                if (PauseMarker.parse(p) == null and EffectMarker.parse(p) == null) try parts.append(a, p);
            }
        } else {
            for (b.segments) |s| if (s.kind == .narration) try parts.append(a, s.text);
        }
        return std.mem.join(a, "\n\n", parts.items);
    }

    pub fn wordCount(b: Block, a: Allocator) !usize {
        return text.wordCount(try b.narration(a));
    }
};

pub const Document = struct {
    title: []const u8 = "",
    synopsis: []const u8 = "",
    blocks: []Block = &.{},
    /// La respuesta terminó con @FIN.
    isComplete: bool = false,
    /// Tamaño máximo de segmento con el que se dividió.
    segmentSize: i64 = 1000,

    pub fn narration(d: Document, a: Allocator) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        for (d.blocks) |b| {
            const n = try b.narration(a);
            if (n.len > 0) try parts.append(a, n);
        }
        return std.mem.join(a, "\n\n", parts.items);
    }

    pub fn wordCount(d: Document, a: Allocator) !usize {
        var n: usize = 0;
        for (d.blocks) |b| n += try b.wordCount(a);
        return n;
    }

    pub fn segmentCount(d: Document) usize {
        var n: usize = 0;
        for (d.blocks) |b| for (b.segments) |s| {
            if (s.kind == .narration) n += 1;
        };
        return n;
    }

    pub const Counts = struct { pauses: usize = 0, questions: usize = 0, effects: usize = 0, pause_seconds: f64 = 0 };

    pub fn counts(d: Document) Counts {
        var c: Counts = .{};
        for (d.blocks) |b| for (b.segments) |s| switch (s.kind) {
            .pause => {
                if (s.isQuestion == true) c.questions += 1 else c.pauses += 1;
                c.pause_seconds += s.pauseDuration orelse 0;
            },
            .effect => c.effects += 1,
            .narration => {},
        };
        return c;
    }

    /// Minutos estimados (ritmo de 110 palabras/min + pausas).
    pub fn estimatedMinutes(d: Document, a: Allocator) !i64 {
        const words: f64 = @floatFromInt(try d.wordCount(a));
        const m = @round(words / @as(f64, @floatFromInt(Plan.words_per_minute)) + d.counts().pause_seconds / 60);
        return @max(1, @as(i64, @intFromFloat(m)));
    }

    pub fn findSegment(d: Document, id: []const u8) ?*Segment {
        for (d.blocks) |b| for (b.segments) |*s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        };
        return null;
    }

    pub fn blockOf(d: Document, id: []const u8) ?*Block {
        for (d.blocks) |*b| for (b.segments) |s| {
            if (std.mem.eql(u8, s.id, id)) return b;
        };
        return null;
    }

    /// Vuelve a dividir todos los bloques con otro tamaño.
    pub fn resegmented(d: Document, a: Allocator, size: i64) !Document {
        var copy = d;
        copy.segmentSize = size;
        const blocks = try a.alloc(Block, d.blocks.len);
        for (d.blocks, 0..) |b, i| blocks[i] = try segmented(a, b, size);
        copy.blocks = blocks;
        return copy;
    }

    pub fn inferringQuestionPauses(d: Document, a: Allocator) !Document {
        var copy = d;
        const blocks = try a.dupe(Block, d.blocks);
        for (blocks) |*b| {
            b.segments = try a.dupe(Segment, b.segments);
            try inferQuestionPauses(a, b);
        }
        copy.blocks = blocks;
        return copy;
    }

    /// Cambia un segmento en el sitio (el documento debe ser propio) y reconstruye el texto del bloque.
    pub fn updateSegmentText(d: Document, a: Allocator, id: []const u8, new_text: []const u8) !void {
        const s = d.findSegment(id) orelse return;
        s.text = try a.dupe(u8, new_text);
        try rebuildText(a, d.blockOf(id).?);
    }

    pub fn updatePause(d: Document, a: Allocator, id: []const u8, duration: f64, note: []const u8, is_question: bool) !void {
        const s = d.findSegment(id) orelse return;
        s.pauseDuration = if (is_question) PauseMarker.clampQuestion(duration) else PauseMarker.clamp(duration);
        s.text = try a.dupe(u8, note);
        s.isQuestion = is_question;
        try rebuildText(a, d.blockOf(id).?);
    }

    pub fn updateEffect(d: Document, a: Allocator, id: []const u8, prompt: []const u8, duration: ?f64) !void {
        const s = d.findSegment(id) orelse return;
        s.text = try a.dupe(u8, prompt);
        s.effectDuration = if (duration) |v| EffectMarker.clamp(v) else null;
        try rebuildText(a, d.blockOf(id).?);
    }

    pub fn removeSegment(d: Document, a: Allocator, id: []const u8) !void {
        const b = d.blockOf(id) orelse return;
        var list: std.ArrayList(Segment) = .empty;
        for (b.segments) |s| if (!std.mem.eql(u8, s.id, id)) try list.append(a, s);
        b.segments = try list.toOwnedSlice(a);
        try rebuildText(a, b);
    }

    /// Inserta un efecto justo antes del segmento `id`. Devuelve el id nuevo.
    pub fn insertEffect(d: Document, a: Allocator, before: []const u8, prompt: []const u8, duration: ?f64) !?[]const u8 {
        const b = d.blockOf(before) orelse return null;
        var effects: i64 = 0;
        for (b.segments) |s| if (s.kind == .effect) {
            effects += 1;
        };
        var number = effects + 1;
        while (true) : (number += 1) {
            const candidate = try std.fmt.allocPrint(a, "b{d}-e{d}", .{ b.index, number });
            var used = false;
            for (b.segments) |s| if (std.mem.eql(u8, s.id, candidate)) {
                used = true;
            };
            if (used) continue;
            var list: std.ArrayList(Segment) = .empty;
            for (b.segments) |s| {
                if (std.mem.eql(u8, s.id, before)) try list.append(a, .{
                    .id = candidate,
                    .index = number,
                    .text = try a.dupe(u8, prompt),
                    .kind = .effect,
                    .effectDuration = if (duration) |v| EffectMarker.clamp(v) else null,
                });
                try list.append(a, s);
            }
            b.segments = try list.toOwnedSlice(a);
            try rebuildText(a, b);
            return candidate;
        }
    }

    pub const PausePlan = struct {
        afterId: []const u8,
        afterWord: ?i64 = null,
        duration: f64,
        note: []const u8,
        isQuestion: bool,

        pub fn positionKey(p: PausePlan, a: Allocator) ![]const u8 {
            if (p.afterWord) |w| return std.fmt.allocPrint(a, "{s}:{d}", .{ p.afterId, w });
            return p.afterId;
        }
    };

    /// Sustituye TODAS las pausas del bloque por `plans`. Devuelve positionKey → id de pausa.
    pub fn replacePauses(d: Document, a: Allocator, index: i64, plans: []const PausePlan) !std.StringHashMapUnmanaged([]const u8) {
        var ids: std.StringHashMapUnmanaged([]const u8) = .empty;
        var block: ?*Block = null;
        for (d.blocks) |*b| if (b.index == index) {
            block = b;
        };
        const b = block orelse return ids;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var unique: std.ArrayList(PausePlan) = .empty;
        for (plans) |p| {
            const key = try p.positionKey(a);
            if ((try seen.getOrPut(a, key)).found_existing) continue;
            try unique.append(a, p);
        }
        var out: std.ArrayList(Segment) = .empty;
        var number: i64 = 0;
        for (b.segments) |s| {
            if (s.kind == .pause) continue;
            try out.append(a, s);
            if (s.kind != .narration) continue;
            var pending: std.ArrayList(PausePlan) = .empty;
            for (unique.items) |p| if (std.mem.eql(u8, p.afterId, s.id)) try pending.append(a, p);
            std.mem.sort(PausePlan, pending.items, {}, struct {
                fn lt(_: void, x: PausePlan, y: PausePlan) bool {
                    return (x.afterWord orelse std.math.maxInt(i64)) < (y.afterWord orelse std.math.maxInt(i64));
                }
            }.lt);
            for (pending.items) |p| {
                number += 1;
                const id = try std.fmt.allocPrint(a, "b{d}-p{d}", .{ index, number });
                try out.append(a, .{
                    .id = id,
                    .index = number,
                    .text = try a.dupe(u8, p.note),
                    .kind = .pause,
                    .pauseDuration = if (p.isQuestion) PauseMarker.clampQuestion(p.duration) else PauseMarker.clamp(p.duration),
                    .isQuestion = p.isQuestion,
                    .afterWord = p.afterWord,
                });
                try ids.put(a, try p.positionKey(a), id);
            }
        }
        b.segments = try out.toOwnedSlice(a);
        try rebuildText(a, b);
        return ids;
    }

    /// Copia profunda (para editar sin tocar el original).
    pub fn clone(d: Document, a: Allocator) !Document {
        var copy = d;
        copy.title = try a.dupe(u8, d.title);
        copy.synopsis = try a.dupe(u8, d.synopsis);
        copy.blocks = try a.alloc(Block, d.blocks.len);
        for (d.blocks, 0..) |b, i| {
            copy.blocks[i] = b;
            copy.blocks[i].title = try a.dupe(u8, b.title);
            copy.blocks[i].summary = try a.dupe(u8, b.summary);
            copy.blocks[i].text = try a.dupe(u8, b.text);
            copy.blocks[i].segments = try a.alloc(Segment, b.segments.len);
            for (b.segments, 0..) |s, j| {
                copy.blocks[i].segments[j] = s;
                copy.blocks[i].segments[j].id = try a.dupe(u8, s.id);
                copy.blocks[i].segments[j].text = try a.dupe(u8, s.text);
            }
        }
        return copy;
    }

    pub fn toJson(d: Document, a: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(a, d, .{ .emit_null_optional_fields = false });
    }

    /// Decodifica (compatible con los guiones guardados por la app Swift).
    pub fn fromJson(a: Allocator, json: []const u8) !Document {
        const d = try std.json.parseFromSliceLeaky(Document, a, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return d.inferringQuestionPauses(a);
    }
};

// MARK: - Bloques

/// Divide el texto del bloque en segmentos de voz (≤ size), pausas y efectos, en orden.
pub fn segmented(a: Allocator, b: Block, size: i64) !Block {
    var copy = b;
    var result: std.ArrayList(Segment) = .empty;
    var buffer: std.ArrayList([]const u8) = .empty;
    var voice: i64 = 0;
    var pauses: i64 = 0;
    var effects: i64 = 0;

    const Flush = struct {
        fn run(al: Allocator, buf: *std.ArrayList([]const u8), res: *std.ArrayList(Segment), count: *i64, idx: i64, sz: i64) !void {
            if (buf.items.len == 0) return;
            const joined = try std.mem.join(al, "\n\n", buf.items);
            for (try Chunker.split(al, joined, @intCast(sz))) |chunk| {
                count.* += 1;
                try res.append(al, .{ .id = try std.fmt.allocPrint(al, "b{d}-s{d}", .{ idx, count.* }), .index = count.*, .text = chunk });
            }
            buf.clearRetainingCapacity();
        }
    };

    var it = std.mem.splitSequence(u8, b.text, "\n\n");
    while (it.next()) |paragraph| {
        const trimmed = text.trim(paragraph);
        if (trimmed.len == 0) continue;
        if (PauseMarker.parse(trimmed)) |p| {
            try Flush.run(a, &buffer, &result, &voice, b.index, size);
            pauses += 1;
            try result.append(a, .{
                .id = try std.fmt.allocPrint(a, "b{d}-p{d}", .{ b.index, pauses }),
                .index = pauses,
                .text = p.note,
                .kind = .pause,
                .pauseDuration = p.duration,
                .isQuestion = if (p.is_question) true else null,
            });
        } else if (EffectMarker.parse(trimmed)) |e| {
            try Flush.run(a, &buffer, &result, &voice, b.index, size);
            effects += 1;
            try result.append(a, .{
                .id = try std.fmt.allocPrint(a, "b{d}-e{d}", .{ b.index, effects }),
                .index = effects,
                .text = e.prompt,
                .kind = .effect,
                .effectDuration = e.duration,
            });
        } else {
            try buffer.append(a, trimmed);
        }
    }
    try Flush.run(a, &buffer, &result, &voice, b.index, size);
    copy.segments = try result.toOwnedSlice(a);
    try inferQuestionPauses(a, &copy);
    return copy;
}

/// Pausas sin tipo tras una pregunta → de pregunta; marcadas como pregunta sin pregunta → normales.
pub fn inferQuestionPauses(a: Allocator, b: *Block) !void {
    var previous: ?[]const u8 = null;
    for (b.segments) |*s| switch (s.kind) {
        .narration => previous = s.text,
        .effect => {},
        .pause => {
            if (s.afterWord != null) continue;
            const follows = if (previous) |p| try Parser.endsWithQuestion(a, try text.lines(a, p)) else false;
            if (s.isQuestion == null) {
                s.isQuestion = follows;
                if (follows) s.pauseDuration = PauseMarker.clampQuestion(s.pauseDuration orelse 3);
            } else if (s.isQuestion == true and !follows) {
                s.isQuestion = false;
            }
            previous = null;
        },
    };
}

/// Reconstruye `text` a partir de los segmentos.
pub fn rebuildText(a: Allocator, b: *Block) !void {
    var parts: std.ArrayList([]const u8) = .empty;
    for (b.segments) |s| try parts.append(a, switch (s.kind) {
        .pause => try PauseMarker.line(a, s.pauseDuration orelse 3, s.text, s.isQuestion == true),
        .effect => try EffectMarker.line(a, s.effectDuration, s.text),
        .narration => s.text,
    });
    b.text = try std.mem.join(a, "\n\n", parts.items);
}

// MARK: - Marcadores

pub const PauseMarker = struct {
    pub const min: f64 = 0.5;
    pub const max: f64 = 120;
    pub const question_maximum: f64 = 3.0;

    pub fn clamp(s: f64) f64 {
        return @min(@max(s, min), max);
    }
    pub fn clampQuestion(s: f64) f64 {
        return @min(clamp(s), question_maximum);
    }

    pub fn line(a: Allocator, duration: f64, note: []const u8, is_question: bool) ![]const u8 {
        const marker = if (is_question) "@PREGUNTA" else "@PAUSA";
        var buf: [32]u8 = undefined;
        const secs = text.secondsText(&buf, duration);
        if (note.len == 0) return std.fmt.allocPrint(a, "{s} {s}", .{ marker, secs });
        return std.fmt.allocPrint(a, "{s} {s}: {s}", .{ marker, secs, note });
    }

    pub const Parsed = struct { duration: f64, note: []const u8, is_question: bool };

    pub fn parse(l: []const u8) ?Parsed {
        const t = text.trimSpaces(l);
        if (text.startsWithIgnoreCase(t, "@PAUSA")) {
            const v = parseValue(t["@PAUSA".len..]);
            return .{ .duration = v.duration, .note = v.note, .is_question = false };
        }
        if (text.startsWithIgnoreCase(t, "@PREGUNTA")) {
            const v = parseValue(t["@PREGUNTA".len..]);
            return .{ .duration = clampQuestion(v.duration), .note = v.note, .is_question = true };
        }
        return null;
    }

    fn isColonOrSpace(c: u21) bool {
        return c == ':' or text.isSpace(c);
    }
    fn isNumberChar(c: u21) bool {
        return text.isDigit(c) or c == '.' or c == ',';
    }
    fn isSeparator(c: u21) bool {
        return c == ':' or c == '-' or c == 0x2014 or c == 0x2013;
    }

    /// "6: nota", "2,5 s - nota", "10".
    pub fn parseValue(value: []const u8) struct { duration: f64, note: []const u8 } {
        const rest = text.dropWhile(value, isColonOrSpace);
        const number = text.prefixWhile(rest, isNumberChar);
        var nbuf: [32]u8 = undefined;
        const n = @min(number.len, nbuf.len);
        @memcpy(nbuf[0..n], number[0..n]);
        for (nbuf[0..n]) |*c| if (c.* == ',') {
            c.* = '.';
        };
        const duration = std.fmt.parseFloat(f64, nbuf[0..n]) catch 3;
        var note = rest[number.len..];
        if (indexOfCp(note, isSeparator)) |i| {
            const r = text.firstCp(note[i..]).?;
            note = note[i + r.len ..];
        } else {
            note = text.dropWhile(text.dropWhile(note, text.isSpace), text.isLetter);
        }
        return .{ .duration = clamp(duration), .note = text.trimSpaces(note) };
    }
};

fn indexOfCp(s: []const u8, comptime pred: fn (u21) bool) ?usize {
    var i: usize = 0;
    while (text.firstCp(s[i..])) |r| : (i += r.len) {
        if (pred(r.cp)) return i;
    }
    return null;
}

pub const EffectMarker = struct {
    pub const min: f64 = 0.5;
    pub const max: f64 = 30;
    pub const estimated_duration: f64 = 2.0;

    pub fn clamp(s: f64) f64 {
        return @min(@max(s, min), max);
    }

    pub fn line(a: Allocator, duration: ?f64, prompt: []const u8) ![]const u8 {
        const d = duration orelse return std.fmt.allocPrint(a, "@SONIDO: {s}", .{prompt});
        var buf: [32]u8 = undefined;
        return std.fmt.allocPrint(a, "@SONIDO {s}: {s}", .{ text.secondsText(&buf, d), prompt });
    }

    pub const Parsed = struct { duration: ?f64, prompt: []const u8 };

    pub fn parse(l: []const u8) ?Parsed {
        const t = text.trimSpaces(l);
        if (!text.startsWithIgnoreCase(t, "@SONIDO")) return null;
        return parseValue(t["@SONIDO".len..]);
    }

    pub fn parseValue(value: []const u8) Parsed {
        const rest = text.dropWhile(value, PauseMarker.isColonOrSpace);
        const number = text.prefixWhile(rest, PauseMarker.isNumberChar);
        if (number.len == 0) return .{ .duration = null, .prompt = text.trimSpaces(rest) };
        var nbuf: [32]u8 = undefined;
        const n = @min(number.len, nbuf.len);
        @memcpy(nbuf[0..n], number[0..n]);
        for (nbuf[0..n]) |*c| if (c.* == ',') {
            c.* = '.';
        };
        const duration = std.fmt.parseFloat(f64, nbuf[0..n]) catch return .{ .duration = null, .prompt = text.trimSpaces(rest) };
        var prompt = rest[number.len..];
        if (indexOfCp(prompt, PauseMarker.isSeparator)) |i| {
            const r = text.firstCp(prompt[i..]).?;
            prompt = prompt[i + r.len ..];
        } else {
            prompt = text.dropWhile(text.dropWhile(prompt, text.isSpace), text.isLetter);
        }
        return .{ .duration = clamp(duration), .prompt = text.trimSpaces(prompt) };
    }
};

// MARK: - Plan y segmentos

pub const Plan = struct {
    pub const words_per_minute: i64 = 110;
    pub const default_minutes: i64 = 30;
    pub const words_per_block: i64 = 300;

    minutes: i64 = default_minutes,

    pub fn totalWords(p: Plan) i64 {
        return p.minutes * words_per_minute;
    }
    pub fn blockCount(p: Plan) i64 {
        const t: f64 = @floatFromInt(p.totalWords());
        return @max(1, @as(i64, @intFromFloat(@ceil(t / @as(f64, @floatFromInt(words_per_block))))));
    }
    pub fn estimatedTokens(p: Plan) i64 {
        return p.totalWords() * 2 + p.blockCount() * 60 + 300;
    }
};

// MARK: - Divisor

pub const Chunker = struct {
    /// Divide en trozos de como máximo `max_chars`, respetando párrafos y frases.
    pub fn split(a: Allocator, s: []const u8, max_chars: usize) ![][]const u8 {
        const limit = @max(max_chars, 100);
        var blocks: std.ArrayList([]const u8) = .empty;
        var current: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |raw| {
            const paragraph = text.trimSpaces(std.mem.trimRight(u8, raw, "\r"));
            if (paragraph.len == 0) continue;
            const pieces: []const []const u8 = if (text.charCount(paragraph) <= limit)
                &.{paragraph}
            else
                try splitLong(a, paragraph, limit);
            for (pieces, 0..) |piece, i| {
                const sep: []const u8 = if (i == 0) "\n\n" else " ";
                const cand_len = if (current.items.len == 0) text.charCount(piece) else text.charCount(current.items) + text.charCount(sep) + text.charCount(piece);
                if (cand_len <= limit) {
                    if (current.items.len > 0) try current.appendSlice(a, sep);
                    try current.appendSlice(a, piece);
                } else {
                    if (current.items.len > 0) try blocks.append(a, try current.toOwnedSlice(a));
                    current = .empty;
                    try current.appendSlice(a, piece);
                }
            }
        }
        if (current.items.len > 0) try blocks.append(a, try current.toOwnedSlice(a));
        return blocks.toOwnedSlice(a);
    }

    fn splitLong(a: Allocator, paragraph: []const u8, limit: usize) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (try sentences(a, paragraph)) |sentence| {
            if (text.charCount(sentence) <= limit) {
                try out.append(a, sentence);
            } else {
                try out.appendSlice(a, try splitByWords(a, sentence, limit));
            }
        }
        return out.toOwnedSlice(a);
    }

    fn sentences(a: Allocator, s: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        var prev_end = false;
        var i: usize = 0;
        while (text.firstCp(s[i..])) |r| {
            if (prev_end and text.isSpace(r.cp)) {
                const piece = text.trimSpaces(s[start..i]);
                if (piece.len > 0) try out.append(a, piece);
                i += r.len;
                start = i;
                prev_end = false;
                continue;
            }
            prev_end = r.cp == '.' or r.cp == '!' or r.cp == '?' or r.cp == 0x2026;
            i += r.len;
        }
        const rest = text.trimSpaces(s[start..]);
        if (rest.len > 0) try out.append(a, rest);
        return out.toOwnedSlice(a);
    }

    fn splitByWords(a: Allocator, s: []const u8, limit: usize) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var current: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |word| {
            const cand = if (current.items.len == 0) text.charCount(word) else text.charCount(current.items) + 1 + text.charCount(word);
            if (cand <= limit) {
                if (current.items.len > 0) try current.append(a, ' ');
                try current.appendSlice(a, word);
            } else {
                if (current.items.len > 0) try out.append(a, try current.toOwnedSlice(a));
                current = .empty;
                try current.appendSlice(a, word[0..@min(word.len, limit)]);
            }
        }
        if (current.items.len > 0) try out.append(a, try current.toOwnedSlice(a));
        return out.toOwnedSlice(a);
    }
};

// MARK: - Parser

pub const Parser = struct {
    const fallback_block_size = 2400;

    /// Convierte la respuesta con marcadores (@TITULO, @BLOQUE…) en un documento.
    pub fn parse(a: Allocator, raw: []const u8, segment_size: i64) !Document {
        var title: []const u8 = "";
        var synopsis: []const u8 = "";
        var blocks: std.ArrayList(Block) = .empty;
        var complete = false;
        var current: ?Block = null;
        var lines_buf: std.ArrayList([]const u8) = .empty;

        const all = try text.lines(a, raw);
        for (all) |raw_line| {
            const line = text.trimSpaces(raw_line);
            const m = try marker(a, line) orelse {
                if (current != null) try lines_buf.append(a, line);
                continue;
            };
            if (std.mem.eql(u8, m.key, "TITULO")) {
                title = m.value;
            } else if (std.mem.eql(u8, m.key, "SINOPSIS")) {
                synopsis = m.value;
            } else if (std.mem.eql(u8, m.key, "BLOQUE")) {
                try closeBlock(a, &current, &lines_buf, &blocks);
                current = .{ .index = @intCast(blocks.items.len + 1), .title = blockTitle(m.value), .summary = "", .text = "", .segments = &.{} };
            } else if (std.mem.eql(u8, m.key, "RESUMEN")) {
                if (current) |*cur| {
                    var all_empty = true;
                    for (lines_buf.items) |l| if (l.len > 0) {
                        all_empty = false;
                    };
                    if (cur.summary.len == 0 and all_empty) cur.summary = m.value else try lines_buf.append(a, m.value);
                }
            } else if (std.mem.eql(u8, m.key, "PAUSA") or std.mem.eql(u8, m.key, "PREGUNTA")) {
                if (current != null) {
                    var p = PauseMarker.parseValue(m.value);
                    const q = try endsWithQuestion(a, lines_buf.items);
                    if (q) p.duration = PauseMarker.clampQuestion(p.duration);
                    try lines_buf.append(a, "");
                    try lines_buf.append(a, try PauseMarker.line(a, p.duration, p.note, q));
                    try lines_buf.append(a, "");
                }
            } else if (std.mem.eql(u8, m.key, "SONIDO") or std.mem.eql(u8, m.key, "EFECTO") or std.mem.eql(u8, m.key, "SFX")) {
                if (current != null) {
                    const e = EffectMarker.parseValue(m.value);
                    if (e.prompt.len > 0) {
                        try lines_buf.append(a, "");
                        try lines_buf.append(a, try EffectMarker.line(a, e.duration, e.prompt));
                        try lines_buf.append(a, "");
                    }
                }
            } else if (std.mem.eql(u8, m.key, "FIN")) {
                complete = true;
                try closeBlock(a, &current, &lines_buf, &blocks);
                break;
            } else if (current != null) {
                try lines_buf.append(a, line);
            }
        }
        try closeBlock(a, &current, &lines_buf, &blocks);

        if (blocks.items.len == 0) {
            const t = text.trim(raw);
            for (try Chunker.split(a, t, fallback_block_size), 0..) |chunk, i| {
                try blocks.append(a, .{
                    .index = @intCast(i + 1),
                    .title = try std.fmt.allocPrint(a, "Parte {d}", .{i + 1}),
                    .summary = "",
                    .text = chunk,
                    .segments = &.{},
                });
            }
        }
        const doc: Document = .{ .title = title, .synopsis = synopsis, .blocks = try blocks.toOwnedSlice(a), .isComplete = complete, .segmentSize = segment_size };
        return doc.resegmented(a, segment_size);
    }

    fn closeBlock(a: Allocator, current: *?Block, lines_buf: *std.ArrayList([]const u8), blocks: *std.ArrayList(Block)) !void {
        if (current.*) |*b| {
            b.text = try joinParagraphs(a, lines_buf.items);
            if (b.text.len > 0 or b.title.len > 0) try blocks.append(a, b.*);
        }
        current.* = null;
        lines_buf.clearRetainingCapacity();
    }

    /// ¿El último texto hablado termina en pregunta? (ignora etiquetas, "…" y espacios)
    pub fn endsWithQuestion(a: Allocator, ls: []const []const u8) !bool {
        var last: ?[]const u8 = null;
        var i = ls.len;
        while (i > 0) {
            i -= 1;
            const l = text.trimSpaces(ls[i]);
            if (l.len > 0 and !std.mem.startsWith(u8, l, "@SONIDO")) {
                last = ls[i];
                break;
            }
        }
        const l = last orelse return false;
        if (std.mem.startsWith(u8, l, "@")) return false;
        const stripped = try text.replace(a, try text.stripTags(a, l), "**", "");
        const t = text.trimSet(stripped, &.{ ' ', '\t', '.', 0x2026, '"', 0xBB, 0x201D, '\'', 0x300D, 0x300F, 0x3002 });
        return std.mem.endsWith(u8, t, "?") or std.mem.endsWith(u8, t, "？");
    }

    const Marker = struct { key: []const u8, value: []const u8 };

    fn isMarkdownTrim(c: u21) bool {
        return c == '#' or c == '*' or c == '_' or c == '>' or c == ' ' or c == '\t';
    }

    /// "@CLAVE: valor" aunque venga con markdown ("**@BLOQUE 1:**").
    fn marker(a: Allocator, line: []const u8) !?Marker {
        const stripped = text.trimSet(line, &.{ '#', '*', '_', '>', ' ', '\t' });
        if (!std.mem.startsWith(u8, stripped, "@")) return null;
        const body = stripped[1..];
        const key_part = text.prefixWhile(body, text.isLetter);
        if (key_part.len == 0) return null;
        const key = try text.foldUpper(a, key_part);
        const v = try text.replace(a, body[key_part.len..], "**", "");
        const value = text.dropWhile(v, PauseMarker.isColonOrSpace);
        return .{ .key = key, .value = text.trimSpaces(value) };
    }

    fn isNumOrSpace(c: u21) bool {
        return text.isDigit(c) or text.isSpace(c);
    }

    /// "1: La llegada" → "La llegada".
    fn blockTitle(value: []const u8) []const u8 {
        const without = text.dropWhile(value, isNumOrSpace);
        return text.trimSet(without, &.{ ':', '.', '-', 0x2014, 0x2013, ')', ' ', '\t' });
    }

    fn joinParagraphs(a: Allocator, ls: []const []const u8) ![]const u8 {
        var paragraphs: std.ArrayList([]const u8) = .empty;
        var current: std.ArrayList([]const u8) = .empty;
        for (ls) |l| {
            if (std.mem.startsWith(u8, l, "@PAUSA") or std.mem.startsWith(u8, l, "@PREGUNTA") or std.mem.startsWith(u8, l, "@SONIDO")) {
                if (current.items.len > 0) {
                    try paragraphs.append(a, try std.mem.join(a, " ", current.items));
                    current.clearRetainingCapacity();
                }
                try paragraphs.append(a, l);
            } else if (l.len == 0) {
                if (current.items.len > 0) {
                    try paragraphs.append(a, try std.mem.join(a, " ", current.items));
                    current.clearRetainingCapacity();
                }
            } else {
                try current.append(a, try text.replace(a, l, "**", ""));
            }
        }
        if (current.items.len > 0) try paragraphs.append(a, try std.mem.join(a, " ", current.items));
        return std.mem.join(a, "\n\n", paragraphs.items);
    }
};

// MARK: - Tests

test "parse guion con pausas y preguntas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\**@TÍTULO:** Cita bajo la lluvia
        \\@SINOPSIS: Una novia cariñosa.
        \\
        \\@BLOQUE 1: Llegada
        \\@RESUMEN: Ella llega.
        \\[whispers] Hola, amor… ¿llevas mucho rato?
        \\@PREGUNTA 2: espera
        \\
        \\Ven, acércate.
        \\@PAUSA 6: se sienta
        \\
        \\@BLOQUE 2 — Té
        \\Nunca te dejaría solo.
        \\@PREGUNTA 4: nada
        \\@SONIDO 2,5 s - taza en plato
        \\@FIN
    ;
    const d = try Parser.parse(a, raw, 1000);
    try std.testing.expectEqualStrings("Cita bajo la lluvia", d.title);
    try std.testing.expect(d.isComplete);
    try std.testing.expectEqual(@as(usize, 2), d.blocks.len);
    try std.testing.expectEqualStrings("Llegada", d.blocks[0].title);
    try std.testing.expectEqualStrings("Ella llega.", d.blocks[0].summary);
    try std.testing.expectEqualStrings("Té", d.blocks[1].title);
    const s = d.blocks[0].segments;
    try std.testing.expectEqual(@as(usize, 4), s.len);
    try std.testing.expect(s[1].isQuestionPause());
    try std.testing.expectEqual(@as(f64, 2), s[1].pauseDuration.?);
    try std.testing.expect(!s[3].isQuestionPause());
    try std.testing.expectEqual(@as(f64, 6), s[3].pauseDuration.?);
    // @PREGUNTA tras una frase sin "?" → pausa normal.
    const s2 = d.blocks[1].segments;
    try std.testing.expect(!s2[1].isQuestionPause());
    try std.testing.expectEqual(Kind.effect, s2[2].kind);
    try std.testing.expectEqual(@as(f64, 2.5), s2[2].effectDuration.?);
    try std.testing.expectEqualStrings("taza en plato", s2[2].text);

    const json = try d.toJson(a);
    const back = try Document.fromJson(a, json);
    try std.testing.expectEqual(d.blocks.len, back.blocks.len);
    try std.testing.expect(back.blocks[0].segments[1].isQuestionPause());
}

test "chunker respeta el límite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "Frase uno muy larga que sigue. " ** 10;
    const parts = try Chunker.split(a, long, 100);
    for (parts) |p| try std.testing.expect(text.charCount(p) <= 100);
    try std.testing.expect(parts.len >= 3);
}

test "replacePauses inserta tras palabra" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Parser.parse(a, "@BLOQUE 1: A\nHola. ¿Está rico?\n@PAUSA 3\n@FIN", 1000);
    const plans = [_]Document.PausePlan{
        .{ .afterId = "b1-s1", .afterWord = 0, .duration = 2, .note = "x", .isQuestion = false },
        .{ .afterId = "b1-s1", .duration = 2.5, .note = "", .isQuestion = true },
    };
    var ids = try d.replacePauses(a, 1, &plans);
    try std.testing.expectEqual(@as(usize, 3), d.blocks[0].segments.len);
    try std.testing.expectEqualStrings("b1-p1", ids.get("b1-s1:0").?);
    try std.testing.expect(d.blocks[0].segments[2].isQuestionPause());
}
