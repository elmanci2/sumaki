//! La IA dirige el sonido, bloque a bloque, con el tiempo exacto de cada palabra:
//! biblia de la escena (una vez) → director → revisor → mezclador → redactor de prompts.
//! SoundLayerPlanner.swift, SoundPipeline.swift y la parte de AudioStudio.swift que los usa.
//! Los bloques que faltan se guardan en `layerQueue`: se puede pausar, cerrar la app y reanudar.
const std = @import("std");
const jobs = @import("../jobs.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const store = @import("../core/store.zig");
const ai = @import("../services/ai.zig");
const elevenlabs = @import("../services/elevenlabs.zig");
const studio = @import("studio.zig");

const Allocator = std.mem.Allocator;
const PausePlan = script.Document.PausePlan;
const LayerCue = model.LayerCue;
const WordTiming = model.WordTiming;
const EffectMarker = script.EffectMarker;
const PauseMarker = script.PauseMarker;

// MARK: - Ajustes (Ajustes → Efectos)

pub const provider_key = "soundLayer.provider";
pub const directs_pauses_key = "soundLayer.directsPauses";
pub const review_key = "soundLayer.review";

pub fn reviews() bool {
    return app.state.prefs.boolean(review_key, true);
}

pub fn provider() ai.Provider {
    return ai.Provider.fromString(app.state.prefs.str(provider_key, "")) orelse .gemini;
}

pub fn directsPauses() bool {
    return app.state.prefs.boolean(directs_pauses_key, true);
}

/// Una capa densa necesita respuestas largas.
fn aiSettings(a: Allocator) !ai.Settings {
    var s = try ai.Settings.forProvider(a, &app.state.prefs, provider());
    switch (s.provider) {
        .gemini, .claude => s.max_tokens = @max(s.max_tokens, 32000),
        .openAI => s.max_tokens = @max(s.max_tokens, 16000),
        .ollama => {},
    }
    s.temperature = @min(s.temperature, 0.7);
    return s;
}

// MARK: - Estado (hilo de la interfaz)

pub const Running = struct {
    story_id: []u8,
    token: *jobs.Token,
    progress: ?[]u8 = null,
    block: ?i64 = null,
};

pub var running: ?Running = null;
pub var error_message: ?[]u8 = null;
pub var notes: std.ArrayList([]u8) = .empty;

pub fn isCreating() bool {
    return running != null;
}

pub fn progressText() ?[]const u8 {
    const r = running orelse return null;
    return r.progress;
}

pub fn currentBlock() ?i64 {
    const r = running orelse return null;
    return r.block;
}

/// Dirección en pausa: bloques que faltan.
pub fn pausedBlocks(s: *model.Story) []const i64 {
    return if (running == null) s.layerQueue else &.{};
}

fn setError(msg: ?[]const u8) void {
    if (error_message) |e| jobs.allocator().free(e);
    error_message = if (msg) |m| jobs.dupe(m) else null;
}

fn clearNotes() void {
    for (notes.items) |n| jobs.allocator().free(n);
    notes.clearRetainingCapacity();
}

fn addNote(n: []const u8) void {
    notes.append(jobs.allocator(), jobs.dupe(n)) catch {};
}

/// `blocks` = solo esos bloques (rehacer); `null` = todo el guion. Sustituye el sonido de esos bloques.
pub fn create(blocks: ?[]const i64) void {
    if (running != null) return;
    const s = studio.story() orelse return;
    clearNotes();
    const a = app.state.alloc();
    var queue: std.ArrayList(i64) = .empty;
    for (s.doc().blocks) |b| {
        if (blocks) |only| {
            if (std.mem.indexOfScalar(i64, only, b.index) == null) continue;
        }
        queue.append(a, b.index) catch return;
    }
    s.layerQueue = queue.items;
    app.state.changed();
    run(s, blocks == null or s.soundBible.len == 0);
}

/// Sigue dirigiendo desde el bloque donde se pausó.
pub fn resumeQueue() void {
    if (running != null) return;
    const s = studio.story() orelse return;
    if (s.layerQueue.len == 0) return;
    run(s, s.soundBible.len == 0);
}

/// Pausa: corta ya; el bloque a medias se vuelve a dirigir al reanudar.
pub fn pause() void {
    const r = running orelse return;
    r.token.cancel();
    finish();
}

/// Detener del todo: se olvida lo que faltaba.
pub fn cancel() void {
    pause();
    const s = studio.story() orelse return;
    s.layerQueue = &.{};
    app.state.changed();
}

fn finish() void {
    const r = running orelse return;
    const g = jobs.allocator();
    g.free(r.story_id);
    if (r.progress) |p| g.free(p);
    r.token.release();
    running = null;
}

fn current(token: *jobs.Token) bool {
    const r = running orelse return false;
    return r.token == token and !token.isCancelled();
}

// MARK: - Entrada de la IA

/// Lo que la IA ve de un bloque: la voz con el tiempo de cada palabra (y las pausas, si no las dirige ella).
pub const Item = union(enum) {
    voice: struct { id: []const u8, text: []const u8, words: []const WordTiming },
    pause: struct { id: []const u8, duration: f64, note: []const u8 },
};

pub const BlockInput = struct {
    index: i64,
    title: []const u8,
    summary: []const u8,
    items: []const Item,
    directs_pauses: bool,
};

pub const Direction = struct {
    pauses: []const PausePlan = &.{},
    cues: []const LayerCue = &.{},
};

/// Voz de un segmento tal como la ve el hilo: la toma activa y sus palabras (si ya están alineadas).
const VoiceSource = struct {
    seg_id: []const u8,
    seg_text: []const u8,
    take_id: []const u8,
    take_text: []const u8,
    audio_path: []const u8,
    duration: f64,
    words: []const WordTiming,
};

const PauseSource = struct { id: []const u8, duration: f64, note: []const u8 };

const Source = union(enum) { voice: VoiceSource, pause: PauseSource };

const BlockSource = struct {
    index: i64,
    title: []const u8,
    summary: []const u8,
    segment_ids: []const []const u8,
    items: []const Source,
};

fn run(s: *model.Story, makes_bible: bool) void {
    const g = jobs.allocator();
    studio.st.player.stop();
    setError(null);

    const arena = g.create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(g);
    const a = arena.allocator();
    const doc = s.doc().clone(a) catch return;
    const directs = directsPauses();
    var blocks: std.ArrayList(BlockSource) = .empty;
    for (doc.blocks) |b| {
        if (std.mem.indexOfScalar(i64, s.layerQueue, b.index) == null) continue;
        var items: std.ArrayList(Source) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        for (b.segments) |seg| {
            ids.append(a, seg.id) catch return;
            switch (seg.kind) {
                .effect => {},
                .pause => if (studio.isEnabled(seg)) items.append(a, .{ .pause = .{ .id = seg.id, .duration = seg.pauseDuration orelse 3, .note = seg.text } }) catch return,
                .narration => {
                    const take = s.activeTake(seg.id) orelse continue; // sin voz no hay tiempos
                    const words = a.alloc(WordTiming, take.wordCount()) catch return;
                    for (words, 0..) |*w, i| {
                        const src = take.word(i);
                        w.* = .{ .text = a.dupe(u8, src.text) catch return, .start = src.start, .end = src.end };
                    }
                    items.append(a, .{ .voice = .{
                        .seg_id = seg.id,
                        .seg_text = seg.text,
                        .take_id = a.dupe(u8, take.takeID) catch return,
                        .take_text = a.dupe(u8, take.text) catch return,
                        .audio_path = store.audioPath(a, take.*) catch "",
                        .duration = take.duration,
                        .words = words,
                    } }) catch return;
                },
            }
        }
        blocks.append(a, .{ .index = b.index, .title = b.title, .summary = b.summary, .segment_ids = ids.items, .items = items.items }) catch return;
    }
    const settings = aiSettings(a) catch return;
    const eleven = elevenlabs.Settings.current(a, &app.state.prefs) catch return;

    const token = jobs.Token.create();
    running = .{ .story_id = jobs.dupe(s.id), .token = token };
    jobs.spawn(worker, .{Job{
        .arena = arena,
        .story_id = a.dupe(u8, s.id) catch "",
        .title = doc.title,
        .synopsis = doc.synopsis,
        .doc = doc,
        .bible = a.dupe(u8, s.soundBible) catch "",
        .makes_bible = makes_bible,
        .blocks = blocks.items,
        .settings = settings,
        .reviews = reviews(),
        .directs_pauses = directs,
        .eleven_key = eleven.api_key,
        .token = token.retain(),
    }});
}

const Job = struct {
    arena: *std.heap.ArenaAllocator,
    story_id: []const u8,
    title: []const u8,
    synopsis: []const u8,
    doc: script.Document,
    bible: []const u8,
    makes_bible: bool,
    blocks: []const BlockSource,
    settings: ai.Settings,
    reviews: bool,
    directs_pauses: bool,
    eleven_key: []const u8,
    token: *jobs.Token,
};

// MARK: - Hilo

fn worker(job_in: Job) void {
    var job = job_in;
    defer {
        jobs.post(Finished, .{ .token = job.token.retain() });
        job.token.release();
        job.arena.deinit();
        jobs.allocator().destroy(job.arena);
    }
    work(&job) catch {};
}

fn progress(job: *Job, block: ?i64, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const t = std.fmt.bufPrint(&buf, fmt, args) catch return;
    jobs.post(Progress, .{ .token = job.token.retain(), .text = jobs.dupe(t), .block = block });
}

fn note(job: *Job, comptime fmt: []const u8, args: anytype) void {
    const t = std.fmt.allocPrint(jobs.allocator(), fmt, args) catch return;
    jobs.post(Note, .{ .token = job.token.retain(), .text = t });
}

fn fail(job: *Job, comptime fmt: []const u8, args: anytype) void {
    const t = std.fmt.allocPrint(jobs.allocator(), fmt, args) catch return;
    jobs.post(Failed, .{ .token = job.token.retain(), .text = t });
}

fn work(job: *Job) !void {
    const a = job.arena.allocator();
    // Biblia de sonido: al dirigir todo el guion, o si aún no existe.
    if (job.makes_bible) {
        progress(job, null, "Biblia de la escena · leyendo todo el guion…", .{});
        if (bible(a, job.doc, job.settings)) |text| {
            if (job.token.isCancelled()) return;
            job.bible = text;
            jobs.post(Bible, .{ .token = job.token.retain(), .story_id = jobs.dupe(job.story_id), .text = jobs.dupe(text) });
        } else |_| {
            if (job.token.isCancelled()) return;
            const msg = ai.errorMessage();
            note(job, "No se pudo crear la biblia de la escena ({s}); se sigue sin ella.", .{msg});
            fail(job, "{s}", .{msg});
            return;
        }
    }

    for (job.blocks, 0..) |b, n| {
        if (job.token.isCancelled()) return;
        var sb: [96]u8 = undefined;
        const step = std.fmt.bufPrint(&sb, "Bloque {d} ({d} de {d})", .{ b.index, n + 1, job.blocks.len }) catch "Bloque";
        progress(job, b.index, "{s} · sincronizando palabras…", .{step});

        // Memoria del bloque: viaja con el resultado y se libera al aplicarlo.
        const ba = jobs.allocator().create(std.heap.ArenaAllocator) catch return;
        ba.* = .init(jobs.allocator());
        var handed = false;
        defer if (!handed) {
            ba.deinit();
            jobs.allocator().destroy(ba);
        };
        const bal = ba.allocator();
        const input = try blockInput(job, bal, b);
        var has_voice = false;
        for (input.items) |it| if (it == .voice) {
            has_voice = true;
        };
        if (!has_voice) {
            note(job, "{s}: sin voz generada, se salta.", .{step});
            jobs.post(BlockDone, .{ .token = job.token.retain(), .arena = null, .story_id = jobs.dupe(job.story_id), .index = b.index, .segment_ids = &.{}, .direction = null, .directs_pauses = job.directs_pauses });
            continue;
        }
        const result = runPipeline(bal, job, input, step) catch |e| {
            if (job.token.isCancelled()) return;
            if (e == error.Unreadable or e == error.Truncated) {
                fail(job, "{s}: {s}", .{ step, plan_error });
                continue;
            }
            fail(job, "{s}: {s}", .{ step, ai.errorMessage() });
            return;
        };
        if (job.token.isCancelled()) return;
        for (result.notes) |t| note(job, "{s}: {s}", .{ step, t });
        const seg_ids = try bal.alloc([]const u8, b.segment_ids.len);
        for (b.segment_ids, 0..) |x, i| seg_ids[i] = try bal.dupe(u8, x);
        handed = true;
        jobs.post(BlockDone, .{
            .token = job.token.retain(),
            .arena = ba,
            .story_id = jobs.dupe(job.story_id),
            .index = b.index,
            .segment_ids = seg_ids,
            .direction = result.direction,
            .directs_pauses = job.directs_pauses,
        });
    }
}

/// Voz del bloque con el tiempo de cada palabra. Alinea (ElevenLabs) las tomas que aún no lo están.
fn blockInput(job: *Job, a: Allocator, b: BlockSource) !BlockInput {
    var items: std.ArrayList(Item) = .empty;
    for (b.items) |src| switch (src) {
        .pause => |p| try items.append(a, .{ .pause = .{ .id = p.id, .duration = p.duration, .note = p.note } }),
        .voice => |v| {
            var words = v.words;
            if (words.len == 0 and job.eleven_key.len > 0) aligned: {
                const audio = store.readFile(a, v.audio_path, 64 << 20) catch break :aligned;
                const plain = model.plainWords(a, v.take_text) catch break :aligned;
                const txt = std.mem.join(a, " ", plain) catch break :aligned;
                const got = elevenlabs.forcedAlignment(a, job.eleven_key, audio, txt) catch break :aligned;
                if (got.len == 0) break :aligned;
                words = got;
                jobs.post(Aligned, Aligned.make(job.token.retain(), job.story_id, v.take_id, got));
            }
            if (words.len == 0) words = try model.estimatedWords(a, v.take_text, v.duration);
            try items.append(a, .{ .voice = .{ .id = v.seg_id, .text = v.seg_text, .words = words } });
        },
    };
    return .{ .index = b.index, .title = b.title, .summary = b.summary, .items = items.items, .directs_pauses = job.directs_pauses };
}

// MARK: - Biblia de sonido (una vez por guion)

const bible_system =
    \\Eres el supervisor de sonido de una producción de ASMR roleplay. Lee el guion completo y escribe la BIBLIA DE SONIDO: la referencia que seguirán los artistas de foley para que todo suene coherente y real de principio a fin.
    \\Deduce todo lo que el texto diga o dé a entender, y decide con buen criterio lo que no diga (de forma coherente con la historia):
    \\- Lugar o lugares (por bloque si cambian): tipo de habitación, tamaño, acústica (seca, reverberante), suelo (madera, moqueta, baldosa…), muebles y sus materiales (cama de madera con muelles, sofá de cuero…), ventanas, exterior (lluvia, calle, bosque…).
    \\- El personaje: calzado (o descalzo), ropa y sus tejidos (vaqueros, falda de algodón, delantal, chaqueta de cuero…), accesorios que suenen (pulseras, llaves, bolso…), pelo largo o corto.
    \\- Objetos que maneja y su material (taza de cerámica, cepillo de madera, bote de crema de cristal…).
    \\- Dónde está el oyente (tumbado en la cama, sentado…) y a qué distancia suele estar el personaje (al oído, a un metro…), y cómo se mueve por el espacio.
    \\- Ambiente de fondo de cada lugar (tono de la habitación, reloj, lluvia, chimenea…).
    \\Escribe en español, en listas breves y concretas, con títulos por apartado. Sin JSON, sin introducción.
;

fn bible(a: Allocator, doc: script.Document, settings: ai.Settings) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    const w = t.writer(a);
    try w.print("Guion: {s}\nHistoria: {s}\n\n", .{ doc.title, doc.synopsis });
    for (doc.blocks) |b| {
        try w.print("BLOQUE {d}: {s}\n", .{ b.index, b.title });
        if (b.summary.len > 0) try w.print("({s})\n", .{b.summary});
        var first = true;
        for (b.segments) |s| if (s.kind == .narration) {
            if (!first) try w.writeByte('\n');
            first = false;
            try w.writeAll(s.text);
        };
        try w.writeAll("\n\n");
    }
    const r = try ai.complete(a, settings, bible_system, t.items);
    return std.mem.trim(u8, r.text, " \t\r\n");
}

// MARK: - Director (SoundLayerPlanner)

fn systemPrompt(a: Allocator, directs: bool) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\Eres un director de sonido y artista de foley de ASMR roleplay del más alto nivel. Recibes un fragmento de un guion ya grabado: lo que dice la voz, con el segundo exacto de cada palabra. El oyente tiene los ojos cerrados y el objetivo es una INMERSIÓN TOTAL: que sienta que está ahí, que lo vive.
        \\
        \\# La capa de sonido: todo lo que se oiría en la vida real
        \\En el mundo real casi todo suena. Si alguien se sienta a una mesa se oye: sus pasos al acercarse (según el suelo y el calzado), la silla que se arrastra, el crujido de la silla al recibir el peso, la ropa al sentarse (el roce del vaquero, la chaqueta), el bolso que deja sobre la mesa, la cremallera, las llaves dentro, el codo que se apoya en la madera… Cada una de esas cosas es un efecto PUNTUAL distinto, con su momento exacto, y juntos forman una mezcla rica, por capas.
        \\- SIN LÍMITE de efectos: pon todos los que la escena necesita para sonar real y fina. Es normal que un bloque tenga 30, 50 u 80 efectos. Ninguna acción física sin su sonido; ningún silencio vacío.
        \\- Deduce los detalles: el lugar, el suelo, los muebles, la ropa que lleva, los objetos que maneja, la distancia al oyente. Mantén la coherencia (si lleva tacones, sus pasos son de tacón).
        \\- Descompón cada acción en sus sonidos y encadénalos con desfases pequeños y naturales (0.05–0.6 s), solapándolos cuando ocurren a la vez.
        \\- Movimientos cercanos al oyente: roce de ropa y pelo muy cerca del micrófono, el colchón cuando se mueve, las manos.
        \\- AMBIENTE: además, 1 o 2 sonidos de ambiente por bloque con "ambient": true (la habitación de fondo, lluvia en la ventana, chimenea, calle lejana, el bosque…). Suenan en bucle, muy bajos, desde su palabra hasta el final del bloque. Si el lugar cambia, pon un ambiente nuevo en la palabra donde cambia.
        \\- Nada de música, voces, respiraciones, besos ni sonidos de boca (eso lo hace la voz).
        \\
        \\# Dónde va cada efecto
        \\- En la voz: "anchor" = id del segmento, "word" = índice de la palabra donde ocurre, "offset" = segundos desde el inicio de esa palabra (−0.5 a +5).
        \\- Lo que el personaje anuncia ("me siento a tu lado") suena justo en esas palabras o enseguida, mientras sigue hablando.
        \\- El personaje casi nunca narra lo que hace: deduce las acciones implícitas por el contexto (si dice "ya estoy aquí", llegó caminando; si se despide, se levanta) y ponles sonido igualmente.
        \\{s}
        \\
        \\# El prompt de cada efecto (para ElevenLabs, EN INGLÉS)
        \\- Muy concreto: objeto, material, acción exacta, textura, intensidad, ritmo y distancia ("very close to the microphone, intimate ASMR close-mic", "a few meters away"). UN solo sonido por efecto, aislado.
        \\- Termina los efectos puntuales con: "isolated sound, no music, no voices, no background noise". Los de ambiente, con: "seamless loop, no music, no voices".
        \\- "duration": lo que dura ese sonido (normalmente 0.3–4 s; más si de verdad es largo). Los de ambiente no la necesitan.
        \\- "volume": 0.1–1. Debajo de la voz más bajo (0.25–0.6) para no taparla; en las pausas más alto (0.5–1). Ambiente: 0.1–0.3.
        \\- "label": qué es, en español, de 2 a 6 palabras.
        \\
        \\# Formato de salida (obligatorio)
        \\Responde ÚNICAMENTE con un objeto JSON, sin texto antes ni después y sin markdown:
        \\{{"pausas":[{{"despues":"b1-s3","palabra":12,"segundos":5,"tipo":"accion","nota":"sirve el té"}}],
        \\ "sonidos":[{{"anchor":"b1-s2","word":4,"offset":0.1,"duration":1.2,"volume":0.5,"label":"silla que se arrastra","prompt":"...","ambient":false}}]}}
        \\Ordena los sonidos por momento.
    , .{if (directs) pause_rules_directed else pause_rules_fixed});
}

const pause_rules_directed =
    \\
    \\# Pausas: las decides tú (sustituyen a todas las del guion)
    \\Una pausa es un silencio de la voz. Va DESPUÉS de una palabra: "despues" = id del segmento de voz y "palabra" = índice de la última palabra antes del silencio (normalmente el final de una frase: la palabra con "." "…" "?"). Sin "palabra" = al final del segmento. La voz se corta ahí, suena el silencio y continúa.
    \\- Pon una pausa SOLO cuando el personaje hace una acción física que lleva tiempo y que se entiende por el contexto (servir el té, cepillar el pelo, sacar algo del bolso, acomodarse en la cama), para que se oiga la acción. Duración realista: 2–5 s algo rápido, 5–12 s algo más largo; más solo si es una acción continua (masaje, cepillado lento).
    \\- NUNCA en un momento emocional, de tensión, de confesión, ni justo antes de la frase importante: ahí el silencio es anticlimático. Si la acción ocurre mientras habla, NO hace falta pausa: suena debajo de la voz.
    \\- Colócala justo donde ocurre la acción: tras "Voy a servirte un té…", no varias frases después.
    \\- PREGUNTA ("tipo":"pregunta"): solo tras una pregunta directa al oyente (la palabra termina en "?") que espera su respuesta. 1.5–3 s, nunca más. Una pregunta retórica o seguida enseguida de más texto no lleva pausa.
    \\- Pocas: normalmente 0 a 3 por bloque. Ante la duda, sin pausa.
    \\- Llena las pausas de acción con los sonidos de la acción, repartidos a lo largo del silencio: "anchor":"pausa:<segmento>:<palabra>" (o "pausa:<segmento>" si va al final del segmento), "word": null, "offset" = segundos desde el inicio del silencio.
;

const pause_rules_fixed =
    \\- En una pausa ya existente: "anchor" = id de la pausa, "word" = null y "offset" = segundos desde el inicio del silencio. Reparte la acción a lo largo de la pausa. No crees pausas nuevas ("pausas": []).
;

fn writeTokens(w: anytype, words: []const WordTiming) !void {
    for (words, 0..) |wd, i| {
        if (i > 0) try w.writeByte(' ');
        try w.print("{d}:{s}@{d:.2}", .{ i, wd.text, wd.start });
    }
}

fn plannerPrompt(a: Allocator, b: BlockInput, title: []const u8, synopsis: []const u8, bible_text: []const u8) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    const w = t.writer(a);
    if (title.len > 0) try w.print("Guion: {s}\n", .{title});
    if (synopsis.len > 0) try w.print("Historia: {s}\n", .{synopsis});
    if (bible_text.len > 0) try w.print("\nBIBLIA DE SONIDO (respétala: lugar, materiales, ropa, objetos):\n{s}\n\n", .{bible_text});
    try w.print("Bloque {d}: {s}\n", .{ b.index, b.title });
    if (b.summary.len > 0) try w.print("Qué pasa: {s}\n", .{b.summary});
    try w.writeAll("\nSegmentos en orden (voz: índice:palabra@segundo de inicio dentro del segmento):\n");
    for (b.items) |it| switch (it) {
        .voice => |v| {
            const end = if (v.words.len > 0) v.words[v.words.len - 1].end else 0;
            try w.print("[{s}] VOZ ({d:.2} s): ", .{ v.id, end });
            try writeTokens(w, v.words);
            try w.writeByte('\n');
        },
        .pause => |p| if (!b.directs_pauses) try w.print("[{s}] PAUSA de {d:.2} s: {s}\n", .{ p.id, p.duration, p.note }),
    };
    try w.writeAll("\nDirige el sonido de este bloque. Solo el objeto JSON.");
    return t.items;
}

/// Mensaje del último error de lectura (formato inesperado o respuesta cortada).
threadlocal var plan_error_buf: [400]u8 = undefined;
threadlocal var plan_error: []const u8 = "";

fn setPlanError(comptime fmt: []const u8, args: anytype) void {
    plan_error = std.fmt.bufPrint(&plan_error_buf, fmt, args) catch "La IA no devolvió el sonido en el formato esperado.";
}

fn plan(a: Allocator, b: BlockInput, title: []const u8, synopsis: []const u8, bible_text: []const u8, settings: ai.Settings) !Direction {
    const r = try ai.complete(a, settings, try systemPrompt(a, b.directs_pauses), try plannerPrompt(a, b, title, synopsis, bible_text));
    return parse(a, r.text, b) catch |e| {
        if (r.truncated) {
            setPlanError("La respuesta de la IA se cortó (demasiados sonidos). Sube el máximo de tokens en Ajustes → AI Provider.", .{});
            return error.Truncated;
        }
        return e;
    };
}

fn utf8Prefix(s: []const u8, max_chars: usize) []const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < max_chars) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s[0..@min(i, s.len)];
}

fn intOf(v: ?std.json.Value) ?i64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(@round(f)),
        else => null,
    };
}

fn boolOf(v: ?std.json.Value) ?bool {
    const x = v orelse return null;
    return switch (x) {
        .bool => |b| b,
        else => null,
    };
}

/// Lee {pausas, sonidos} (o un array suelto de sonidos) y lo encaja en el bloque.
pub fn parse(a: Allocator, txt: []const u8, b: BlockInput) !Direction {
    var pausas: []const std.json.Value = &.{};
    var sonidos: []const std.json.Value = &.{};
    var ok = false;
    if (between(txt, '{', '}')) |slice| {
        const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, a, slice, .{}) catch null;
        if (parsed) |v| if (v == .object) {
            if (v.object.get("pausas")) |x| if (x == .array) {
                pausas = x.array.items;
                ok = true;
            };
            if (v.object.get("sonidos")) |x| if (x == .array) {
                sonidos = x.array.items;
                ok = true;
            };
        };
    }
    if (!ok) if (between(txt, '[', ']')) |slice| {
        const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, a, slice, .{}) catch null;
        if (parsed) |v| if (v == .array) {
            sonidos = v.array.items;
            ok = true;
        };
    };
    if (!ok) {
        setPlanError("La IA no devolvió el sonido en el formato esperado: {s}", .{utf8Prefix(txt, 160)});
        return error.Unreadable;
    }

    var voices: std.StringHashMapUnmanaged([]const WordTiming) = .empty;
    var texts: std.StringHashMapUnmanaged([]const u8) = .empty;
    var pauses: std.StringHashMapUnmanaged(f64) = .empty;
    for (b.items) |it| switch (it) {
        .voice => |v| {
            try voices.put(a, v.id, v.words);
            try texts.put(a, v.id, v.text);
        },
        .pause => |p| if (!b.directs_pauses) try pauses.put(a, p.id, p.duration),
    };

    // Pausas nuevas (solo tras un segmento de voz).
    var plans: std.ArrayList(PausePlan) = .empty;
    if (b.directs_pauses) {
        for (pausas) |p| {
            if (p != .object) continue;
            const after = ai.str(ai.get(p, "despues")) orelse continue;
            const words = voices.get(after) orelse continue;
            if (words.len == 0) continue;
            // La última palabra = el final del segmento.
            const word: ?i64 = if (intOf(ai.get(p, "palabra"))) |w| (if (w >= 0 and w < @as(i64, @intCast(words.len)) - 1) w else null) else null;
            var dup = false;
            for (plans.items) |x| if (std.mem.eql(u8, x.afterId, after) and x.afterWord == word) {
                dup = true;
            };
            if (dup) continue;
            var ls: []const []const u8 = undefined;
            if (word) |wi| {
                const one = try a.alloc([]const u8, 1);
                one[0] = words[@intCast(wi)].text;
                ls = one;
            } else ls = try @import("../core/text.zig").lines(a, texts.get(after) orelse "");
            const tipo = ai.str(ai.get(p, "tipo")) orelse "";
            const says_question = std.ascii.startsWithIgnoreCase(tipo, "pregunta");
            // Solo es pregunta si de verdad viene tras un "?".
            const is_question = says_question and try script.Parser.endsWithQuestion(a, ls);
            if (says_question and !is_question) continue;
            const seconds = ai.num(ai.get(p, "segundos")) orelse (if (is_question) @as(f64, 2) else 4);
            const nota = std.mem.trim(u8, ai.str(ai.get(p, "nota")) orelse "", " \t\r\n");
            try plans.append(a, .{
                .afterId = after,
                .afterWord = word,
                .duration = if (is_question) PauseMarker.clampQuestion(seconds) else PauseMarker.clamp(seconds),
                .note = nota,
                .isQuestion = is_question,
            });
        }
        for (plans.items) |p| try pauses.put(a, try pauseAnchor(a, p), p.duration);
    }

    var used: std.StringHashMapUnmanaged(void) = .empty;
    var cues: std.ArrayList(LayerCue) = .empty;
    for (sonidos) |r| {
        if (r != .object) continue;
        const prompt = std.mem.trim(u8, ai.str(ai.get(r, "prompt")) orelse "", " \t\r\n");
        if (prompt.len == 0) continue;
        const anchor = ai.str(ai.get(r, "anchor")) orelse continue;
        const ambient = boolOf(ai.get(r, "ambient")) == true;
        // Conserva el id entre pasos (revisor, mezclador, redactor) si es válido y único.
        var id: []const u8 = "";
        if (ai.str(ai.get(r, "id"))) |raw_id| if (std.mem.startsWith(u8, raw_id, "L-") and !used.contains(raw_id)) {
            id = raw_id;
        };
        if (id.len == 0) id = try LayerCue.newId(a);
        try used.put(a, id, {});
        const vol_default: f64 = if (ambient) 0.2 else 0.6;
        var cue: LayerCue = .{
            .id = id,
            .anchorId = anchor,
            .wordIndex = null,
            .offset = ai.num(ai.get(r, "offset")) orelse 0,
            .duration = if (ambient) EffectMarker.max else if (ai.num(ai.get(r, "duration"))) |d| EffectMarker.clamp(d) else null,
            .volume = std.math.clamp(ai.num(ai.get(r, "volume")) orelse vol_default, LayerCue.volume_min, LayerCue.volume_max),
            .label = std.mem.trim(u8, ai.str(ai.get(r, "label")) orelse "", " \t\r\n"),
            .prompt = prompt,
            .ambient = if (ambient) true else null,
        };
        if (voices.get(anchor)) |words| {
            if (words.len == 0) continue;
            cue.wordIndex = std.math.clamp(intOf(ai.get(r, "word")) orelse 0, 0, @as(i64, @intCast(words.len)) - 1);
            cue.offset = std.math.clamp(cue.offset, -0.5, 5);
        } else if (pauses.get(anchor)) |d| {
            cue.offset = std.math.clamp(cue.offset, 0, @max(d - 0.2, 0));
        } else continue;
        if (cue.label.len == 0) cue.label = utf8Prefix(prompt, 40);
        try cues.append(a, cue);
    }
    return .{ .pauses = plans.items, .cues = cues.items };
}

/// Desde el primer `open` hasta el último `close` (incluidos).
fn between(txt: []const u8, open: u8, close: u8) ?[]const u8 {
    const o = std.mem.indexOfScalar(u8, txt, open) orelse return null;
    const c = std.mem.lastIndexOfScalar(u8, txt, close) orelse return null;
    return if (o < c) txt[o .. c + 1] else null;
}

fn pauseAnchor(a: Allocator, p: PausePlan) ![]const u8 {
    return std.fmt.allocPrint(a, "pausa:{s}", .{try p.positionKey(a)});
}

// MARK: - Pipeline de un bloque (SoundPipeline)

const PipelineResult = struct { direction: Direction, notes: []const []const u8 };

fn runPipeline(a: Allocator, job: *Job, b: BlockInput, step: []const u8) !PipelineResult {
    var ns: std.ArrayList([]const u8) = .empty;
    progress(job, b.index, "{s} · director: diseña pausas y sonidos…", .{step});
    var direction = try plan(a, b, job.title, job.synopsis, job.bible, job.settings);
    if (!job.reviews) return .{ .direction = direction, .notes = ns.items };

    var precise = job.settings;
    precise.temperature = @min(job.settings.temperature, 0.35);

    // Revisor: corrige y completa a partir de los problemas detectados.
    if (job.token.isCancelled()) return error.Cancelled;
    progress(job, b.index, "{s} · revisor: comprueba y corrige…", .{step});
    const issues = try validate(a, direction, b);
    if (stage(a, try reviewerSystem(a, b.directs_pauses), try stagePrompt(a, b, direction, job.bible, issues, "Revisa y corrige este diseño. Devuelve el objeto JSON completo y corregido."), b, precise, "revisor", &ns)) |d| direction = d;

    // Mezclador: ordena la mezcla en el tiempo para que acompañe sin distraer.
    if (job.token.isCancelled()) return error.Cancelled;
    progress(job, b.index, "{s} · mezclador: ordena la mezcla…", .{step});
    const mix_issues = try validate(a, direction, b);
    if (stage(a, try mixerSystem(a, b.directs_pauses), try stagePrompt(a, b, direction, job.bible, mix_issues, "Haz la mezcla. Devuelve el objeto JSON completo y mezclado."), b, precise, "mezclador", &ns)) |d| direction = d;

    // Redactor de prompts: cada sonido, perfecto para ElevenLabs.
    if (job.token.isCancelled()) return error.Cancelled;
    progress(job, b.index, "{s} · redactor: pule los prompts de cada sonido…", .{step});
    direction = try polishPrompts(a, direction, job.bible, precise, &ns, job.token);

    const remaining = try validate(a, direction, b);
    if (remaining.len > 0) try ns.append(a, try std.fmt.allocPrint(a, "Quedan {d} avisos de mezcla menores.", .{remaining.len}));
    return .{ .direction = direction, .notes = ns.items };
}

/// Un paso que devuelve el diseño completo. Si falla, `null` y el paso se salta con una nota.
fn stage(a: Allocator, system: []const u8, prompt: []const u8, b: BlockInput, settings: ai.Settings, name: []const u8, ns: *std.ArrayList([]const u8)) ?Direction {
    const r = ai.complete(a, settings, system, prompt) catch {
        ns.append(a, std.fmt.allocPrint(a, "El {s} falló ({s}): se mantuvo el paso anterior.", .{ name, ai.errorMessage() }) catch return null) catch {};
        return null;
    };
    const d = parse(a, r.text, b) catch {
        ns.append(a, std.fmt.allocPrint(a, "El {s} falló ({s}): se mantuvo el paso anterior.", .{ name, plan_error }) catch return null) catch {};
        return null;
    };
    if (d.cues.len == 0) {
        ns.append(a, std.fmt.allocPrint(a, "El {s} devolvió una mezcla vacía: se mantuvo la anterior.", .{name}) catch return null) catch {};
        return null;
    }
    return d;
}

const format_reminder =
    \\
    \\# Formato de salida (obligatorio)
    \\Responde ÚNICAMENTE con el objeto JSON completo, en el mismo formato que recibes, sin texto antes ni después y sin markdown:
    \\{"pausas":[{"despues":"b1-s3","palabra":12,"segundos":5,"tipo":"accion","nota":"..."}],
    \\ "sonidos":[{"id":"L-…","anchor":"b1-s2","word":4,"offset":0.1,"duration":1.2,"volume":0.5,"label":"...","prompt":"...","ambient":false}]}
    \\Los sonidos de una pausa usan "anchor":"pausa:<segmento>:<palabra>" (o "pausa:<segmento>" si la pausa va al final del segmento), "word": null y "offset" desde el inicio del silencio. Los de la voz: "anchor" = segmento, "word" = índice de palabra, "offset" en segundos desde esa palabra (−0.5 a +5). Ambiente: "ambient": true (bucle hasta el final del bloque).
;

fn reviewerSystem(a: Allocator, directs: bool) ![]const u8 {
    const six = if (directs)
        \\6. Pausas: solo cuando hay una acción que lleva tiempo y se entiende por el contexto, justo donde ocurre; nunca en momentos emocionales o de tensión ni antes de la frase importante (si lo están, quítalas). Preguntas solo tras un "?" directo al oyente, 1.5–3 s. Cada pausa de acción, rellena con los sonidos de la acción a lo largo del silencio, y con la duración justa para esa acción.
    else
        \\6. No cambies las pausas: deja "pausas": []. Rellena bien las pausas existentes.
    ;
    return std.fmt.allocPrint(a,
        \\Eres el revisor jefe de sonido de una producción de ASMR roleplay inmersivo. Recibes el texto grabado (con el segundo de cada palabra), la biblia de sonido, el diseño de un compañero (pausas y efectos) y una lista de problemas detectados automáticamente. Tu trabajo: dejarlo PERFECTO.
        \\Comprueba uno por uno y corrige:
        \\1. Cobertura: TODA acción física dicha o implícita tiene sus sonidos (moverse, sentarse, coger y dejar objetos, ropa, pasos, roces, el entorno). Añade todo lo que falte, por pequeño que sea. Una acción = varios sonidos puntuales encadenados.
        \\2. Momento: cada sonido en la palabra exacta donde ocurre (lo que anuncia "voy a…" suena cuando lo hace, no antes). Orden causa → efecto correcto (la silla se arrastra antes de crujir con el peso).
        \\3. Coherencia con la biblia: mismos materiales, suelo, calzado, ropa y objetos en todo el bloque.
        \\4. Realismo: nada que no pasaría; nada de música, voces, respiraciones ni sonidos de boca.
        \\5. Ambiente: 1 o 2 ambientes de fondo por bloque (ambient: true) según el lugar.
        \\{s}
        \\7. Resuelve todos los problemas de la lista.
        \\Conserva lo que esté bien (con su "id"). Corrige, elimina lo erróneo y añade lo que falte.
        \\{s}
    , .{ six, format_reminder });
}

fn mixerSystem(a: Allocator, directs: bool) ![]const u8 {
    const pauses_line = if (directs)
        "- Puedes ajustar un poco la duración de las pausas de acción para que la acción quepa entera (sin alargarlas de más). No crees pausas nuevas ni las muevas."
    else
        "- No cambies las pausas: deja \"pausas\": [].";
    return std.fmt.allocPrint(a,
        \\Eres el ingeniero de mezcla de una producción de ASMR roleplay. Recibes el texto grabado (con el segundo de cada palabra), la LÍNEA DE TIEMPO del bloque (cuándo suena cada palabra y cada efecto) y el diseño de efectos. La voz es lo principal: los efectos deben envolver y dar realismo, sin distraer nunca la atención de lo que dice el personaje.
        \\Ajusta "volume", "offset", "duration" y, si hace falta, quita efectos redundantes:
        \\- Debajo de la voz: volumen 0.2–0.5. Los sonidos con golpe (dejar algo con fuerza, puerta, pasos fuertes) muévelos al hueco entre palabras o frases más cercano, o bájalos; nunca encima de una palabra importante.
        \\- En las pausas los efectos son protagonistas: 0.5–1, repartidos por todo el silencio, sin huecos muertos ni amontonamiento.
        \\- Densidad: como mucho 3–4 efectos puntuales a la vez. Si se amontonan, espacia (desfases de 0.05–0.4 s) o quita el menos importante. Mantén el realismo: muchos sonidos, pero ordenados.
        \\- Ambiente: 0.08–0.25, constante, nunca tapa la voz.
        \\- Duraciones realistas: que cada efecto termine cuando acaba su acción; que no se pisen dos sonidos de la misma fuente.
        \\- Orden natural de las capas de cada acción.
        \\{s}
        \\Conserva el "id", "anchor", "label" y "prompt" de cada efecto que mantengas.
        \\{s}
    , .{ pauses_line, format_reminder });
}

fn stagePrompt(a: Allocator, b: BlockInput, d: Direction, bible_text: []const u8, issues: []const []const u8, ask: []const u8) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    const w = t.writer(a);
    if (bible_text.len > 0) try w.print("BIBLIA DE SONIDO:\n{s}\n\n", .{bible_text});
    try w.print("Bloque {d}: {s}\n", .{ b.index, b.title });
    if (b.summary.len > 0) try w.print("Qué pasa: {s}\n", .{b.summary});
    try w.writeAll("\nTEXTO GRABADO (índice:palabra@segundo dentro del segmento):\n");
    for (b.items) |it| switch (it) {
        .voice => |v| {
            try w.print("[{s}] ", .{v.id});
            try writeTokens(w, v.words);
            try w.writeByte('\n');
        },
        .pause => |p| if (!b.directs_pauses) try w.print("[{s}] PAUSA de {d:.2} s: {s}\n", .{ p.id, p.duration, p.note }),
    };
    try w.writeAll("\nLÍNEA DE TIEMPO DEL BLOQUE (segundos desde el inicio del bloque):\n");
    const clock = try Clock.init(a, b, d);
    for (try clock.timeline(a, d)) |l| try w.print("{s}\n", .{l});
    try w.writeAll("\nDISEÑO ACTUAL:\n");
    try w.writeAll(try encode(a, d));
    if (issues.len > 0) {
        try w.writeAll("\n\nPROBLEMAS DETECTADOS:");
        for (issues) |i| try w.print("\n- {s}", .{i});
    }
    try w.print("\n\n{s}", .{ask});
    return t.items;
}

// MARK: - Redactor de prompts

const prompt_writer_system =
    \\Eres especialista en escribir prompts para el generador de efectos de sonido de ElevenLabs (texto a efecto de sonido). Recibes la biblia de sonido y una lista de efectos (id, qué es, prompt actual). Reescribe CADA prompt para que el resultado sea perfecto:
    \\- En inglés. Un único sonido, concreto y aislado: el objeto, su material (según la biblia), la acción exacta, la textura, la intensidad y el ritmo, y la distancia/perspectiva ("very close to the microphone, intimate ASMR close-mic" o "a few meters away in a small wooden room").
    \\- Coherente con la biblia (mismo suelo, calzado, ropa, objetos).
    \\- Efectos puntuales: termina con "isolated sound, no music, no voices, no background noise". Ambientes (ambient): describe un fondo continuo y estable y termina con "seamless loop, no music, no voices".
    \\- De 15 a 45 palabras. Sin nombres de personajes ni emociones.
    \\Responde ÚNICAMENTE con un array JSON: [{"id":"L-…","prompt":"..."}], uno por cada efecto, sin markdown.
;

fn jsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31 => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn polishPrompts(a: Allocator, d: Direction, bible_text: []const u8, settings: ai.Settings, ns: *std.ArrayList([]const u8), token: *jobs.Token) !Direction {
    var rewritten: std.StringHashMapUnmanaged([]const u8) = .empty;
    // En tandas, para que la respuesta no se corte.
    var from: usize = 0;
    while (from < d.cues.len) : (from += 40) {
        if (token.isCancelled()) break;
        const chunk = d.cues[from..@min(from + 40, d.cues.len)];
        var t: std.ArrayList(u8) = .empty;
        const w = t.writer(a);
        if (bible_text.len > 0) try w.print("BIBLIA DE SONIDO:\n{s}\n\n", .{bible_text});
        try w.writeAll("EFECTOS:\n[");
        for (chunk, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try jsonString(w, c.id);
            try w.writeAll(",\"label\":");
            try jsonString(w, c.label);
            try w.writeAll(",\"prompt\":");
            try jsonString(w, c.prompt);
            try w.print(",\"ambient\":{}}}", .{c.isAmbient()});
        }
        try w.writeByte(']');
        const reply = ai.complete(a, settings, prompt_writer_system, t.items) catch {
            try ns.append(a, try std.fmt.allocPrint(a, "El redactor de prompts falló ({s}) en una tanda.", .{ai.errorMessage()}));
            continue;
        };
        const open = std.mem.indexOfScalar(u8, reply.text, '[');
        const close = std.mem.lastIndexOfScalar(u8, reply.text, ']');
        const parsed: ?std.json.Value = if (open != null and close != null and open.? < close.?)
            std.json.parseFromSliceLeaky(std.json.Value, a, reply.text[open.? .. close.? + 1], .{}) catch null
        else
            null;
        const arr = parsed orelse {
            try ns.append(a, "El redactor de prompts devolvió algo ilegible en una tanda: se mantuvieron esos prompts.");
            continue;
        };
        if (arr != .array) {
            try ns.append(a, "El redactor de prompts devolvió algo ilegible en una tanda: se mantuvieron esos prompts.");
            continue;
        }
        for (arr.array.items) |o| {
            const id = ai.str(ai.get(o, "id")) orelse continue;
            const p = std.mem.trim(u8, ai.str(ai.get(o, "prompt")) orelse "", " \t\r\n");
            if (p.len > 0) try rewritten.put(a, id, p);
        }
    }
    const cues = try a.dupe(LayerCue, d.cues);
    for (cues) |*c| if (rewritten.get(c.id)) |p| {
        c.prompt = p;
    };
    return .{ .pauses = d.pauses, .cues = cues };
}

// MARK: - Validación automática

fn cueDuration(c: LayerCue) f64 {
    return c.duration orelse EffectMarker.estimated_duration;
}

/// Problemas objetivos de un diseño (se pasan al revisor y al mezclador).
pub fn validate(a: Allocator, d: Direction, b: BlockInput) ![]const []const u8 {
    var issues: std.ArrayList([]const u8) = .empty;
    const clock = try Clock.init(a, b, d);
    const Placed = struct { cue: LayerCue, start: f64 };
    var point: std.ArrayList(Placed) = .empty;
    var ambients: usize = 0;
    for (d.cues) |c| {
        if (c.isAmbient()) {
            ambients += 1;
            continue;
        }
        if (clock.time(c)) |t| try point.append(a, .{ .cue = c, .start = t });
    }
    if (ambients == 0) try issues.append(a, "No hay ningún ambiente de fondo (ambient: true).");
    if (ambients > 3) try issues.append(a, try std.fmt.allocPrint(a, "Demasiados ambientes a la vez ({d}): deja 1 o 2.", .{ambients}));
    // Amontonamiento: más de 4 efectos puntuales sonando a la vez.
    var reported: std.AutoHashMapUnmanaged(i64, void) = .empty;
    for (point.items) |p| {
        var overlapping: usize = 0;
        for (point.items) |o| if (o.start <= p.start and p.start < o.start + cueDuration(o.cue)) {
            overlapping += 1;
        };
        const second: i64 = @intFromFloat(@trunc(p.start));
        if (overlapping > 4 and !reported.contains(second)) {
            try reported.put(a, second, {});
            try issues.append(a, try std.fmt.allocPrint(a, "En {d:.2} s suenan {d} efectos a la vez ({s}…): demasiados.", .{ p.start, overlapping, p.cue.label }));
        }
    }
    // Golpes fuertes encima de palabras.
    for (point.items) |p| {
        if (p.cue.volume <= 0.6 or std.mem.startsWith(u8, p.cue.anchorId, "pausa:") or clock.isPause(p.cue.anchorId)) continue;
        if (clock.isSpeech(p.start)) try issues.append(a, try std.fmt.allocPrint(a, "«{s}» (id {s}) suena fuerte ({d:.2}) encima de la voz en {d:.2} s.", .{ p.cue.label, p.cue.id, p.cue.volume, p.start }));
    }
    // Pausas vacías o mal llenadas.
    for (clock.pauses.items) |ps| {
        var inside: usize = 0;
        var last: ?f64 = null;
        for (point.items) |p| if (p.start >= ps.start - 0.1 and p.start < ps.start + ps.duration) {
            inside += 1;
            const end = p.start + (p.cue.duration orelse 1);
            last = if (last) |l| @max(l, end) else end;
        };
        if (inside == 0 and !ps.is_question) {
            try issues.append(a, try std.fmt.allocPrint(a, "La pausa de {d:.2} s en {d:.2} s («{s}») está vacía: rellénala con los sonidos de la acción.", .{ ps.duration, ps.start, ps.note }));
        } else if (!ps.is_question) if (last) |l| if (ps.start + ps.duration - l > 3) {
            try issues.append(a, try std.fmt.allocPrint(a, "La pausa en {d:.2} s termina con {d:.2} s de silencio muerto.", .{ ps.start, ps.start + ps.duration - l }));
        };
    }
    // Huecos largos sin ningún efecto puntual mientras habla.
    const starts = try a.alloc(f64, point.items.len);
    for (point.items, 0..) |p, i| starts[i] = p.start;
    std.mem.sort(f64, starts, {}, std.sort.asc(f64));
    if (starts.len > 1) for (starts[0 .. starts.len - 1], starts[1..]) |x, y| if (y - x > 15) {
        try issues.append(a, try std.fmt.allocPrint(a, "Entre {d:.2} s y {d:.2} s no hay ningún efecto: ¿falta alguna acción o detalle?", .{ x, y }));
    };
    if (point.items.len == 0) try issues.append(a, "No hay efectos puntuales.");
    return issues.items;
}

// MARK: - JSON

fn round2(v: f64) f64 {
    return @round(v * 100) / 100;
}

/// El diseño en el mismo formato que devuelve la IA (para pasarlo al siguiente paso).
pub fn encode(a: Allocator, d: Direction) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    const w = t.writer(a);
    try w.writeAll("{\"pausas\":[");
    for (d.pauses, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"despues\":");
        try jsonString(w, p.afterId);
        try w.writeAll(",\"nota\":");
        try jsonString(w, p.note);
        if (p.afterWord) |wd| try w.print(",\"palabra\":{d}", .{wd});
        try w.print(",\"segundos\":{d},\"tipo\":\"{s}\"}}", .{ p.duration, if (p.isQuestion) "pregunta" else "accion" });
    }
    try w.writeAll("],\"sonidos\":[");
    for (d.cues, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"ambient\":{},\"anchor\":", .{c.isAmbient()});
        try jsonString(w, c.anchorId);
        if (!c.isAmbient()) if (c.duration) |du| try w.print(",\"duration\":{d}", .{round2(du)});
        try w.writeAll(",\"id\":");
        try jsonString(w, c.id);
        try w.writeAll(",\"label\":");
        try jsonString(w, c.label);
        try w.print(",\"offset\":{d},\"prompt\":", .{round2(c.offset)});
        try jsonString(w, c.prompt);
        try w.print(",\"volume\":{d},\"word\":", .{round2(c.volume)});
        if (c.wordIndex) |wi| try w.print("{d}", .{wi}) else try w.writeAll("null");
        try w.writeByte('}');
    }
    try w.writeAll("]}");
    return t.items;
}

// MARK: - Reloj de un bloque

/// Dónde cae cada palabra, cada pausa y cada efecto, en segundos desde el inicio del bloque
/// (las pausas con palabra cortan la voz igual que en el estudio).
const Clock = struct {
    const Span = struct { anchor: []const u8, start: f64, duration: f64, note: []const u8, is_question: bool };
    const Word = struct { text: []const u8, start: f64, end: f64 };

    pauses: std.ArrayList(Span) = .empty,
    words: std.StringArrayHashMapUnmanaged([]const Word) = .empty,
    by_anchor: std.StringHashMapUnmanaged(Span) = .empty,
    pause_ids: std.StringHashMapUnmanaged(void) = .empty,

    fn init(a: Allocator, b: BlockInput, d: Direction) !Clock {
        var c: Clock = .{};
        var now: f64 = 0;
        for (b.items) |it| switch (it) {
            .pause => |p| {
                if (b.directs_pauses) continue;
                const span: Span = .{ .anchor = p.id, .start = now, .duration = p.duration, .note = p.note, .is_question = false };
                try c.pauses.append(a, span);
                try c.by_anchor.put(a, p.id, span);
                try c.pause_ids.put(a, p.id, {});
                now += p.duration;
            },
            .voice => |v| {
                const total = if (v.words.len > 0) v.words[v.words.len - 1].end else 0;
                var shift = now;
                var inner: std.ArrayList(PausePlan) = .empty;
                for (d.pauses) |p| if (std.mem.eql(u8, p.afterId, v.id)) try inner.append(a, p);
                std.mem.sort(PausePlan, inner.items, {}, struct {
                    fn lt(_: void, x: PausePlan, y: PausePlan) bool {
                        return (x.afterWord orelse std.math.maxInt(i64)) < (y.afterWord orelse std.math.maxInt(i64));
                    }
                }.lt);
                var next: usize = 0;
                var placed = try a.alloc(Word, v.words.len);
                for (v.words, 0..) |wd, i| {
                    placed[i] = .{ .text = wd.text, .start = shift + wd.start, .end = shift + wd.end };
                    if (next < inner.items.len) {
                        const p = inner.items[next];
                        if (p.afterWord == @as(i64, @intCast(i)) and i + 1 < v.words.len) {
                            const cut = (wd.end + v.words[i + 1].start) / 2;
                            const span: Span = .{ .anchor = try pauseAnchor(a, p), .start = shift + cut, .duration = p.duration, .note = p.note, .is_question = p.isQuestion };
                            try c.pauses.append(a, span);
                            try c.by_anchor.put(a, span.anchor, span);
                            shift += p.duration;
                            next += 1;
                        }
                    }
                }
                try c.words.put(a, v.id, placed);
                now = shift + total;
                // Pausas al final del segmento (o con palabra fuera de rango).
                while (next < inner.items.len) : (next += 1) {
                    const p = inner.items[next];
                    const span: Span = .{ .anchor = try pauseAnchor(a, p), .start = now, .duration = p.duration, .note = p.note, .is_question = p.isQuestion };
                    try c.pauses.append(a, span);
                    try c.by_anchor.put(a, span.anchor, span);
                    now += p.duration;
                }
            },
        };
        return c;
    }

    fn isPause(c: Clock, anchor: []const u8) bool {
        return c.pause_ids.contains(anchor);
    }

    fn time(c: Clock, cue: LayerCue) ?f64 {
        if (c.by_anchor.get(cue.anchorId)) |p| return p.start + cue.offset;
        const seg = c.words.get(cue.anchorId) orelse return null;
        if (seg.len == 0) return null;
        const i: usize = @intCast(std.math.clamp(cue.wordIndex orelse 0, 0, @as(i64, @intCast(seg.len)) - 1));
        return seg[i].start + cue.offset;
    }

    fn isSpeech(c: Clock, t: f64) bool {
        for (c.words.values()) |seg| for (seg) |w| if (w.start - 0.05 <= t and t <= w.end + 0.05) return true;
        return false;
    }

    /// La línea de tiempo en texto para el mezclador: frases con su momento, pausas y efectos.
    fn timeline(c: Clock, a: Allocator, d: Direction) ![]const []const u8 {
        const Event = struct { t: f64, s: []const u8 };
        var events: std.ArrayList(Event) = .empty;
        for (c.words.values()) |seg| {
            // Frases de ~8 palabras para no saturar.
            var from: usize = 0;
            while (from < seg.len) : (from += 8) {
                const chunk = seg[from..@min(from + 8, seg.len)];
                var t: std.ArrayList(u8) = .empty;
                const w = t.writer(a);
                try w.print("VOZ {d:.2}–{d:.2}: ", .{ chunk[0].start, chunk[chunk.len - 1].end });
                for (chunk, 0..) |x, i| {
                    if (i > 0) try w.writeByte(' ');
                    try w.writeAll(x.text);
                }
                try events.append(a, .{ .t = chunk[0].start, .s = t.items });
            }
        }
        for (c.pauses.items) |p| {
            try events.append(a, .{ .t = p.start, .s = try std.fmt.allocPrint(a, "PAUSA {d:.2}–{d:.2}{s}: {s}", .{ p.start, p.start + p.duration, if (p.is_question) " (pregunta)" else "", p.note }) });
        }
        for (d.cues) |cue| {
            const start = c.time(cue) orelse continue;
            var lb: [32]u8 = undefined;
            const length = if (cue.isAmbient()) "bucle" else std.fmt.bufPrint(&lb, "{d:.2} s", .{cueDuration(cue)}) catch "";
            try events.append(a, .{ .t = start, .s = try std.fmt.allocPrint(a, "  efecto {s} @{d:.2} ({s}, vol {d:.2}): {s}", .{ cue.id, start, length, cue.volume, cue.label }) });
        }
        std.mem.sort(Event, events.items, {}, struct {
            fn lt(_: void, x: Event, y: Event) bool {
                return x.t < y.t;
            }
        }.lt);
        const out = try a.alloc([]const u8, events.items.len);
        for (events.items, 0..) |e, i| out[i] = e.s;
        return out;
    }
};

// MARK: - Mensajes al hilo de la interfaz

const Progress = struct {
    token: *jobs.Token,
    text: []u8,
    block: ?i64,

    pub fn apply(p: *Progress) void {
        if (!current(p.token)) return;
        const r = &running.?;
        if (r.progress) |old| jobs.allocator().free(old);
        r.progress = jobs.dupe(p.text);
        r.block = p.block;
    }
    pub fn deinit(p: *Progress) void {
        jobs.allocator().free(p.text);
        p.token.release();
    }
};

const Note = struct {
    token: *jobs.Token,
    text: []u8,

    pub fn apply(n: *Note) void {
        if (!current(n.token)) return;
        addNote(n.text);
    }
    pub fn deinit(n: *Note) void {
        jobs.allocator().free(n.text);
        n.token.release();
    }
};

const Failed = struct {
    token: *jobs.Token,
    text: []u8,

    pub fn apply(f: *Failed) void {
        if (!current(f.token)) return;
        setError(f.text);
    }
    pub fn deinit(f: *Failed) void {
        jobs.allocator().free(f.text);
        f.token.release();
    }
};

const Finished = struct {
    token: *jobs.Token,

    pub fn apply(f: *Finished) void {
        const r = running orelse return;
        if (r.token == f.token) finish();
    }
    pub fn deinit(f: *Finished) void {
        f.token.release();
    }
};

const Bible = struct {
    token: *jobs.Token,
    story_id: []u8,
    text: []u8,

    pub fn apply(b: *Bible) void {
        if (!current(b.token)) return;
        const s = app.state.library().findStory(b.story_id) orelse return;
        s.soundBible = app.state.alloc().dupe(u8, b.text) catch return;
        app.state.changed();
    }
    pub fn deinit(b: *Bible) void {
        jobs.allocator().free(b.story_id);
        jobs.allocator().free(b.text);
        b.token.release();
    }
};

/// Palabras alineadas de una toma: se guardan para no volver a alinearla.
const Aligned = struct {
    token: *jobs.Token,
    story_id: []u8,
    take_id: []u8,
    texts: [][]u8,
    starts: []f64,
    ends: []f64,

    fn make(token: *jobs.Token, story_id: []const u8, take_id: []const u8, words: []const WordTiming) Aligned {
        const g = jobs.allocator();
        const texts = g.alloc([]u8, words.len) catch return .{ .token = token, .story_id = jobs.dupe(story_id), .take_id = jobs.dupe(take_id), .texts = &.{}, .starts = &.{}, .ends = &.{} };
        const starts = g.alloc(f64, words.len) catch unreachable;
        const ends = g.alloc(f64, words.len) catch unreachable;
        for (words, 0..) |w, i| {
            texts[i] = jobs.dupe(w.text);
            starts[i] = w.start;
            ends[i] = w.end;
        }
        return .{ .token = token, .story_id = jobs.dupe(story_id), .take_id = jobs.dupe(take_id), .texts = texts, .starts = starts, .ends = ends };
    }

    pub fn apply(m: *Aligned) void {
        const s = app.state.library().findStory(m.story_id) orelse return;
        const a = app.state.alloc();
        for (s.takes) |*t| if (std.mem.eql(u8, t.takeID, m.take_id)) {
            const texts = a.alloc([]const u8, m.texts.len) catch return;
            for (m.texts, 0..) |x, i| texts[i] = a.dupe(u8, x) catch return;
            t.wordTexts = texts;
            t.wordStarts = a.dupe(f64, m.starts) catch return;
            t.wordEnds = a.dupe(f64, m.ends) catch return;
            app.state.changed();
            return;
        };
    }
    pub fn deinit(m: *Aligned) void {
        const g = jobs.allocator();
        for (m.texts) |x| g.free(x);
        g.free(m.texts);
        g.free(m.starts);
        g.free(m.ends);
        g.free(m.story_id);
        g.free(m.take_id);
        m.token.release();
    }
};

/// Un bloque dirigido: sus pausas nuevas (si las dirige la IA) y su capa de sonido.
const BlockDone = struct {
    token: *jobs.Token,
    arena: ?*std.heap.ArenaAllocator,
    story_id: []u8,
    index: i64,
    /// Segmentos del bloque cuando se empezó (sus efectos se sustituyen).
    segment_ids: []const []const u8,
    direction: ?Direction,
    directs_pauses: bool,

    pub fn apply(m: *BlockDone) void {
        if (!current(m.token)) return;
        const s = app.state.library().findStory(m.story_id) orelse return;
        const a = app.state.alloc();
        defer {
            // Este bloque ya no queda pendiente.
            var q: std.ArrayList(i64) = .empty;
            for (s.layerQueue) |i| if (i != m.index) q.append(a, i) catch {};
            s.layerQueue = q.items;
            app.state.changed();
        }
        const d = m.direction orelse return;
        var cues: std.ArrayList(LayerCue) = .empty;
        if (m.directs_pauses) {
            const plans = a.alloc(PausePlan, d.pauses.len) catch return;
            for (d.pauses, 0..) |p, i| plans[i] = .{ .afterId = a.dupe(u8, p.afterId) catch return, .afterWord = p.afterWord, .duration = p.duration, .note = a.dupe(u8, p.note) catch return, .isQuestion = p.isQuestion };
            const ids = s.doc().replacePauses(a, m.index, plans) catch return;
            // Los sonidos de una pausa nueva apuntaban a "pausa:<segmento>[:<palabra>]".
            for (d.cues) |c| {
                var cue = c;
                if (std.mem.startsWith(u8, c.anchorId, "pausa:")) {
                    cue.anchorId = ids.get(c.anchorId["pausa:".len..]) orelse continue;
                }
                cues.append(a, dupeCue(a, cue) catch return) catch return;
            }
            app.state.prefs.setBool("studio.showsPauses", true);
            app.state.prefs.setBool("studio.showsQuestionPauses", true);
        } else {
            for (d.cues) |c| cues.append(a, dupeCue(a, c) catch return) catch return;
        }
        // Sustituye la capa del bloque (los ids de antes y los de ahora).
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        for (m.segment_ids) |id| ids.put(a, a.dupe(u8, id) catch return, {}) catch return;
        for (s.doc().blocks) |b| if (b.index == m.index) for (b.segments) |seg| ids.put(a, seg.id, {}) catch return;
        var layer: std.ArrayList(LayerCue) = .empty;
        for (s.soundLayer) |c| {
            if (ids.contains(c.anchorId)) {
                studio.deleteTakes(s, c.id);
            } else layer.append(a, c) catch return;
        }
        layer.appendSlice(a, cues.items) catch return;
        s.soundLayer = layer.items;
        app.state.prefs.setBool("studio.showsLayer", true);
    }

    pub fn deinit(m: *BlockDone) void {
        jobs.allocator().free(m.story_id);
        if (m.arena) |ar| {
            ar.deinit();
            jobs.allocator().destroy(ar);
        }
        m.token.release();
    }
};

fn dupeCue(a: Allocator, c: LayerCue) !LayerCue {
    var out = c;
    out.id = try a.dupe(u8, c.id);
    out.anchorId = try a.dupe(u8, c.anchorId);
    out.label = try a.dupe(u8, c.label);
    out.prompt = try a.dupe(u8, c.prompt);
    return out;
}

test "dirección: lee, valida y vuelve a escribir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = [_]WordTiming{
        .{ .text = "Hola,", .start = 0, .end = 0.4 },
        .{ .text = "¿estás", .start = 0.5, .end = 0.9 },
        .{ .text = "bien?", .start = 1.0, .end = 1.4 },
        .{ .text = "Siéntate.", .start = 1.6, .end = 2.2 },
    };
    const items = [_]Item{.{ .voice = .{ .id = "b1-s1", .text = "Hola, ¿estás bien? Siéntate.", .words = &words } }};
    const b: BlockInput = .{ .index = 1, .title = "T", .summary = "", .items = &items, .directs_pauses = true };
    const reply =
        \\```json
        \\{"pausas":[{"despues":"b1-s1","palabra":2,"segundos":9,"tipo":"pregunta","nota":"espera"},
        \\           {"despues":"b1-s1","palabra":0,"segundos":2,"tipo":"pregunta"}],
        \\ "sonidos":[{"anchor":"b1-s1","word":9,"offset":7,"volume":3,"label":"silla","prompt":"chair creak","duration":1.2},
        \\            {"id":"L-1","anchor":"pausa:b1-s1:2","word":null,"offset":0.5,"prompt":"tea","ambient":false},
        \\            {"anchor":"nada","prompt":"x"},
        \\            {"anchor":"b1-s1","word":0,"prompt":"rain loop","ambient":true}]}
        \\```
    ;
    const d = try parse(a, reply, b);
    // La pregunta tras "Hola," no lo es: se descarta. La otra se limita a 3 s.
    try std.testing.expectEqual(@as(usize, 1), d.pauses.len);
    try std.testing.expectEqual(@as(f64, 3), d.pauses[0].duration);
    try std.testing.expect(d.pauses[0].isQuestion);
    try std.testing.expectEqual(@as(usize, 3), d.cues.len);
    try std.testing.expectEqual(@as(?i64, 3), d.cues[0].wordIndex);
    try std.testing.expectEqual(@as(f64, 5), d.cues[0].offset);
    try std.testing.expectEqual(@as(f64, 1), d.cues[0].volume);
    try std.testing.expectEqualStrings("L-1", d.cues[1].id);
    try std.testing.expect(d.cues[2].isAmbient());

    const issues = try validate(a, .{ .pauses = d.pauses, .cues = d.cues[0..2] }, b);
    try std.testing.expectEqualStrings("No hay ningún ambiente de fondo (ambient: true).", issues[0]);
    const json = try encode(a, d);
    const again = try parse(a, json, b);
    try std.testing.expectEqual(d.cues.len, again.cues.len);
    try std.testing.expectEqualStrings(d.cues[1].id, again.cues[1].id);
    const clock = try Clock.init(a, b, d);
    try std.testing.expect(clock.pauses.items.len == 1);
    try std.testing.expect((try clock.timeline(a, d)).len >= 4);
}
