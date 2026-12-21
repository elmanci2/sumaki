//! Cliente de IA para varios proveedores (AIProvider.swift + AIClient.swift). Una petición, sin streaming.
const std = @import("std");
const http = @import("../net/http.zig");
const store = @import("../core/store.zig");

const Allocator = std.mem.Allocator;

pub const Provider = enum {
    claude,
    openAI,
    gemini,
    ollama,

    pub const all = [_]Provider{ .claude, .openAI, .gemini, .ollama };

    pub fn title(p: Provider) []const u8 {
        return switch (p) {
            .claude => "Claude",
            .openAI => "OpenAI",
            .gemini => "Gemini",
            .ollama => "Ollama (local)",
        };
    }

    pub fn defaultModel(p: Provider) []const u8 {
        return switch (p) {
            .claude => "claude-sonnet-5-5",
            .openAI => "gpt-4o",
            .gemini => "gemini-2.5-pro",
            .ollama => "llama3",
        };
    }

    pub fn needsKey(p: Provider) bool {
        return p != .ollama;
    }

    pub fn keyPlaceholder(p: Provider) []const u8 {
        return switch (p) {
            .claude => "sk-ant-…",
            .openAI => "sk-…",
            .gemini => "AIza…",
            .ollama => "",
        };
    }

    pub fn fromString(s: []const u8) ?Provider {
        return std.meta.stringToEnum(Provider, s);
    }
};

pub const default_max_tokens: i64 = 16000;
pub const default_temperature: f64 = 0.8;
pub const default_ollama_url = "http://localhost:11434";

/// Lo que hay configurado en Ajustes → AI Provider (copiado: se puede usar en otro hilo).
pub const Settings = struct {
    provider: Provider,
    model: []const u8,
    api_key: []const u8,
    ollama_url: []const u8,
    temperature: f64,
    max_tokens: i64,

    pub fn modelKey(buf: []u8, p: Provider) []const u8 {
        return std.fmt.bufPrint(buf, "ai.model.{s}", .{@tagName(p)}) catch "";
    }

    pub fn current(a: Allocator, prefs: *store.Prefs) !Settings {
        const p = Provider.fromString(prefs.str("ai.provider", "")) orelse .claude;
        return forProvider(a, prefs, p);
    }

    /// Ajustes con otro proveedor (su key y su modelo guardados).
    pub fn forProvider(a: Allocator, prefs: *store.Prefs, p: Provider) !Settings {
        var kb: [64]u8 = undefined;
        const saved = std.mem.trim(u8, prefs.str(modelKey(&kb, p), ""), " \t\n");
        return .{
            .provider = p,
            .model = try a.dupe(u8, if (saved.len == 0) p.defaultModel() else saved),
            .api_key = try a.dupe(u8, store.Keys.read(a, @tagName(p))),
            .ollama_url = try a.dupe(u8, prefs.str("ai.ollamaURL", default_ollama_url)),
            .temperature = prefs.float("ai.temperature", default_temperature),
            .max_tokens = prefs.int("ai.maxTokens", default_max_tokens),
        };
    }
};

pub const Result = struct {
    text: []const u8,
    /// La respuesta se cortó por el límite de tokens.
    truncated: bool,
};

pub const Error = error{ MissingKey, Http, EmptyResponse, BadResponse, Cancelled };

/// Mensaje legible del último error (por hilo).
pub threadlocal var last_error: [600]u8 = undefined;
pub threadlocal var last_error_len: usize = 0;

pub fn errorMessage() []const u8 {
    return last_error[0..last_error_len];
}

fn setError(comptime f: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&last_error, f, args) catch last_error[0..];
    last_error_len = s.len;
}

pub fn complete(a: Allocator, s: Settings, system: []const u8, prompt: []const u8) !Result {
    if (s.provider.needsKey() and s.api_key.len == 0) {
        setError("Falta la API key de {s}. Añádela en Ajustes → AI Provider.", .{s.provider.title()});
        return error.MissingKey;
    }
    var headers: std.ArrayList(http.Header) = .empty;
    try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
    var url: []const u8 = undefined;
    var out: std.Io.Writer.Allocating = .init(a);
    var j: std.json.Stringify = .{ .writer = &out.writer };

    switch (s.provider) {
        .claude => {
            url = "https://api.anthropic.com/v1/messages";
            try headers.append(a, .{ .name = "x-api-key", .value = s.api_key });
            try headers.append(a, .{ .name = "anthropic-version", .value = "2023-06-01" });
            try j.write(.{
                .model = s.model,
                .max_tokens = s.max_tokens,
                .temperature = s.temperature,
                .system = system,
                .messages = &[_]struct { role: []const u8, content: []const u8 }{.{ .role = "user", .content = prompt }},
            });
        },
        .openAI => {
            url = "https://api.openai.com/v1/chat/completions";
            try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{s.api_key}) });
            try j.write(.{
                .model = s.model,
                .max_completion_tokens = s.max_tokens,
                .temperature = s.temperature,
                .messages = &[_]struct { role: []const u8, content: []const u8 }{
                    .{ .role = "system", .content = system },
                    .{ .role = "user", .content = prompt },
                },
            });
        },
        .gemini => {
            url = try std.fmt.allocPrint(a, "https://generativelanguage.googleapis.com/v1beta/models/{s}:generateContent", .{s.model});
            try headers.append(a, .{ .name = "x-goog-api-key", .value = s.api_key });
            const Part = struct { text: []const u8 };
            try j.write(.{
                .systemInstruction = .{ .parts = &[_]Part{.{ .text = system }} },
                .contents = &[_]struct { role: []const u8, parts: []const Part }{.{ .role = "user", .parts = &[_]Part{.{ .text = prompt }} }},
                .generationConfig = .{ .temperature = s.temperature, .maxOutputTokens = s.max_tokens },
            });
        },
        .ollama => {
            const base = std.mem.trim(u8, std.mem.trim(u8, s.ollama_url, " \t\n"), "/");
            url = try std.fmt.allocPrint(a, "{s}/api/chat", .{base});
            try j.write(.{
                .model = s.model,
                .stream = false,
                .options = .{ .temperature = s.temperature, .num_predict = s.max_tokens },
                .messages = &[_]struct { role: []const u8, content: []const u8 }{
                    .{ .role = "system", .content = system },
                    .{ .role = "user", .content = prompt },
                },
            });
        },
    }

    const resp = http.post(a, url, headers.items, out.written()) catch |e| {
        setError("No se pudo conectar con {s}: {s}", .{ s.provider.title(), @errorName(e) });
        return error.Http;
    };
    if (!resp.ok()) {
        setError("Error {d} del proveedor: {s}", .{ resp.status, providerError(a, resp.body) });
        return error.Http;
    }
    const r = try parse(a, s.provider, resp.body);
    if (std.mem.trim(u8, r.text, " \t\r\n").len == 0) {
        setError("El proveedor respondió sin texto.", .{});
        return error.EmptyResponse;
    }
    return r;
}

fn parse(a: Allocator, p: Provider, body: []const u8) !Result {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch {
        setError("Respuesta no válida del proveedor.", .{});
        return error.BadResponse;
    };
    var text: std.ArrayList(u8) = .empty;
    var truncated = false;
    switch (p) {
        .claude => {
            if (get(v, "content")) |content| if (content == .array) for (content.array.items) |blk| {
                if (str(get(blk, "type")) != null and std.mem.eql(u8, str(get(blk, "type")).?, "text")) {
                    try text.appendSlice(a, str(get(blk, "text")) orelse "");
                }
            };
            truncated = eq(str(get(v, "stop_reason")), "max_tokens");
        },
        .openAI => {
            if (first(get(v, "choices"))) |choice| {
                try text.appendSlice(a, str(get(get(choice, "message") orelse .null, "content")) orelse "");
                truncated = eq(str(get(choice, "finish_reason")), "length");
            }
        },
        .gemini => {
            if (first(get(v, "candidates"))) |cand| {
                if (get(get(cand, "content") orelse .null, "parts")) |parts| if (parts == .array) for (parts.array.items) |part| {
                    try text.appendSlice(a, str(get(part, "text")) orelse "");
                };
                truncated = eq(str(get(cand, "finishReason")), "MAX_TOKENS");
            }
        },
        .ollama => {
            try text.appendSlice(a, str(get(get(v, "message") orelse .null, "content")) orelse "");
            truncated = eq(str(get(v, "done_reason")), "length");
        },
    }
    return .{ .text = try text.toOwnedSlice(a), .truncated = truncated };
}

fn providerError(a: Allocator, body: []const u8) []const u8 {
    if (std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})) |v| {
        if (get(v, "error")) |e| {
            if (str(get(e, "message"))) |m| return m;
            if (e == .string) return e.string;
        }
    } else |_| {}
    if (body.len == 0) return "sin detalles";
    return body[0..@min(body.len, 300)];
}

// MARK: - JSON

pub fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

pub fn num(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn first(v: ?std.json.Value) ?std.json.Value {
    const x = v orelse return null;
    if (x != .array or x.array.items.len == 0) return null;
    return x.array.items[0];
}

fn eq(a: ?[]const u8, b: []const u8) bool {
    return if (a) |x| std.mem.eql(u8, x, b) else false;
}

/// Sustituye `{{clave}}` por su valor.
pub fn render(a: Allocator, template: []const u8, vars: []const [2][]const u8) ![]const u8 {
    var out: []const u8 = template;
    for (vars) |kv| {
        const key = try std.fmt.allocPrint(a, "{{{{{s}}}}}", .{kv[0]});
        out = try std.mem.replaceOwned(u8, a, out, key, kv[1]);
    }
    return out;
}
