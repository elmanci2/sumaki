//! Estado y acciones del estudio de audio de un guion (AudioStudio.swift): línea de tiempo,
//! reproducción, generación con ElevenLabs (uno a uno o por lotes, con pausa y reanudar),
//! versiones, pausas y efectos. La capa de sonido dirigida por IA está en `layer.zig`.
const std = @import("std");
const dvui = @import("dvui");
const app = @import("../app.zig");
const jobs = @import("../jobs.zig");
const audio = @import("../audio.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const store = @import("../core/store.zig");
const text = @import("../core/text.zig");
const eleven = @import("../services/elevenlabs.zig");

const Allocator = std.mem.Allocator;

pub const Mode = enum { voice, sound };
pub const Status = enum { missing, outdated, ready, generating, pause };
pub const BatchKind = enum { voice, effects, layer };

/// Un segmento colocado en la línea de tiempo.
pub const Clip = struct {
    seg: script.Segment,
    block_index: i64,
    block_title: []const u8,
    start: f64,
    duration: f64,
    status: Status,
    take: ?*model.Take,
    /// Volumen relativo (efectos de la capa de sonido).
    volume: f64 = 1,
    /// Nombre para mostrar (capa de sonido: la etiqueta en español).
    title: ?[]const u8 = null,
    is_layer: bool = false,
    /// Ambiente: suena en bucle toda su duración.
    loops: bool = false,
    /// Voz partida por pausas: desde qué segundo de la toma suena este trozo, y qué trozo es.
    source_start: f64 = 0,
    part: usize = 0,

    pub fn id(c: Clip, a: Allocator) []const u8 {
        if (c.part == 0) return c.seg.id;
        return std.fmt.allocPrint(a, "{s}#{d}", .{ c.seg.id, c.part }) catch c.seg.id;
    }

    /// La forma de onda solo de este trozo de la toma.
    pub fn peaks(c: Clip) []const f32 {
        const t = c.take orelse return &.{};
        if (t.peaks.len == 0 or t.duration <= 0) return &.{};
        if (c.part == 0 and c.duration >= t.duration - 0.05) return t.peaks;
        const count: f64 = @floatFromInt(t.peaks.len);
        const from: usize = @intFromFloat(@max(0, @floor(c.source_start / t.duration * count)));
        const to: usize = @intFromFloat(@max(0, @ceil((c.source_start + c.duration) / t.duration * count)));
        const f = @min(from, t.peaks.len);
        return t.peaks[f..@max(f, @min(to, t.peaks.len))];
    }

    pub fn label(c: Clip, a: Allocator) []const u8 {
        var buf: [32]u8 = undefined;
        return switch (c.seg.kind) {
            .pause => std.fmt.allocPrint(a, "{s} {s}", .{ if (c.seg.isQuestionPause()) "Pregunta" else "Pausa", text.formatSeconds(&buf, c.duration) }) catch "",
            .effect => c.title orelse c.seg.text,
            .narration => std.fmt.allocPrint(a, "{d}.{d}", .{ c.block_index, c.seg.index }) catch "",
        };
    }
};

/// Línea de tiempo: voz y pausas seguidas, los efectos encima en su propio carril.
pub const Layout = struct {
    clips: []Clip = &.{},
    effects: []Clip = &.{},
    /// Capa de sonido: efectos puntuales colocados palabra a palabra.
    layer: []Clip = &.{},

    pub fn totalDuration(l: Layout) f64 {
        if (l.clips.len == 0) return 0;
        const last = l.clips[l.clips.len - 1];
        return last.start + last.duration;
    }
};

const Generation = struct { id: []u8, token: *jobs.Token };

pub const Batch = struct {
    kind: BatchKind,
    done: usize,
    total: usize,
    /// Lo que falta por empezar (ids, en memoria general).
    queue: std.ArrayList([]u8) = .empty,
    /// Lo que se está generando de este lote.
    inflight: usize = 0,
};

pub const Studio = struct {
    story_id: []u8 = &.{},
    mode: Mode = .voice,
    selected: ?[]u8 = null,
    /// Efecto recién añadido: su fila se abre editando.
    editing_effect: ?[]u8 = null,
    generating: std.ArrayList(Generation) = .empty,
    errors: std.StringHashMapUnmanaged([]u8) = .empty,
    batch: ?Batch = null,
    /// "Pausar": termina lo que se está generando y se detiene.
    is_pausing: bool = false,
    paused_batch: ?BatchKind = null,
    player: audio.Player = .{},
    /// Para escuchar un efecto suelto.
    preview: audio.Player = .{},
    previewing: ?[]u8 = null,
    /// El cabezal: segmento en el que está (para resaltar la fila).
    current_segment: ?[]u8 = null,
};

pub var st: Studio = .{};

fn gpa() Allocator {
    return jobs.allocator();
}

fn setOwned(slot: *?[]u8, v: ?[]const u8) void {
    if (slot.*) |old| gpa().free(old);
    slot.* = if (v) |x| gpa().dupe(u8, x) catch null else null;
}

/// El estudio del guion abierto (se reinicia al cambiar de guion).
pub fn bind(target: *model.Story, mode: Mode) void {
    if (!std.mem.eql(u8, st.story_id, target.id)) {
        cancelBatch();
        for (st.generating.items) |g| {
            g.token.cancel();
            g.token.release();
            gpa().free(g.id);
        }
        st.generating.clearRetainingCapacity();
        var it = st.errors.iterator();
        while (it.next()) |e| {
            gpa().free(e.key_ptr.*);
            gpa().free(e.value_ptr.*);
        }
        st.errors.clearRetainingCapacity();
        st.player.stop();
        st.preview.stop();
        st.player.seek(0);
        setOwned(&st.previewing, null);
        setOwned(&st.editing_effect, null);
        setOwned(&st.current_segment, null);
        st.paused_batch = null;
        gpa().free(st.story_id);
        st.story_id = gpa().dupe(u8, target.id) catch &.{};
        // Primer segmento seleccionado.
        const d = target.doc();
        setOwned(&st.selected, if (d.blocks.len > 0 and d.blocks[0].segments.len > 0) d.blocks[0].segments[0].id else null);
    }
    st.mode = mode;
}

pub fn story() ?*model.Story {
    return app.state.library().findStory(st.story_id);
}

pub fn select(id: ?[]const u8) void {
    setOwned(&st.selected, id);
}

pub fn isSelected(id: []const u8) bool {
    return if (st.selected) |s| std.mem.eql(u8, s, id) else false;
}

// MARK: - Ajustes de lo que suena

pub fn showsLayer() bool {
    return app.state.prefs.boolean("studio.showsLayer", true);
}
pub fn showsEffects() bool {
    return app.state.prefs.boolean("studio.showsEffects", true);
}
pub fn showsPauses() bool {
    return app.state.prefs.boolean("studio.showsPauses", true);
}
pub fn showsQuestionPauses() bool {
    return app.state.prefs.boolean("studio.showsQuestionPauses", true);
}
pub fn layerVolume() f64 {
    return app.state.prefs.float("soundLayer.volume", 1);
}
pub fn ambienceVolume() f64 {
    return app.state.prefs.float("soundLayer.ambienceVolume", 1);
}

pub fn setShowsLayer(v: bool) void {
    app.state.prefs.setBool("studio.showsLayer", v);
    restartIfPlaying();
}
pub fn setShowsEffects(v: bool) void {
    app.state.prefs.setBool("studio.showsEffects", v);
    restartIfPlaying();
}
pub fn setShowsPauses(v: bool) void {
    app.state.prefs.setBool("studio.showsPauses", v);
    if (st.player.isPlaying()) play(0) else st.player.stop();
}
pub fn setShowsQuestionPauses(v: bool) void {
    app.state.prefs.setBool("studio.showsQuestionPauses", v);
    if (st.player.isPlaying()) play(0) else st.player.stop();
}
pub fn setLayerVolume(v: f64) void {
    app.state.prefs.setFloat("soundLayer.volume", v);
    restartIfPlaying();
}
pub fn setAmbienceVolume(v: f64) void {
    app.state.prefs.setFloat("soundLayer.ambienceVolume", v);
    restartIfPlaying();
}

fn restartIfPlaying() void {
    if (st.player.isPlaying()) play(st.player.currentTime());
}

/// ¿Esta pausa está activada (según su tipo)?
pub fn isEnabled(p: script.Segment) bool {
    return if (p.isQuestionPause()) showsQuestionPauses() else showsPauses();
}

// MARK: - Consultas

pub fn status(s: *model.Story, seg: script.Segment, a: Allocator) Status {
    if (seg.kind == .pause) return .pause;
    if (isGenerating(seg.id)) return .generating;
    const t = s.activeTake(seg.id) orelse return .missing;
    const key = seg.generationKey(a) catch return .missing;
    return if (std.mem.eql(u8, t.text, key)) .ready else .outdated;
}

pub fn isGenerating(id: []const u8) bool {
    for (st.generating.items) |g| if (std.mem.eql(u8, g.id, id)) return true;
    return false;
}

pub fn errorFor(id: []const u8) ?[]const u8 {
    return st.errors.get(id);
}

fn setError(id: []const u8, msg: ?[]const u8) void {
    if (st.errors.fetchRemove(id)) |kv| {
        gpa().free(kv.key);
        gpa().free(kv.value);
    }
    if (msg) |m| st.errors.put(gpa(), gpa().dupe(u8, id) catch return, gpa().dupe(u8, m) catch return) catch {};
}

/// Todos los segmentos en orden.
pub fn segments(s: *model.Story, a: Allocator) []script.Segment {
    var list: std.ArrayList(script.Segment) = .empty;
    for (s.doc().blocks) |b| list.appendSlice(a, b.segments) catch {};
    return list.items;
}

/// Duración de un efecto sin duración fija: si va justo antes de una pausa, la llena entera.
pub fn automaticDuration(s: *model.Story, effect: script.Segment, a: Allocator) ?f64 {
    if (effect.effectDuration) |d| return d;
    const all = segments(s, a);
    for (all, 0..) |x, i| if (std.mem.eql(u8, x.id, effect.id)) {
        for (all[i + 1 ..]) |n| {
            if (n.kind == .effect) continue;
            if (n.kind == .pause) if (n.pauseDuration) |p| return script.EffectMarker.clamp(p);
            return null;
        }
        return null;
    };
    return null;
}

/// Duración estimada de un segmento sin audio (~14 caracteres por segundo).
pub fn estimatedDuration(str: []const u8) f64 {
    return @max(3, @as(f64, @floatFromInt(text.charCount(str))) / 14);
}

fn wordTimings(seg: script.Segment, take: ?*model.Take, total: f64, a: Allocator) []model.WordTiming {
    if (take) |t| if (t.wordCount() > 0) {
        const out = a.alloc(model.WordTiming, t.wordCount()) catch return &.{};
        for (out, 0..) |*w, i| w.* = t.word(i);
        return out;
    };
    return model.estimatedWords(a, seg.text, total) catch &.{};
}

/// Palabras de un clip de voz con su tiempo: las reales si la toma está alineada; si no, estimadas.
pub fn wordsOf(c: Clip, a: Allocator) []model.WordTiming {
    return wordTimings(c.seg, c.take, if (c.take) |t| t.duration else estimatedDuration(c.seg.text), a);
}

/// Pausa dentro de una frase: la palabra tras la que suena.
pub fn wordBefore(s: *model.Story, pause: script.Segment, a: Allocator) ?[]const u8 {
    const word = pause.afterWord orelse return null;
    const all = segments(s, a);
    var voice: ?script.Segment = null;
    for (all) |x| {
        if (std.mem.eql(u8, x.id, pause.id)) break;
        if (x.kind == .narration) voice = x;
    }
    const v = voice orelse return null;
    const take = s.activeTake(v.id);
    const words = wordTimings(v, take, if (take) |t| t.duration else estimatedDuration(v.text), a);
    const w: usize = @intCast(@max(word, 0));
    return if (w < words.len) words[w].text else null;
}

/// Los efectos no ocupan tiempo: empiezan donde están y suenan encima de lo que sigue.
/// Las pausas con `afterWord` cortan la toma de voz en esa palabra: voz, silencio, resto de la voz.
pub fn layout(s: *model.Story, a: Allocator) Layout {
    var start: f64 = 0;
    var clips: std.ArrayList(Clip) = .empty;
    var effects: std.ArrayList(Clip) = .empty;
    for (s.doc().blocks) |block| {
        const segs = block.segments;
        var placed_inside: std.StringHashMapUnmanaged(void) = .empty;
        for (segs, 0..) |seg, position| {
            if (seg.kind == .pause and !isEnabled(seg)) continue;
            if (placed_inside.contains(seg.id)) continue;
            const take = if (seg.kind == .pause) null else s.activeTake(seg.id);
            switch (seg.kind) {
                .effect => {
                    const d = if (take) |t| t.duration else automaticDuration(s, seg, a) orelse script.EffectMarker.estimated_duration;
                    effects.append(a, .{ .seg = seg, .block_index = block.index, .block_title = block.title, .start = start, .duration = d, .status = status(s, seg, a), .take = take }) catch {};
                },
                .pause => {
                    const d = seg.pauseDuration orelse 3;
                    clips.append(a, .{ .seg = seg, .block_index = block.index, .block_title = block.title, .start = start, .duration = d, .status = .pause, .take = null }) catch {};
                    start += d;
                },
                .narration => {
                    const total = if (take) |t| t.duration else estimatedDuration(seg.text);
                    const stt = status(s, seg, a);
                    // Pausas dentro de este segmento (las que lo siguen con palabra), en orden de palabra.
                    var inner: std.ArrayList(script.Segment) = .empty;
                    for (segs[position + 1 ..]) |n| {
                        if (n.kind == .narration) break;
                        if (n.kind == .pause and n.afterWord != null and isEnabled(n)) inner.append(a, n) catch {};
                    }
                    std.mem.sort(script.Segment, inner.items, {}, struct {
                        fn lt(_: void, x: script.Segment, y: script.Segment) bool {
                            return (x.afterWord orelse 0) < (y.afterWord orelse 0);
                        }
                    }.lt);
                    const words = if (inner.items.len == 0) &[_]model.WordTiming{} else wordTimings(seg, take, total, a);
                    var cursor: f64 = 0;
                    var part: usize = 0;
                    for (inner.items) |pause| {
                        const w: usize = @intCast(@max(pause.afterWord orelse continue, 0));
                        if (w + 1 >= words.len) continue;
                        const cut = (words[w].end + words[w + 1].start) / 2;
                        if (!(cut > cursor + 0.05 and cut < total - 0.05)) continue;
                        clips.append(a, .{ .seg = seg, .block_index = block.index, .block_title = block.title, .start = start, .duration = cut - cursor, .status = stt, .take = take, .source_start = cursor, .part = part }) catch {};
                        start += cut - cursor;
                        cursor = cut;
                        part += 1;
                        const d = pause.pauseDuration orelse 3;
                        clips.append(a, .{ .seg = pause, .block_index = block.index, .block_title = block.title, .start = start, .duration = d, .status = .pause, .take = null }) catch {};
                        start += d;
                        placed_inside.put(a, pause.id, {}) catch {};
                    }
                    clips.append(a, .{ .seg = seg, .block_index = block.index, .block_title = block.title, .start = start, .duration = total - cursor, .status = stt, .take = take, .source_start = cursor, .part = part }) catch {};
                    start += total - cursor;
                },
            }
        }
    }
    return .{ .clips = clips.items, .effects = effects.items, .layer = layerClips(s, clips.items, a) };
}

/// Coloca cada efecto de la capa en el momento exacto de su palabra (o de su pausa).
fn layerClips(s: *model.Story, clips: []const Clip, a: Allocator) []Clip {
    var result: std.ArrayList(Clip) = .empty;
    for (s.soundLayer) |cue| {
        var block_index: i64 = 0;
        var block_title: []const u8 = "";
        var start: f64 = 0;
        var found = false;
        // ¿Pausa?
        for (clips) |c| if (c.seg.kind == .pause and std.mem.eql(u8, c.seg.id, cue.anchorId)) {
            block_index = c.block_index;
            block_title = c.block_title;
            start = c.start + cue.offset;
            found = true;
            break;
        };
        if (!found) {
            // ¿Voz? (puede estar partida en trozos)
            var parts: std.ArrayList(Clip) = .empty;
            for (clips) |c| if (c.seg.kind != .pause and std.mem.eql(u8, c.seg.id, cue.anchorId)) parts.append(a, c) catch {};
            if (parts.items.len == 0) continue; // pausa desactivada o segmento que ya no existe
            const first = parts.items[0];
            block_index = first.block_index;
            block_title = first.block_title;
            const words = wordsOf(first, a);
            var take_time: f64 = 0;
            if (cue.wordIndex) |wi| if (wi >= 0 and @as(usize, @intCast(wi)) < words.len) {
                take_time = words[@intCast(wi)].start;
            };
            take_time += cue.offset;
            start = timelineTime(take_time, parts.items);
        }
        var block_end: f64 = start;
        for (clips) |c| if (c.block_index == block_index) {
            block_end = c.start + c.duration;
        };
        const seg = cue.segment(a) catch continue;
        const take = s.activeTake(cue.id);
        start = @max(0, start);
        const d = if (cue.isAmbient()) @max(block_end - start, 1) else if (take) |t| t.duration else cue.duration orelse script.EffectMarker.estimated_duration;
        result.append(a, .{
            .seg = seg,
            .block_index = block_index,
            .block_title = block_title,
            .start = start,
            .duration = d,
            .status = status(s, seg, a),
            .take = take,
            .volume = cue.volume * (if (cue.isAmbient()) ambienceVolume() else layerVolume()),
            .title = cue.label,
            .is_layer = true,
            .loops = cue.isAmbient(),
        }) catch {};
    }
    std.mem.sort(Clip, result.items, {}, struct {
        fn lt(_: void, x: Clip, y: Clip) bool {
            return x.start < y.start;
        }
    }.lt);
    return result.items;
}

/// Momento en la línea de tiempo de un instante de la toma (que puede estar partida por pausas).
fn timelineTime(take_time: f64, parts: []const Clip) f64 {
    for (parts) |p| if (take_time < p.source_start + p.duration) return p.start + (take_time - p.source_start);
    if (parts.len == 0) return take_time;
    const last = parts[parts.len - 1];
    return last.start + (take_time - last.source_start);
}

/// Los efectos que suenan: los del guion (si se muestran) y la capa (si está activada).
pub fn audibleEffects(l: Layout, a: Allocator) []Clip {
    var list: std.ArrayList(Clip) = .empty;
    if (showsEffects()) list.appendSlice(a, l.effects) catch {};
    if (showsLayer()) list.appendSlice(a, l.layer) catch {};
    std.mem.sort(Clip, list.items, {}, struct {
        fn lt(_: void, x: Clip, y: Clip) bool {
            return x.start < y.start;
        }
    }.lt);
    return list.items;
}

pub const Counts = struct { voice_total: usize = 0, voice_ready: usize = 0, effects_total: usize = 0, effects_ready: usize = 0, layer_ready: usize = 0, pending_voice: usize = 0, pending_effects: usize = 0, pending_layer: usize = 0 };

pub fn counts(s: *model.Story, a: Allocator) Counts {
    var c: Counts = .{};
    for (s.doc().blocks) |b| for (b.segments) |seg| switch (seg.kind) {
        .narration => {
            c.voice_total += 1;
            switch (status(s, seg, a)) {
                .ready => c.voice_ready += 1,
                .missing, .outdated => c.pending_voice += 1,
                else => {},
            }
        },
        .effect => {
            c.effects_total += 1;
            switch (status(s, seg, a)) {
                .ready => c.effects_ready += 1,
                .missing, .outdated => c.pending_effects += 1,
                else => {},
            }
        },
        .pause => {},
    };
    for (s.soundLayer) |cue| {
        const seg = cue.segment(a) catch continue;
        switch (status(s, seg, a)) {
            .ready => c.layer_ready += 1,
            .missing, .outdated => c.pending_layer += 1,
            else => {},
        }
    }
    return c;
}

// MARK: - Reproducción

/// Reproduce la línea de tiempo (voz + efectos) desde `time`.
pub fn play(time: f64) void {
    const s = story() orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa());
    defer arena.deinit();
    const a = arena.allocator();
    st.preview.stop();
    setOwned(&st.previewing, null);
    const l = layout(s, a);
    var files: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList(audio.Source) = .empty;
    for (l.clips) |c| {
        if (c.status != .ready and c.status != .outdated) continue;
        const t = c.take orelse continue;
        const path = store.audioPath(a, t.*) catch continue;
        sources.append(a, .{ .file = fileIndex(&files, a, path), .start = c.start, .source_start = c.source_start, .duration = c.duration }) catch {};
    }
    const effect_volume: f64 = eleven.EffectSettings.current(&app.state.prefs).volume;
    for (audibleEffects(l, a)) |c| {
        if (c.status != .ready and c.status != .outdated) continue;
        const t = c.take orelse continue;
        const path = store.audioPath(a, t.*) catch continue;
        sources.append(a, .{ .file = fileIndex(&files, a, path), .start = c.start, .duration = c.duration, .volume = @floatCast(effect_volume * c.volume), .loops = c.loops, .tail = !c.loops }) catch {};
    }
    st.player.play(files.items, sources.items, l.totalDuration(), time);
}

fn fileIndex(files: *std.ArrayList([]const u8), a: Allocator, path: []const u8) usize {
    for (files.items, 0..) |f, i| if (std.mem.eql(u8, f, path)) return i;
    files.append(a, path) catch {};
    return files.items.len - 1;
}

pub fn togglePlayback(total: f64) void {
    if (st.player.isPlaying()) {
        st.player.pause();
    } else {
        const t = st.player.currentTime();
        play(if (t >= total - 0.1) 0 else t);
    }
}

/// Clic en la línea de tiempo: selecciona el segmento y mueve el cabezal.
pub fn jump(c: Clip, fraction: f64, clips: []const Clip) void {
    select(c.seg.id);
    const time = c.start + c.duration * std.math.clamp(fraction, 0, 1);
    if (st.player.isPlaying()) {
        play(time);
    } else {
        st.player.seek(time);
        var seg_id: ?[]const u8 = c.seg.id;
        if (c.seg.kind == .effect) {
            seg_id = null;
            for (clips) |x| if (x.start <= time) {
                seg_id = x.seg.id;
            };
        }
        setOwned(&st.current_segment, seg_id);
    }
}

/// Reproduce desde ese segmento (o desde donde empieza ese efecto).
pub fn playSegment(id: []const u8) void {
    const s = story() orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const l = layout(s, a);
    for ([_][]Clip{ l.clips, l.effects, l.layer }) |list| for (list) |c| if (std.mem.eql(u8, c.id(a), id)) {
        select(id);
        play(c.start);
        return;
    };
}

/// Segmento bajo el cabezal (para resaltar la fila mientras suena).
pub fn currentSegmentId(l: Layout) ?[]const u8 {
    if (!st.player.isPlaying()) return st.current_segment;
    const t = st.player.currentTime();
    for (l.clips) |c| if (t >= c.start and t < c.start + c.duration) return c.seg.id;
    return null;
}

pub fn isPlayingSegment(l: Layout, id: []const u8) bool {
    if (!st.player.isPlaying()) return false;
    const cur = currentSegmentId(l) orelse return false;
    return std.mem.eql(u8, cur, id);
}

/// Escucha solo el efecto, sin la voz.
pub fn previewEffect(id: []const u8) void {
    if (isPreviewing(id)) {
        st.preview.stop();
        setOwned(&st.previewing, null);
        return;
    }
    const s = story() orelse return;
    const t = s.activeTake(id) orelse return;
    const path = store.audioPath(kitArena(), t.*) catch return;
    st.player.pause();
    select(id);
    setOwned(&st.previewing, id);
    st.preview.play(&.{path}, &.{.{ .file = 0, .start = 0, .duration = t.duration, .tail = true }}, t.duration, 0);
}

pub fn isPreviewing(id: []const u8) bool {
    const p = st.previewing orelse return false;
    return std.mem.eql(u8, p, id) and st.preview.isPlaying();
}

fn kitArena() Allocator {
    return dvui.currentWindow().arena();
}

// MARK: - Generación

/// Genera la voz (o el efecto) de un segmento en otro hilo.
pub fn generate(seg: script.Segment) void {
    if (seg.kind == .pause or isGenerating(seg.id)) return;
    const s = story() orelse return;
    const prefs = &app.state.prefs;
    setError(seg.id, null);
    const token = jobs.Token.create();
    st.generating.append(gpa(), .{ .id = gpa().dupe(u8, seg.id) catch return, .token = token }) catch return;

    const arena = gpa().create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(gpa());
    const a = arena.allocator();
    const settings = eleven.Settings.current(a, prefs) catch return;
    const fx = eleven.EffectSettings.current(prefs);
    var job: GenJob = .{
        .arena = arena,
        .token = token.retain(),
        .story_id = a.dupe(u8, s.id) catch "",
        .segment_id = a.dupe(u8, seg.id) catch "",
        .key_text = a.dupe(u8, seg.generationKey(a) catch seg.text) catch "",
        .text = a.dupe(u8, seg.text) catch "",
        .settings = settings,
        .effect = seg.kind == .effect,
        .influence = fx.prompt_influence,
    };
    if (job.effect) {
        const cue = s.findCue(seg.id);
        job.prompt = a.dupe(u8, if (cue) |c| c.prompt else seg.text) catch "";
        job.loop = if (cue) |c| c.isAmbient() else false;
        job.duration = automaticDuration(s, seg, a);
    }
    jobs.spawn(genWorker, .{job});
}

const GenJob = struct {
    arena: *std.heap.ArenaAllocator,
    token: *jobs.Token,
    story_id: []const u8,
    segment_id: []const u8,
    /// Con qué texto queda guardada la toma (`generationKey`).
    key_text: []const u8,
    text: []const u8,
    settings: eleven.Settings,
    effect: bool,
    prompt: []const u8 = "",
    loop: bool = false,
    duration: ?f64 = null,
    influence: f64 = 0.6,
};

fn genWorker(job: GenJob) void {
    const a = job.arena.allocator();
    defer {
        job.token.release();
        job.arena.deinit();
        gpa().destroy(job.arena);
    }
    var words: []model.WordTiming = &.{};
    const data: []u8 = blk: {
        if (job.effect) break :blk eleven.soundEffect(a, job.settings.api_key, job.prompt, job.duration, job.influence, job.loop) catch return fail(job);
        if (eleven.synthesizeWithTimestamps(a, job.settings.api_key, job.text, job.settings.voice_id, job.settings.model_id)) |r| {
            words = r.words;
            break :blk r.audio;
        } else |e| {
            if (e == error.Http and eleven.last_status != 401 and eleven.last_status != 403 and eleven.last_status != 0) {
                break :blk eleven.synthesize(a, job.settings.api_key, job.text, job.settings.voice_id, job.settings.model_id) catch return fail(job);
            }
            return fail(job);
        }
    };
    if (job.token.isCancelled()) return;
    const take_id = upperUUID(a) catch return;
    const path = std.fmt.allocPrint(a, "{s}{c}{s}.mp3", .{ store.subdir(a, "Audio") catch return, std.fs.path.sep, take_id }) catch return;
    store.writeFileAtomic(path, data) catch {
        jobs.post(Failed, .{ .token = job.token.retain(), .id = jobs.dupe(job.segment_id), .message = jobs.dupe("No se pudo guardar el audio.") });
        return;
    };
    const pcm = audio.decode(a, data) catch {
        jobs.post(Failed, .{ .token = job.token.retain(), .id = jobs.dupe(job.segment_id), .message = jobs.dupe("ElevenLabs devolvió un audio que no se pudo leer.") });
        return;
    };
    const an = audio.analyze(a, pcm) catch return;
    var r: Generated = .{
        .token = job.token.retain(),
        .story_id = jobs.dupe(job.story_id),
        .segment_id = jobs.dupe(job.segment_id),
        .take_id = jobs.dupe(take_id),
        .text = jobs.dupe(job.key_text),
        .duration = an.duration,
        .peaks = gpa().dupe(f32, an.peaks) catch &.{},
        .model_id = jobs.dupe(if (job.effect) eleven.effect_model else job.settings.model_id),
        .voice_id = jobs.dupe(if (job.effect) "" else job.settings.voice_id),
        .path = jobs.dupe(path),
    };
    r.words = gpa().alloc(model.WordTiming, words.len) catch &.{};
    for (r.words, 0..) |*w, i| w.* = .{ .text = jobs.dupe(words[i].text), .start = words[i].start, .end = words[i].end };
    jobs.post(Generated, r);
}

fn fail(job: GenJob) void {
    if (job.token.isCancelled()) return;
    const msg = if (eleven.last_error_len > 0) eleven.errorMessage() else "No se pudo generar el audio.";
    jobs.post(Failed, .{ .token = job.token.retain(), .id = jobs.dupe(job.segment_id), .message = jobs.dupe(msg) });
}

/// UUID en mayúsculas (como los nombres de archivo de la app Swift).
fn upperUUID(a: Allocator) ![]u8 {
    const u = try model.newUUID(a);
    const out = try a.dupe(u8, u);
    for (out) |*c| c.* = std.ascii.toUpper(c.*);
    return out;
}

/// Termina una generación (bien o mal). Devuelve false si ya no se esperaba (pausada o cancelada).
fn finishGeneration(token: *jobs.Token, id: []const u8) bool {
    for (st.generating.items, 0..) |g, i| if (g.token == token) {
        _ = st.generating.orderedRemove(i);
        gpa().free(g.id);
        g.token.release();
        if (st.batch) |*b| if (b.inflight > 0) {
            b.inflight -= 1;
            b.done += 1;
        };
        _ = id;
        return !token.isCancelled();
    };
    return false;
}

const Generated = struct {
    token: *jobs.Token,
    story_id: []u8,
    segment_id: []u8,
    take_id: []u8,
    text: []u8,
    duration: f64,
    peaks: []f32,
    model_id: []u8,
    voice_id: []u8,
    path: []u8,
    words: []model.WordTiming = &.{},

    pub fn apply(r: *Generated) void {
        const wanted = finishGeneration(r.token, r.segment_id);
        const lib = app.state.library();
        const s = lib.findStory(r.story_id) orelse {
            store.deleteFile(r.path);
            return;
        };
        if (!wanted) {
            store.deleteFile(r.path);
            return;
        }
        const a = app.state.alloc();
        for (s.takes) |*t| if (std.mem.eql(u8, t.segmentId, r.segment_id)) {
            t.isActive = false;
        };
        var take: model.Take = .{
            .takeID = a.dupe(u8, r.take_id) catch return,
            .segmentId = a.dupe(u8, r.segment_id) catch return,
            .text = a.dupe(u8, r.text) catch return,
            .createdAt = model.now(),
            .duration = r.duration,
            .peaks = a.dupe(f32, r.peaks) catch &.{},
            .modelId = a.dupe(u8, r.model_id) catch "",
            .voiceId = a.dupe(u8, r.voice_id) catch "",
            .isActive = true,
        };
        if (r.words.len > 0) {
            const texts = a.alloc([]const u8, r.words.len) catch return;
            const starts = a.alloc(f64, r.words.len) catch return;
            const ends = a.alloc(f64, r.words.len) catch return;
            for (r.words, 0..) |w, i| {
                texts[i] = a.dupe(u8, w.text) catch "";
                starts[i] = w.start;
                ends[i] = w.end;
            }
            take.wordTexts = texts;
            take.wordStarts = starts;
            take.wordEnds = ends;
        }
        s.takes = model.appended(model.Take, a, s.takes, take) catch return;
        if (lib.projectOf(r.story_id)) |p| p.updatedAt = model.now();
        app.state.changed();
    }

    pub fn deinit(r: *Generated) void {
        const g = gpa();
        r.token.release();
        g.free(r.story_id);
        g.free(r.segment_id);
        g.free(r.take_id);
        g.free(r.text);
        g.free(r.peaks);
        g.free(r.model_id);
        g.free(r.voice_id);
        g.free(r.path);
        for (r.words) |w| g.free(w.text);
        g.free(r.words);
    }
};

const Failed = struct {
    token: *jobs.Token,
    id: []u8,
    message: []u8,

    pub fn apply(f: *Failed) void {
        if (!finishGeneration(f.token, f.id)) return;
        setError(f.id, f.message);
        // Si falla la configuración (key/voz), no tiene sentido seguir con el lote.
        if (std.mem.indexOf(u8, f.message, "API key") != null or std.mem.indexOf(u8, f.message, "Voice ID") != null) {
            if (st.batch) |*b| clearQueue(b);
        }
    }

    pub fn deinit(f: *Failed) void {
        f.token.release();
        gpa().free(f.id);
        gpa().free(f.message);
    }
};

// MARK: - Lotes

/// Genera uno tras otro (la capa, de 4 en 4) lo que falta o cambió.
pub fn generatePending(kind: BatchKind) void {
    if (st.batch != null) return;
    const s = story() orelse return;
    const a = kitArena();
    var b: Batch = .{ .kind = kind, .done = 0, .total = 0 };
    switch (kind) {
        .voice, .effects => for (s.doc().blocks) |blk| for (blk.segments) |seg| {
            const want: script.Kind = if (kind == .voice) .narration else .effect;
            if (seg.kind != want) continue;
            const stt = status(s, seg, a);
            if (stt == .missing or stt == .outdated) b.queue.append(gpa(), gpa().dupe(u8, seg.id) catch continue) catch {};
        },
        .layer => {},
    }
    startBatch(b);
}

/// Lote de la capa (todo o los ids dados).
pub fn generatePendingLayer(only: ?[]const []const u8) void {
    if (st.batch != null) return;
    const s = story() orelse return;
    const a = kitArena();
    var b: Batch = .{ .kind = .layer, .done = 0, .total = 0 };
    for (s.soundLayer) |cue| {
        if (only) |ids| {
            var inside = false;
            for (ids) |x| if (std.mem.eql(u8, x, cue.id)) {
                inside = true;
            };
            if (!inside) continue;
        }
        const seg = cue.segment(a) catch continue;
        const stt = status(s, seg, a);
        if (stt == .missing or stt == .outdated) b.queue.append(gpa(), gpa().dupe(u8, cue.id) catch continue) catch {};
    }
    startBatch(b);
}

fn startBatch(b_in: Batch) void {
    var b = b_in;
    if (b.queue.items.len == 0) {
        b.queue.deinit(gpa());
        return;
    }
    b.total = b.queue.items.len;
    st.paused_batch = null;
    st.is_pausing = false;
    st.batch = b;
}

fn clearQueue(b: *Batch) void {
    for (b.queue.items) |x| gpa().free(x);
    b.queue.clearRetainingCapacity();
}

/// Avanza el lote (una vez por fotograma): lanza lo siguiente y lo da por terminado.
pub fn tick() void {
    const b = &(st.batch orelse return);
    _ = b;
    var batch = &st.batch.?;
    const s = story() orelse {
        finishBatch();
        return;
    };
    const limit: usize = if (batch.kind == .layer) 4 else 1;
    if (st.is_pausing) {
        if (batch.inflight == 0) {
            st.paused_batch = batch.kind;
            finishBatch();
        }
        return;
    }
    while (batch.inflight < limit and batch.queue.items.len > 0) {
        const id = batch.queue.orderedRemove(0);
        defer gpa().free(id);
        const seg: ?script.Segment = if (batch.kind == .layer)
            (if (s.findCue(id)) |c| c.segment(kitArena()) catch null else null)
        else
            (if (s.doc().findSegment(id)) |x| x.* else null);
        if (seg) |x| {
            generate(x);
            if (isGenerating(x.id)) batch.inflight += 1 else batch.done += 1;
        } else batch.done += 1;
    }
    if (batch.queue.items.len == 0 and batch.inflight == 0) finishBatch();
}

fn finishBatch() void {
    if (st.batch) |*b| {
        clearQueue(b);
        b.queue.deinit(gpa());
    }
    st.batch = null;
    st.is_pausing = false;
}

/// Pausa: termina lo que está en marcha y se detiene. Se reanuda con `resumeBatch`.
pub fn pauseBatch() void {
    if (st.batch == null) return;
    st.is_pausing = true;
}

/// Detiene ya (lo que se estaba generando se pierde).
pub fn cancelBatch() void {
    if (st.batch) |*b| {
        clearQueue(b);
        // Las generaciones del lote en marcha se descartan.
        while (st.generating.pop()) |g| {
            g.token.cancel();
            g.token.release();
            gpa().free(g.id);
        }
    }
    finishBatch();
    st.paused_batch = null;
}

pub fn resumeBatch() void {
    const k = st.paused_batch orelse return;
    switch (k) {
        .voice => generatePending(.voice),
        .effects => generatePending(.effects),
        .layer => generatePendingLayer(null),
    }
}

// MARK: - Versiones y texto

pub fn activate(take: *model.Take) void {
    const s = story() orelse return;
    for (s.takes) |*t| if (std.mem.eql(u8, t.segmentId, take.segmentId)) {
        t.isActive = (t == take);
    };
    st.player.stop();
    app.state.changed();
}

pub fn deleteTake(take: *model.Take) void {
    const s = story() orelse return;
    const a = app.state.alloc();
    const was_active = take.isActive;
    const seg_id = a.dupe(u8, take.segmentId) catch return;
    if (store.audioPath(kitArena(), take.*)) |p| store.deleteFile(p) else |_| {}
    for (s.takes, 0..) |*t, i| if (t == take) {
        s.takes = model.removedAt(model.Take, a, s.takes, i) catch return;
        break;
    };
    if (was_active) {
        var latest: ?*model.Take = null;
        for (s.takes) |*t| if (std.mem.eql(u8, t.segmentId, seg_id)) {
            if (latest == null or t.createdAt >= latest.?.createdAt) latest = t;
        };
        if (latest) |l| activate(l);
    }
    st.player.stop();
    app.state.changed();
}

pub fn deleteTakes(s: *model.Story, id: []const u8) void {
    deleteTakesOf(s, id);
}

fn deleteTakesOf(s: *model.Story, id: []const u8) void {
    const a = app.state.alloc();
    var keep: std.ArrayList(model.Take) = .empty;
    for (s.takes) |t| {
        if (std.mem.eql(u8, t.segmentId, id)) {
            if (store.audioPath(kitArena(), t)) |p| store.deleteFile(p) else |_| {}
        } else keep.append(a, t) catch {};
    }
    s.takes = keep.items;
}

pub fn updatePause(id: []const u8, duration: f64, note: []const u8, is_question: bool) void {
    const s = story() orelse return;
    st.player.stop();
    s.doc().updatePause(app.state.alloc(), id, duration, note, is_question) catch {};
    app.state.changed();
}

pub fn updateEffect(id: []const u8, prompt: []const u8, duration: ?f64) void {
    const s = story() orelse return;
    st.player.stop();
    s.doc().updateEffect(app.state.alloc(), id, prompt, duration) catch {};
    app.state.changed();
}

/// Añade un efecto justo antes de ese segmento (si es una pausa, suena durante el silencio).
pub fn addEffect(before: []const u8, prompt: []const u8, duration: ?f64) void {
    const s = story() orelse return;
    st.player.stop();
    const id = (s.doc().insertEffect(app.state.alloc(), before, prompt, duration) catch null) orelse return;
    app.state.prefs.setBool("studio.showsEffects", true);
    select(id);
    setOwned(&st.editing_effect, id);
    app.state.changed();
}

/// Quita el efecto del guion y borra sus audios.
pub fn removeEffect(id: []const u8) void {
    const s = story() orelse return;
    st.player.stop();
    st.preview.stop();
    deleteTakesOf(s, id);
    s.doc().removeSegment(app.state.alloc(), id) catch {};
    setError(id, null);
    app.state.changed();
}

pub fn updateText(id: []const u8, new_text: []const u8) void {
    const s = story() orelse return;
    s.doc().updateSegmentText(app.state.alloc(), id, new_text) catch {};
    app.state.changed();
}

// MARK: - Capa de sonido (edición a mano)

pub fn updateCue(cue: model.LayerCue) void {
    const s = story() orelse return;
    st.player.stop();
    for (s.soundLayer) |*c| if (std.mem.eql(u8, c.id, cue.id)) {
        c.* = cue;
    };
    app.state.changed();
}

pub fn removeCue(id: []const u8) void {
    const s = story() orelse return;
    st.player.stop();
    st.preview.stop();
    deleteTakesOf(s, id);
    for (s.soundLayer, 0..) |c, i| if (std.mem.eql(u8, c.id, id)) {
        s.soundLayer = model.removedAt(model.LayerCue, app.state.alloc(), s.soundLayer, i) catch return;
        break;
    };
    setError(id, null);
    app.state.changed();
}

/// Añade un efecto vacío a la capa en esa palabra (para escribirlo a mano).
pub fn addCue(anchor_id: []const u8, word_index: ?i64) []const u8 {
    const s = story() orelse return "";
    const a = app.state.alloc();
    const cue: model.LayerCue = .{
        .id = model.LayerCue.newId(a) catch return "",
        .anchorId = a.dupe(u8, anchor_id) catch return "",
        .wordIndex = word_index,
        .offset = 0,
        .duration = 1.5,
        .volume = 0.6,
        .label = "Nuevo sonido",
        .prompt = "",
    };
    s.soundLayer = model.appended(model.LayerCue, a, s.soundLayer, cue) catch return "";
    app.state.prefs.setBool("studio.showsLayer", true);
    select(cue.id);
    app.state.changed();
    return cue.id;
}

pub fn clearLayer() void {
    const s = story() orelse return;
    st.player.stop();
    for (s.soundLayer) |c| deleteTakesOf(s, c.id);
    s.soundLayer = &.{};
    app.state.changed();
}

/// Efectos de la capa de un bloque.
pub fn cuesInBlock(s: *model.Story, b: script.Block, a: Allocator) []model.LayerCue {
    var list: std.ArrayList(model.LayerCue) = .empty;
    for (s.soundLayer) |c| for (b.segments) |seg| if (std.mem.eql(u8, seg.id, c.anchorId)) {
        list.append(a, c) catch {};
        break;
    };
    return list.items;
}
