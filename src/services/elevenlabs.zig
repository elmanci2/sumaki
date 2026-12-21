//! Cliente de la API de ElevenLabs (ElevenLabsClient.swift): voz, voz con tiempos por palabra,
//! alineación forzada, efectos de sonido, modelos, voces y suscripción.
const std = @import("std");
const http = @import("../net/http.zig");
const store = @import("../core/store.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const ai = @import("ai.zig");

const Allocator = std.mem.Allocator;
const base = "https://api.elevenlabs.io";

pub const key_account = "elevenlabs";
pub const default_model = "eleven_v3";
pub const effect_model = "eleven_text_to_sound_v2";

pub const Settings = struct {
    api_key: []const u8,
    model_id: []const u8,
    voice_id: []const u8,

    pub fn current(a: Allocator, prefs: *store.Prefs) !Settings {
        return .{
            .api_key = try a.dupe(u8, store.Keys.read(a, key_account)),
            .model_id = try a.dupe(u8, prefs.str("elevenlabs.modelId", default_model)),
            .voice_id = try a.dupe(u8, prefs.str("elevenlabs.voiceId", "")),
        };
    }
};

pub const EffectSettings = struct {
    enabled: bool,
    volume: f64,
    prompt_influence: f64,

    pub fn current(prefs: *store.Prefs) EffectSettings {
        return .{
            .enabled = prefs.boolean("effects.scriptMarkers", false),
            .volume = prefs.float("effects.volume", 0.7),
            .prompt_influence = prefs.float("effects.promptInfluence", 0.6),
        };
    }
};

pub const Error = error{ MissingKey, MissingVoice, BadAudio, Http };

pub threadlocal var last_error: [600]u8 = undefined;
pub threadlocal var last_error_len: usize = 0;
/// Código HTTP del último error (0 si no fue de HTTP).
pub threadlocal var last_status: u16 = 0;

pub fn errorMessage() []const u8 {
    return last_error[0..last_error_len];
}

fn setError(comptime f: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&last_error, f, args) catch last_error[0..];
    last_error_len = s.len;
}

fn keyHeader(key: []const u8) !http.Header {
    if (key.len == 0) {
        setError("Falta la API key de ElevenLabs.", .{});
        return error.MissingKey;
    }
    return .{ .name = "xi-api-key", .value = key };
}

fn send(a: Allocator, method: std.http.Method, url: []const u8, headers: []const http.Header, body: ?[]const u8) ![]u8 {
    const r = http.request(a, method, url, headers, body) catch |e| {
        setError("No se pudo conectar con ElevenLabs: {s}", .{@errorName(e)});
        return error.Http;
    };
    if (!r.ok()) {
        last_status = r.status;
        setError("Error {d} de ElevenLabs: {s}", .{ r.status, detail(a, r.body) });
        return error.Http;
    }
    return r.body;
}

/// ElevenLabs devuelve `detail` como objeto {message}, texto o lista [{msg}].
fn detail(a: Allocator, body: []const u8) []const u8 {
    if (std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})) |v| {
        if (ai.get(v, "detail")) |d| {
            if (ai.str(ai.get(d, "message"))) |m| return m;
            if (d == .string) return d.string;
            if (d == .array and d.array.items.len > 0) if (ai.str(ai.get(d.array.items[0], "msg"))) |m| return m;
        }
    } else |_| {}
    return if (body.len == 0) "sin detalles" else body[0..@min(body.len, 300)];
}

/// Voz (MP3) sin tiempos.
pub fn synthesize(a: Allocator, key: []const u8, txt: []const u8, voice_id: []const u8, model_id: []const u8) ![]u8 {
    if (voice_id.len == 0) {
        setError("Falta el Voice ID.", .{});
        return error.MissingVoice;
    }
    const url = try std.fmt.allocPrint(a, base ++ "/v1/text-to-speech/{s}?output_format=mp3_44100_128", .{voice_id});
    const body = try std.json.Stringify.valueAlloc(a, .{ .text = txt, .model_id = model_id }, .{});
    return send(a, .POST, url, &.{ try keyHeader(key), .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Accept", .value = "audio/mpeg" } }, body);
}

/// Voz (MP3) y cuándo se dice cada palabra.
pub fn synthesizeWithTimestamps(a: Allocator, key: []const u8, txt: []const u8, voice_id: []const u8, model_id: []const u8) !struct { audio: []u8, words: []model.WordTiming } {
    if (voice_id.len == 0) {
        setError("Falta el Voice ID.", .{});
        return error.MissingVoice;
    }
    const url = try std.fmt.allocPrint(a, base ++ "/v1/text-to-speech/{s}/with-timestamps?output_format=mp3_44100_128", .{voice_id});
    const body = try std.json.Stringify.valueAlloc(a, .{ .text = txt, .model_id = model_id }, .{});
    const data = try send(a, .POST, url, &.{ try keyHeader(key), .{ .name = "Content-Type", .value = "application/json" } }, body);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch {
        setError("ElevenLabs devolvió un audio que no se pudo leer.", .{});
        return error.BadAudio;
    };
    const b64 = ai.str(ai.get(v, "audio_base64")) orelse {
        setError("ElevenLabs devolvió un audio que no se pudo leer.", .{});
        return error.BadAudio;
    };
    const dec = std.base64.standard.Decoder;
    const audio = try a.alloc(u8, dec.calcSizeForSlice(b64) catch return error.BadAudio);
    dec.decode(audio, b64) catch return error.BadAudio;
    var words: []model.WordTiming = &.{};
    const al = ai.get(v, "alignment") orelse ai.get(v, "normalized_alignment");
    if (al) |alignment| if (alignment == .object) {
        const chars = try strings(a, ai.get(alignment, "characters"));
        const starts = try floats(a, ai.get(alignment, "character_start_times_seconds"));
        const ends = try floats(a, ai.get(alignment, "character_end_times_seconds"));
        words = try model.wordsFromCharacters(a, chars, starts, ends);
    };
    return .{ .audio = audio, .words = words };
}

/// Alinea un audio ya generado con su texto.
pub fn forcedAlignment(a: Allocator, key: []const u8, audio: []const u8, txt: []const u8) ![]model.WordTiming {
    var m: http.Multipart = .{ .a = a };
    try m.file("file", "audio.mp3", "audio/mpeg", audio);
    try m.field("text", txt);
    const body = try m.finish();
    const data = try send(a, .POST, base ++ "/v1/forced-alignment", &.{ try keyHeader(key), .{ .name = "Content-Type", .value = try m.contentType() } }, body);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    var out: std.ArrayList(model.WordTiming) = .empty;
    if (ai.get(v, "words")) |ws| if (ws == .array) for (ws.array.items) |w| {
        const t = ai.str(ai.get(w, "text")) orelse continue;
        const trimmed = std.mem.trim(u8, t, " \t\r\n");
        const clean = std.mem.trim(u8, trimmed, ".,;:!?¡¿\"'-()…—«»“”");
        if (clean.len == 0) continue;
        try out.append(a, .{ .text = trimmed, .start = ai.num(ai.get(w, "start")) orelse 0, .end = ai.num(ai.get(w, "end")) orelse 0 });
    };
    return out.toOwnedSlice(a);
}

/// Efecto de sonido (MP3). `duration` null = lo decide el modelo; `loop` = empalma consigo mismo.
pub fn soundEffect(a: Allocator, key: []const u8, prompt: []const u8, duration: ?f64, influence: f64, loop: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var j: std.json.Stringify = .{ .writer = &out.writer };
    try j.beginObject();
    try j.objectField("text");
    try j.write(prompt);
    try j.objectField("model_id");
    try j.write(effect_model);
    try j.objectField("prompt_influence");
    try j.write(std.math.clamp(influence, 0, 1));
    if (duration) |d| {
        try j.objectField("duration_seconds");
        try j.write(script.EffectMarker.clamp(d));
    }
    if (loop) {
        try j.objectField("loop");
        try j.write(true);
    }
    try j.endObject();
    return send(a, .POST, base ++ "/v1/sound-generation?output_format=mp3_44100_128", &.{
        try keyHeader(key),
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "audio/mpeg" },
    }, out.written());
}

pub const Voice = struct { voice_id: []const u8, name: []const u8, category: []const u8 };
pub const Model = struct { model_id: []const u8, name: []const u8, description: []const u8, max_chars: ?i64, spanish: bool };
pub const Subscription = struct { tier: []const u8, used: i64, limit: i64 };

pub fn voices(a: Allocator, key: []const u8) ![]Voice {
    const data = try send(a, .GET, base ++ "/v1/voices", &.{try keyHeader(key)}, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    var out: std.ArrayList(Voice) = .empty;
    if (ai.get(v, "voices")) |vs| if (vs == .array) for (vs.array.items) |x| {
        try out.append(a, .{
            .voice_id = ai.str(ai.get(x, "voice_id")) orelse continue,
            .name = ai.str(ai.get(x, "name")) orelse "",
            .category = ai.str(ai.get(x, "category")) orelse "",
        });
    };
    std.mem.sort(Voice, out.items, {}, struct {
        fn lt(_: void, x: Voice, y: Voice) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.lt);
    return out.toOwnedSlice(a);
}

pub fn models(a: Allocator, key: []const u8) ![]Model {
    const data = try send(a, .GET, base ++ "/v1/models", &.{try keyHeader(key)}, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    var out: std.ArrayList(Model) = .empty;
    if (v == .array) for (v.array.items) |x| {
        if (ai.get(x, "can_do_text_to_speech")) |c| if (c == .bool and !c.bool) continue;
        var spanish = false;
        if (ai.get(x, "languages")) |ls| if (ls == .array) for (ls.array.items) |l| {
            if (std.mem.startsWith(u8, ai.str(ai.get(l, "language_id")) orelse "", "es")) spanish = true;
        };
        try out.append(a, .{
            .model_id = ai.str(ai.get(x, "model_id")) orelse continue,
            .name = ai.str(ai.get(x, "name")) orelse "",
            .description = ai.str(ai.get(x, "description")) orelse "",
            .max_chars = if (ai.num(ai.get(x, "maximum_text_length_per_request"))) |n| @intFromFloat(n) else null,
            .spanish = spanish,
        });
    };
    return out.toOwnedSlice(a);
}

pub fn subscription(a: Allocator, key: []const u8) !Subscription {
    const data = try send(a, .GET, base ++ "/v1/user/subscription", &.{try keyHeader(key)}, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    return .{
        .tier = ai.str(ai.get(v, "tier")) orelse "",
        .used = @intFromFloat(ai.num(ai.get(v, "character_count")) orelse 0),
        .limit = @intFromFloat(ai.num(ai.get(v, "character_limit")) orelse 0),
    };
}

fn strings(a: Allocator, v: ?std.json.Value) ![]const []const u8 {
    const x = v orelse return &.{};
    if (x != .array) return &.{};
    const out = try a.alloc([]const u8, x.array.items.len);
    for (x.array.items, 0..) |it, i| out[i] = if (it == .string) it.string else "";
    return out;
}

fn floats(a: Allocator, v: ?std.json.Value) ![]const f64 {
    const x = v orelse return &.{};
    if (x != .array) return &.{};
    const out = try a.alloc(f64, x.array.items.len);
    for (x.array.items, 0..) |it, i| out[i] = ai.num(it) orelse 0;
    return out;
}
