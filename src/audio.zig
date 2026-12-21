//! Audio: decodificar MP3 (dr_mp3), forma de onda, reproductor con mezcla exacta (SDL3) y
//! mezcla final a WAV. Sustituye a AVQueuePlayer + AVAudioPlayer (TimelinePlayer.swift) y a AudioMixdown.
const std = @import("std");
const dvui = @import("dvui");
const sdl = dvui.backend.c;

const c = @cImport({
    @cInclude("dr_mp3.h");
});

pub const sample_rate: u32 = 44100;
pub const channels: u32 = 2;

/// Audio decodificado: estéreo intercalado, 44,1 kHz, f32.
pub const Pcm = struct {
    samples: []f32,

    pub fn frames(p: *const Pcm) usize {
        return p.samples.len / channels;
    }

    pub fn duration(p: *const Pcm) f64 {
        return @as(f64, @floatFromInt(p.frames())) / sample_rate;
    }
};

var gpa: std.mem.Allocator = std.heap.page_allocator;

pub fn init(allocator: std.mem.Allocator) void {
    gpa = allocator;
}

/// Decodifica un MP3 (o un WAV PCM de 16 bits) a estéreo 44,1 kHz.
pub fn decode(a: std.mem.Allocator, data: []const u8) !Pcm {
    if (data.len > 12 and std.mem.eql(u8, data[0..4], "RIFF")) return decodeWav(a, data);
    var cfg: c.drmp3_config = undefined;
    var total: c.drmp3_uint64 = 0;
    const ptr = c.drmp3_open_memory_and_read_pcm_frames_f32(data.ptr, data.len, &cfg, &total, null) orelse return error.BadAudio;
    defer c.drmp3_free(ptr, null);
    const ch: usize = @intCast(cfg.channels);
    const src = ptr[0 .. @as(usize, @intCast(total)) * ch];
    return resample(a, src, ch, cfg.sampleRate);
}

fn decodeWav(a: std.mem.Allocator, data: []const u8) !Pcm {
    var i: usize = 12;
    var ch: usize = 1;
    var rate: u32 = sample_rate;
    var bits: u16 = 16;
    while (i + 8 <= data.len) {
        const id = data[i .. i + 4];
        const size = std.mem.readInt(u32, data[i + 4 ..][0..4], .little);
        const body = data[i + 8 .. @min(data.len, i + 8 + size)];
        if (std.mem.eql(u8, id, "fmt ")) {
            ch = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (bits != 16) return error.BadAudio;
            const n = body.len / 2;
            const tmp = try a.alloc(f32, n);
            defer a.free(tmp);
            for (0..n) |k| tmp[k] = @as(f32, @floatFromInt(std.mem.readInt(i16, body[k * 2 ..][0..2], .little))) / 32768.0;
            return resample(a, tmp, ch, rate);
        }
        i += 8 + size + (size & 1);
    }
    return error.BadAudio;
}

/// Pasa a estéreo y a 44,1 kHz (interpolación lineal si hace falta).
fn resample(a: std.mem.Allocator, src: []const f32, ch: usize, rate: u32) !Pcm {
    const in_frames = src.len / @max(ch, 1);
    const ratio = @as(f64, @floatFromInt(rate)) / sample_rate;
    const out_frames: usize = if (rate == sample_rate) in_frames else @intFromFloat(@floor(@as(f64, @floatFromInt(in_frames)) / ratio));
    const out = try a.alloc(f32, out_frames * channels);
    for (0..out_frames) |f| {
        const pos = @as(f64, @floatFromInt(f)) * ratio;
        const k0: usize = @min(@as(usize, @intFromFloat(@floor(pos))), in_frames -| 1);
        const k1 = @min(k0 + 1, in_frames -| 1);
        const t: f32 = @floatCast(pos - @floor(pos));
        for (0..channels) |k| {
            const sk = @min(k, ch - 1);
            const x0 = src[k0 * ch + sk];
            const x1 = src[k1 * ch + sk];
            out[f * channels + k] = x0 + (x1 - x0) * t;
        }
    }
    return .{ .samples = out };
}

pub const Analysis = struct { duration: f64, peaks: []f32 };

/// Duración y forma de onda (~10 picos por segundo, normalizados 0…1), del primer canal.
pub fn analyze(a: std.mem.Allocator, p: Pcm) !Analysis {
    const total = p.frames();
    const dur = p.duration();
    if (total == 0) return .{ .duration = dur, .peaks = &.{} };
    const count: usize = @min(4000, @max(1, @as(usize, @intFromFloat(dur * 10))));
    const bucket = @max(1, total / count);
    var peaks: std.ArrayList(f32) = .empty;
    var i: usize = 0;
    while (i < total) {
        const end = @min(i + bucket, total);
        var peak: f32 = 0;
        for (i..end) |k| peak = @max(peak, @abs(p.samples[k * channels]));
        try peaks.append(a, peak);
        i = end;
    }
    var max: f32 = 0;
    for (peaks.items) |x| max = @max(max, x);
    if (max > 0) for (peaks.items) |*x| {
        x.* /= max;
    };
    return .{ .duration = dur, .peaks = try peaks.toOwnedSlice(a) };
}

// MARK: - Mezcla

/// Algo que suena en la línea de tiempo: un trozo de voz o un efecto.
pub const Source = struct {
    /// Índice del archivo (en `Player.files` o en la lista que se pase a `mix`).
    file: usize,
    /// Momento en la línea de tiempo (s).
    start: f64,
    /// Desde qué segundo del audio suena (voz partida por una pausa).
    source_start: f64 = 0,
    /// Cuánto suena (s).
    duration: f64,
    volume: f32 = 1,
    /// Ambiente: en bucle hasta `start + duration`, con fundido de entrada (1 s) y salida (1,5 s).
    loops: bool = false,
    /// Efecto: puede seguir sonando tras `duration` hasta acabar su audio (la cola).
    tail: bool = false,
};

/// Suma en `out` (estéreo intercalado) lo que suena entre los fotogramas `from` y `from + n`.
/// `pcms[i]` = audio del archivo i (null si aún no está cargado: suena como silencio).
pub fn mix(sources: []const Source, pcms: []const ?*Pcm, from: u64, out: []f32) void {
    const n = out.len / channels;
    const t0 = @as(f64, @floatFromInt(from)) / sample_rate;
    const t1 = @as(f64, @floatFromInt(from + n)) / sample_rate;
    for (sources) |s| {
        const pcm = (if (s.file < pcms.len) pcms[s.file] else null) orelse continue;
        const pcm_frames = pcm.frames();
        if (pcm_frames == 0) continue;
        const play_dur = if (s.tail and !s.loops) @max(s.duration, pcm.duration() - s.source_start) else s.duration;
        const end = s.start + play_dur;
        if (end <= t0 or s.start >= t1) continue;
        const start_frame: i64 = @intFromFloat(@round(s.start * sample_rate));
        const src0: i64 = @intFromFloat(@round(s.source_start * sample_rate));
        const end_frame: i64 = @intFromFloat(@round(end * sample_rate));
        for (0..n) |k| {
            const g: i64 = @as(i64, @intCast(from)) + @as(i64, @intCast(k));
            if (g < start_frame or g >= end_frame) continue;
            const rel = g - start_frame;
            var idx = src0 + rel;
            var gain = s.volume;
            if (s.loops) {
                idx = @mod(rel, @as(i64, @intCast(pcm_frames)));
                const t_in = @as(f32, @floatFromInt(rel)) / sample_rate;
                const t_out = @as(f32, @floatFromInt(end_frame - g)) / sample_rate;
                gain *= @min(1.0, t_in / 1.0) * @min(1.0, t_out / 1.5);
            } else if (idx >= pcm_frames) continue;
            const u: usize = @intCast(idx);
            out[k * 2] += pcm.samples[u * 2] * gain;
            out[k * 2 + 1] += pcm.samples[u * 2 + 1] * gain;
        }
    }
}

/// Final aproximado del sonido (los efectos con cola pueden durar algo más).
pub fn endTime(sources: []const Source, timeline_end: f64) f64 {
    var e = timeline_end;
    for (sources) |s| e = @max(e, s.start + s.duration);
    return e;
}

/// Lee y decodifica un archivo de audio.
pub fn loadFile(a: std.mem.Allocator, path: []const u8) ?*Pcm {
    const data = std.fs.cwd().readFileAlloc(a, path, 256 << 20) catch return null;
    defer a.free(data);
    const pcm = decode(a, data) catch return null;
    const p = a.create(Pcm) catch {
        a.free(pcm.samples);
        return null;
    };
    p.* = pcm;
    return p;
}

pub fn freePcm(a: std.mem.Allocator, p: *Pcm) void {
    a.free(p.samples);
    a.destroy(p);
}

// MARK: - Reproductor (SDL3)

/// Reproduce una línea de tiempo. Un hilo carga (decodifica) solo los audios cercanos al cabezal
/// y libera los que quedan atrás, para no tener toda la sesión en memoria.
pub const Player = struct {
    mutex: std.Thread.Mutex = .{},
    stream: ?*sdl.SDL_AudioStream = null,
    files: [][]u8 = &.{},
    pcms: []?*Pcm = &.{},
    sources: []Source = &.{},
    /// Fotograma actual de la línea de tiempo.
    position: u64 = 0,
    end: f64 = 0,
    playing: bool = false,
    /// Fin de la voz: al llegar, `currentTime` deja de avanzar (los efectos pueden seguir sonando).
    timeline_end: f64 = 0,
    loader_wake: std.Thread.ResetEvent = .{},
    loader_started: bool = false,
    generation: u64 = 0,
    /// Esperando a que se cargue lo primero que suena.
    starting: bool = false,

    pub fn open(p: *Player) void {
        if (p.stream != null) return;
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) {
            std.log.err("SDL audio: {s}", .{sdl.SDL_GetError()});
            return;
        }
        var spec: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = channels, .freq = sample_rate };
        p.stream = sdl.SDL_OpenAudioDeviceStream(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, callback, p);
        if (p.stream == null) {
            std.log.err("SDL audio: {s}", .{sdl.SDL_GetError()});
            return;
        }
        _ = sdl.SDL_ResumeAudioStreamDevice(p.stream);
        if (!p.loader_started) {
            p.loader_started = true;
            const th = std.Thread.spawn(.{}, loader, .{p}) catch return;
            th.detach();
        }
    }

    fn callback(user: ?*anyopaque, stream: ?*sdl.SDL_AudioStream, additional: c_int, _: c_int) callconv(.c) void {
        const p: *Player = @ptrCast(@alignCast(user.?));
        var buf: [4096]f32 = undefined;
        var left: usize = @intCast(@max(additional, 0));
        var wake = false;
        while (left > 0) {
            const bytes = @min(left, buf.len * 4);
            const n = bytes / 4 / channels * channels;
            if (n == 0) break;
            const out = buf[0..n];
            @memset(out, 0);
            p.mutex.lock();
            if (p.playing) {
                mix(p.sources, p.pcms, p.position, out);
                const before = p.position / sample_rate;
                p.position += n / channels;
                if (p.position / sample_rate != before) wake = true;
                if (@as(f64, @floatFromInt(p.position)) / sample_rate >= p.end) p.playing = false;
            }
            p.mutex.unlock();
            for (out) |*x| x.* = std.math.clamp(x.*, -1, 1);
            _ = sdl.SDL_PutAudioStreamData(stream, out.ptr, @intCast(n * 4));
            left -= n * 4;
        }
        if (wake) p.loader_wake.set();
    }

    /// Hilo de carga: mantiene decodificado lo que suena entre 5 s antes y 45 s después del cabezal.
    fn loader(p: *Player) void {
        while (true) {
            p.loader_wake.timedWait(500 * std.time.ns_per_ms) catch {};
            p.loader_wake.reset();
            // Qué archivos hacen falta.
            p.mutex.lock();
            const t = @as(f64, @floatFromInt(p.position)) / sample_rate;
            const gen = p.generation;
            var need = std.DynamicBitSetUnmanaged.initEmpty(gpa, p.files.len) catch {
                p.mutex.unlock();
                continue;
            };
            defer need.deinit(gpa);
            for (p.sources) |s| {
                const tail: f64 = if (s.tail) 30 else 0;
                if (s.start <= t + 45 and s.start + s.duration + tail >= t - 5) need.set(s.file);
            }
            // Libera lo que ya no hace falta.
            var to_free: std.ArrayList(*Pcm) = .empty;
            defer to_free.deinit(gpa);
            for (p.pcms, 0..) |*slot, i| if (slot.* != null and !need.isSet(i)) {
                to_free.append(gpa, slot.*.?) catch {};
                slot.* = null;
            };
            // Primero lo que falta y está más cerca.
            var next: ?usize = null;
            var best: f64 = std.math.inf(f64);
            for (p.sources) |s| {
                if (!need.isSet(s.file) or p.pcms[s.file] != null) continue;
                const d = @abs(s.start - t);
                if (d < best) {
                    best = d;
                    next = s.file;
                }
            }
            const path: ?[]u8 = if (next) |i| gpa.dupe(u8, p.files[i]) catch null else null;
            p.mutex.unlock();
            for (to_free.items) |x| freePcm(gpa, x);
            const pth = path orelse continue;
            defer gpa.free(pth);
            const pcm = loadFile(gpa, pth);
            p.mutex.lock();
            if (p.generation == gen and next.? < p.pcms.len and p.pcms[next.?] == null) {
                p.pcms[next.?] = pcm;
            } else if (pcm) |x| freePcm(gpa, x);
            p.mutex.unlock();
            p.loader_wake.set(); // sigue con el siguiente
        }
    }

    /// Reproduce desde `time`. `files` = rutas de audio; las fuentes apuntan a ellas por índice.
    pub fn play(p: *Player, files: []const []const u8, sources: []const Source, timeline_end: f64, time: f64) void {
        p.open();
        const fcopy = gpa.alloc([]u8, files.len) catch return;
        for (files, 0..) |f, i| fcopy[i] = gpa.dupe(u8, f) catch &.{};
        const pcms = gpa.alloc(?*Pcm, files.len) catch return;
        @memset(pcms, null);
        const scopy = gpa.dupe(Source, sources) catch return;

        p.mutex.lock();
        // Reutiliza lo ya cargado de la misma ruta.
        for (p.files, 0..) |old, i| if (p.pcms[i]) |pcm| {
            for (fcopy, 0..) |f, j| if (pcms[j] == null and std.mem.eql(u8, f, old)) {
                pcms[j] = pcm;
                p.pcms[i] = null;
                break;
            };
        };
        const old_files = p.files;
        const old_pcms = p.pcms;
        const old_sources = p.sources;
        p.files = fcopy;
        p.pcms = pcms;
        p.sources = scopy;
        p.generation += 1;
        p.position = @intFromFloat(@max(0, time) * sample_rate);
        p.timeline_end = timeline_end;
        p.end = endTime(scopy, timeline_end) + 0.3;
        p.playing = false;
        p.starting = true;
        p.mutex.unlock();
        if (p.stream) |s| _ = sdl.SDL_ClearAudioStream(s);
        for (old_pcms) |x| if (x) |pcm| freePcm(gpa, pcm);
        for (old_files) |f| gpa.free(f);
        gpa.free(old_files);
        gpa.free(old_pcms);
        gpa.free(old_sources);
        // Empieza cuando esté cargado lo primero que suena (máx. ~1,5 s de espera).
        p.loader_wake.set();
        const th = std.Thread.spawn(.{}, startWhenReady, .{ p, p.generation }) catch {
            p.mutex.lock();
            p.playing = true;
            p.starting = false;
            p.mutex.unlock();
            return;
        };
        th.detach();
    }

    fn startWhenReady(p: *Player, gen: u64) void {
        var waited: u32 = 0;
        while (waited < 75) : (waited += 1) {
            p.mutex.lock();
            if (p.generation != gen or !p.starting) {
                p.mutex.unlock();
                return;
            }
            const t = @as(f64, @floatFromInt(p.position)) / sample_rate;
            var ready = true;
            for (p.sources) |s| {
                if (s.start <= t + 0.5 and s.start + s.duration > t and p.pcms[s.file] == null) ready = false;
            }
            if (ready) {
                p.playing = true;
                p.starting = false;
                p.mutex.unlock();
                return;
            }
            p.mutex.unlock();
            std.Thread.sleep(20 * std.time.ns_per_ms);
        }
        p.mutex.lock();
        if (p.generation == gen and p.starting) {
            p.playing = true;
            p.starting = false;
        }
        p.mutex.unlock();
    }

    pub fn pause(p: *Player) void {
        p.mutex.lock();
        defer p.mutex.unlock();
        p.playing = false;
        p.starting = false;
    }

    pub fn stop(p: *Player) void {
        p.pause();
        if (p.stream) |s| _ = sdl.SDL_ClearAudioStream(s);
    }

    /// Mueve el cabezal sin reproducir.
    pub fn seek(p: *Player, time: f64) void {
        p.mutex.lock();
        defer p.mutex.unlock();
        p.playing = false;
        p.starting = false;
        p.position = @intFromFloat(@max(0, time) * sample_rate);
    }

    /// Sonando (o a punto de sonar, cargando lo primero).
    pub fn isPlaying(p: *Player) bool {
        p.mutex.lock();
        defer p.mutex.unlock();
        return p.playing or p.starting;
    }

    /// Posición del cabezal en la línea de tiempo (s).
    pub fn currentTime(p: *Player) f64 {
        p.mutex.lock();
        defer p.mutex.unlock();
        const t = @as(f64, @floatFromInt(p.position)) / sample_rate;
        return if (p.timeline_end > 0) @min(t, p.timeline_end) else t;
    }
};

// MARK: - Mezcla final

/// Mezcla todo a un WAV estéreo de 16 bits, cargando cada audio solo mientras suena.
/// `progress` (0…1000) se actualiza mientras tanto.
pub fn renderWav(path: []const u8, files: []const []const u8, sources: []const Source, duration: f64, cancelled: *const std.atomic.Value(bool), progress: *std.atomic.Value(u32)) !void {
    const total: u64 = @intFromFloat(@ceil(duration * sample_rate));
    var file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    var wbuf: [64 * 1024]u8 = undefined;
    var fw = file.writer(&wbuf);
    const w = &fw.interface;
    const data_bytes: u32 = @intCast(@min(total * channels * 2, std.math.maxInt(u32) - 64));
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_bytes, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, sample_rate, .little);
    try w.writeInt(u32, sample_rate * channels * 2, .little);
    try w.writeInt(u16, channels * 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_bytes, .little);
    const pcms = try gpa.alloc(?*Pcm, files.len);
    defer gpa.free(pcms);
    @memset(pcms, null);
    defer for (pcms) |x| if (x) |pcm| freePcm(gpa, pcm);
    var buf: [8192]f32 = undefined;
    var pos: u64 = 0;
    while (pos < total) {
        if (cancelled.load(.acquire)) return error.Cancelled;
        const frames: usize = @intCast(@min(buf.len / channels, total - pos));
        const t0 = @as(f64, @floatFromInt(pos)) / sample_rate;
        const t1 = @as(f64, @floatFromInt(pos + frames)) / sample_rate;
        // Carga lo que empieza a sonar y libera lo que ya terminó.
        if (pos % (sample_rate * 2) < frames) {
            var need = try std.DynamicBitSetUnmanaged.initEmpty(gpa, files.len);
            defer need.deinit(gpa);
            for (sources) |s| {
                const tail: f64 = if (s.tail) 30 else 0;
                if (s.start <= t1 + 3 and s.start + s.duration + tail >= t0) need.set(s.file);
            }
            for (pcms, 0..) |*slot, i| {
                if (need.isSet(i) and slot.* == null) slot.* = loadFile(gpa, files[i]);
                if (!need.isSet(i) and slot.* != null) {
                    freePcm(gpa, slot.*.?);
                    slot.* = null;
                }
            }
        }
        const out = buf[0 .. frames * channels];
        @memset(out, 0);
        mix(sources, pcms, pos, out);
        for (out) |x| try w.writeInt(i16, @intFromFloat(std.math.clamp(x, -1, 1) * 32767), .little);
        pos += frames;
        progress.store(@intFromFloat(@as(f64, @floatFromInt(pos)) / @as(f64, @floatFromInt(total)) * 1000), .release);
    }
    try w.flush();
}
