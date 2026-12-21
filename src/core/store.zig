//! Persistencia: carpeta de datos por plataforma, ajustes (como UserDefaults), API keys y biblioteca.
//! En macOS usa la misma carpeta que la app Swift (Application Support/Sumaki), así se comparten
//! los audios, los videos y `apikeys.json`.
const std = @import("std");
const builtin = @import("builtin");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;

// MARK: - Carpetas

var data_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var data_dir_len: usize = 0;

/// Carpeta de datos de la app (se crea si no existe).
pub fn dataDir() []const u8 {
    if (data_dir_len > 0) return data_dir_buf[0..data_dir_len];
    var tmp: [std.fs.max_path_bytes]u8 = undefined;
    const dir: []const u8 = blk: {
        if (std.posix.getenv("SUMAKI_DATA_DIR")) |d| break :blk d;
        switch (builtin.os.tag) {
            .macos, .ios => {
                const home = std.posix.getenv("HOME") orelse ".";
                break :blk std.fmt.bufPrint(&tmp, "{s}/Library/Application Support/Sumaki", .{home}) catch ".";
            },
            .windows => {
                break :blk std.fmt.bufPrint(&tmp, "{s}\\Sumaki", .{std.process.getenvW(std.unicode.utf8ToUtf16LeStringLiteral("APPDATA")) orelse "."}) catch ".";
            },
            else => {
                if (std.posix.getenv("XDG_DATA_HOME")) |x| break :blk std.fmt.bufPrint(&tmp, "{s}/sumaki", .{x}) catch ".";
                const home = std.posix.getenv("HOME") orelse ".";
                break :blk std.fmt.bufPrint(&tmp, "{s}/.local/share/sumaki", .{home}) catch ".";
            },
        }
    };
    @memcpy(data_dir_buf[0..dir.len], dir);
    data_dir_len = dir.len;
    std.fs.cwd().makePath(dir) catch {};
    return dir;
}

/// Ruta dentro de la carpeta de datos ("Audio/x.mp3").
pub fn path(a: Allocator, rel: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ dataDir(), rel });
}

pub fn subdir(a: Allocator, name: []const u8) ![]u8 {
    const p = try path(a, name);
    std.fs.cwd().makePath(p) catch {};
    return p;
}

pub fn fileExists(p: []const u8) bool {
    std.fs.cwd().access(p, .{}) catch return false;
    return true;
}

pub fn readFile(a: Allocator, p: []const u8, max: usize) ![]u8 {
    return std.fs.cwd().readFileAlloc(a, p, max);
}

/// Escritura atómica (archivo temporal + renombrar).
pub fn writeFileAtomic(p: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}.tmp", .{p});
    {
        const f = try std.fs.cwd().createFile(tmp, .{ .truncate = true, .mode = if (builtin.os.tag == .windows) 0 else 0o600 });
        defer f.close();
        try f.writeAll(data);
    }
    try std.fs.cwd().rename(tmp, p);
}

pub fn deleteFile(p: []const u8) void {
    std.fs.cwd().deleteFile(p) catch {};
}

// MARK: - Archivos de audio y video

pub fn audioPath(a: Allocator, take: model.Take) ![]u8 {
    const dir = try subdir(a, "Audio");
    return std.fmt.allocPrint(a, "{s}{c}{s}.{s}", .{ dir, std.fs.path.sep, take.takeID, take.ext });
}

pub fn videoPath(a: Allocator, name: []const u8) !?[]u8 {
    if (name.len == 0) return null;
    const dir = try subdir(a, "Video");
    return try std.fs.path.join(a, &.{ dir, name });
}

pub fn videoExists(a: Allocator, name: []const u8) bool {
    const p = (videoPath(a, name) catch return false) orelse return false;
    return fileExists(p);
}

// MARK: - Ajustes (equivalente a UserDefaults)

/// Valores sueltos guardados en settings.json.
pub const Prefs = struct {
    gpa: Allocator,
    map: std.StringArrayHashMapUnmanaged(std.json.Value) = .empty,
    arena: std.heap.ArenaAllocator,
    dirty: bool = false,

    pub fn init(gpa: Allocator) Prefs {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(p: *Prefs) void {
        p.map.deinit(p.gpa);
        p.arena.deinit();
    }

    fn file(a: Allocator) ![]u8 {
        return path(a, "settings.json");
    }

    pub fn load(p: *Prefs) void {
        const a = p.arena.allocator();
        const f = file(a) catch return;
        const data = readFile(a, f, 4 << 20) catch return;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch return;
        if (v != .object) return;
        var it = v.object.iterator();
        while (it.next()) |e| p.map.put(p.gpa, e.key_ptr.*, e.value_ptr.*) catch {};
    }

    pub fn save(p: *Prefs) void {
        if (!p.dirty) return;
        p.dirty = false;
        var buf: std.Io.Writer.Allocating = .init(p.gpa);
        defer buf.deinit();
        var s: std.json.Stringify = .{ .writer = &buf.writer, .options = .{ .whitespace = .indent_2 } };
        s.beginObject() catch return;
        var it = p.map.iterator();
        while (it.next()) |e| {
            s.objectField(e.key_ptr.*) catch return;
            s.write(e.value_ptr.*) catch return;
        }
        s.endObject() catch return;
        const f = file(p.gpa) catch return;
        defer p.gpa.free(f);
        writeFileAtomic(f, buf.written()) catch {};
    }

    pub fn str(p: *Prefs, key: []const u8, default: []const u8) []const u8 {
        const v = p.map.get(key) orelse return default;
        return if (v == .string) v.string else default;
    }

    pub fn int(p: *Prefs, key: []const u8, default: i64) i64 {
        const v = p.map.get(key) orelse return default;
        return switch (v) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => default,
        };
    }

    pub fn float(p: *Prefs, key: []const u8, default: f64) f64 {
        const v = p.map.get(key) orelse return default;
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => default,
        };
    }

    pub fn boolean(p: *Prefs, key: []const u8, default: bool) bool {
        const v = p.map.get(key) orelse return default;
        return if (v == .bool) v.bool else default;
    }

    pub fn has(p: *Prefs, key: []const u8) bool {
        return p.map.contains(key);
    }

    fn put(p: *Prefs, key: []const u8, v: std.json.Value) void {
        const a = p.arena.allocator();
        const k = if (p.map.getKey(key)) |existing| existing else (a.dupe(u8, key) catch return);
        p.map.put(p.gpa, k, v) catch return;
        p.dirty = true;
    }

    pub fn setStr(p: *Prefs, key: []const u8, v: []const u8) void {
        if (std.mem.eql(u8, p.str(key, "\x00"), v)) return;
        p.put(key, .{ .string = p.arena.allocator().dupe(u8, v) catch return });
    }
    pub fn setInt(p: *Prefs, key: []const u8, v: i64) void {
        if (p.has(key) and p.int(key, 0) == v) return;
        p.put(key, .{ .integer = v });
    }
    pub fn setFloat(p: *Prefs, key: []const u8, v: f64) void {
        if (p.has(key) and p.float(key, 0) == v) return;
        p.put(key, .{ .float = v });
    }
    pub fn setBool(p: *Prefs, key: []const u8, v: bool) void {
        if (p.has(key) and p.boolean(key, !v) == v) return;
        p.put(key, .{ .bool = v });
    }
    pub fn remove(p: *Prefs, key: []const u8) void {
        if (p.map.swapRemove(key)) p.dirty = true;
    }
};

// MARK: - API keys (apikeys.json, permisos 600, sin cifrar: uso personal)

pub const Keys = struct {
    pub fn read(a: Allocator, account: []const u8) []const u8 {
        const f = path(a, "apikeys.json") catch return "";
        const data = readFile(a, f, 1 << 20) catch return "";
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch return "";
        if (v != .object) return "";
        const k = v.object.get(account) orelse return "";
        return if (k == .string) k.string else "";
    }

    /// Guarda la key; vacía = la borra.
    pub fn save(gpa: Allocator, account: []const u8, value: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const f = try path(a, "apikeys.json");
        var obj: std.json.ObjectMap = .init(a);
        if (readFile(a, f, 1 << 20)) |data| {
            if (std.json.parseFromSliceLeaky(std.json.Value, a, data, .{})) |v| {
                if (v == .object) obj = v.object;
            } else |_| {}
        } else |_| {}
        if (value.len == 0) _ = obj.orderedRemove(account) else try obj.put(account, .{ .string = value });
        const out = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{});
        try writeFileAtomic(f, out);
    }
};

// MARK: - Biblioteca

pub const LibraryStore = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    lib: model.Library = .{},
    dirty: bool = false,
    last_save_ms: i64 = 0,

    pub fn init(gpa: Allocator) LibraryStore {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(s: *LibraryStore) void {
        s.arena.deinit();
    }

    pub fn allocator(s: *LibraryStore) Allocator {
        return s.arena.allocator();
    }

    fn file(a: Allocator) ![]u8 {
        return path(a, "library.json");
    }

    pub fn load(s: *LibraryStore) !void {
        const a = s.arena.allocator();
        const f = try file(a);
        const data = readFile(a, f, 512 << 20) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        s.lib = try std.json.parseFromSliceLeaky(model.Library, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        for (s.lib.projects) |*p| for (p.stories) |*st| {
            if (st.document) |d| st.document = try d.inferringQuestionPauses(a);
        };
    }

    pub fn markDirty(s: *LibraryStore) void {
        s.dirty = true;
    }

    /// Guarda y compacta: serializa, escribe y vuelve a leer en un arena nuevo.
    pub fn save(s: *LibraryStore) !void {
        s.dirty = false;
        s.last_save_ms = std.time.milliTimestamp();
        const json = try std.json.Stringify.valueAlloc(s.gpa, s.lib, .{ .emit_null_optional_fields = false });
        defer s.gpa.free(json);
        const f = try file(s.gpa);
        defer s.gpa.free(f);
        try writeFileAtomic(f, json);
    }

    /// Libera la memoria acumulada por las ediciones (invalida punteros a la biblioteca).
    pub fn compact(s: *LibraryStore) !void {
        const json = try std.json.Stringify.valueAlloc(s.gpa, s.lib, .{ .emit_null_optional_fields = false });
        defer s.gpa.free(json);
        var fresh = std.heap.ArenaAllocator.init(s.gpa);
        errdefer fresh.deinit();
        const lib = try std.json.parseFromSliceLeaky(model.Library, fresh.allocator(), json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        s.arena.deinit();
        s.arena = fresh;
        s.lib = lib;
    }

    /// Guarda si hay cambios y ha pasado un rato desde el último guardado.
    pub fn autosave(s: *LibraryStore) void {
        if (!s.dirty) return;
        if (std.time.milliTimestamp() - s.last_save_ms < 800) return;
        s.save() catch |e| std.log.err("no se pudo guardar la biblioteca: {}", .{e});
    }
};
