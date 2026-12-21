//! Utilidades de texto UTF-8 (equivalentes a las de Foundation que usaba la app Swift).
const std = @import("std");

pub const Allocator = std.mem.Allocator;

/// Espacios ASCII + no separable.
pub fn isSpace(c: u21) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0C, 0xA0, 0x2002...0x200B, 0x3000 => true,
        else => false,
    };
}

/// Recorta espacios (incluido salto de línea) por los dos lados.
pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0B\x0C");
}

/// Recorta solo espacios y tabuladores (sin saltos de línea).
pub fn trimSpaces(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

/// Número de caracteres (code points), como `String.count` aproximado.
pub fn charCount(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Primer code point de `s` y su longitud en bytes.
pub fn firstCp(s: []const u8) ?struct { cp: u21, len: usize } {
    if (s.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = s[0], .len = 1 };
    if (n > s.len) return .{ .cp = s[0], .len = 1 };
    const cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .cp = s[0], .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Último code point de `s` y su longitud.
pub fn lastCp(s: []const u8) ?struct { cp: u21, len: usize } {
    if (s.len == 0) return null;
    var i = s.len - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    const r = firstCp(s[i..]) orelse return null;
    return .{ .cp = r.cp, .len = s.len - i };
}

/// Letras: ASCII y cualquier carácter no ASCII que no sea puntuación/espacio común.
pub fn isLetter(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphabetic(@intCast(c));
    return switch (c) {
        0xA0...0xBF, 0x2000...0x206F, 0x3000...0x303F, 0xFF01...0xFF0F, 0xFF1A...0xFF20 => false,
        else => true,
    };
}

pub fn isDigit(c: u21) bool {
    return c >= '0' and c <= '9';
}

/// Recorta por la izquierda mientras `pred` se cumpla.
pub fn dropWhile(s: []const u8, comptime pred: fn (u21) bool) []const u8 {
    var i: usize = 0;
    while (firstCp(s[i..])) |r| {
        if (!pred(r.cp)) break;
        i += r.len;
    }
    return s[i..];
}

/// Prefijo mientras `pred` se cumpla.
pub fn prefixWhile(s: []const u8, comptime pred: fn (u21) bool) []const u8 {
    var i: usize = 0;
    while (firstCp(s[i..])) |r| {
        if (!pred(r.cp)) break;
        i += r.len;
    }
    return s[0..i];
}

/// Recorta por los dos lados los code points que estén en `set`.
pub fn trimSet(s: []const u8, set: []const u21) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (firstCp(s[start..end])) |r| {
        if (std.mem.indexOfScalar(u21, set, r.cp) == null) break;
        start += r.len;
    }
    while (end > start) {
        const r = lastCp(s[start..end]) orelse break;
        if (std.mem.indexOfScalar(u21, set, r.cp) == null) break;
        end -= r.len;
    }
    return s[start..end];
}

pub fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Mayúsculas sin tildes (solo letras latinas comunes): "Título" → "TITULO".
pub fn foldUpper(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (firstCp(s[i..])) |r| : (i += r.len) {
        const c: u21 = switch (r.cp) {
            'á', 'à', 'ä', 'â', 'Á', 'À', 'Ä', 'Â' => 'A',
            'é', 'è', 'ë', 'ê', 'É', 'È', 'Ë', 'Ê' => 'E',
            'í', 'ì', 'ï', 'î', 'Í', 'Ì', 'Ï', 'Î' => 'I',
            'ó', 'ò', 'ö', 'ô', 'Ó', 'Ò', 'Ö', 'Ô' => 'O',
            'ú', 'ù', 'ü', 'û', 'Ú', 'Ù', 'Ü', 'Û' => 'U',
            'ñ', 'Ñ' => 'N',
            else => r.cp,
        };
        if (c < 0x80) {
            try out.append(a, std.ascii.toUpper(@intCast(c)));
        } else {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(c, &buf);
            try out.appendSlice(a, buf[0..n]);
        }
    }
    return out.toOwnedSlice(a);
}

/// Divide por `sep` (cadena) devolviendo todas las partes.
pub fn splitAll(a: Allocator, s: []const u8, sep: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |p| try list.append(a, p);
    return list.toOwnedSlice(a);
}

/// Líneas (separadas por \n, quitando \r final).
pub fn lines(a: Allocator, s: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| try list.append(a, std.mem.trimRight(u8, l, "\r"));
    return list.toOwnedSlice(a);
}

/// Une con separador.
pub fn join(a: Allocator, parts: []const []const u8, sep: []const u8) ![]u8 {
    return std.mem.join(a, sep, parts);
}

/// Sustituye todas las apariciones.
pub fn replace(a: Allocator, s: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, a, s, needle, with);
}

/// Quita las etiquetas [ ... ] (sin saltos de línea dentro).
pub fn stripTags(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, s, i, ']')) |close| {
                if (std.mem.indexOfScalar(u8, s[i..close], '\n') == null) {
                    i = close + 1;
                    continue;
                }
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Palabras separadas por espacios.
pub fn wordCount(s: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |_| n += 1;
    return n;
}

extern "c" fn snprintf(buf: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;

/// Un decimal con el redondeo de C (`%.1f`), igual que `String(format:)` en Swift.
pub fn oneDecimal(buf: []u8, d: f64) []const u8 {
    const n = snprintf(buf.ptr, buf.len, "%.1f", d);
    if (n < 0) return "";
    return buf[0..@min(@as(usize, @intCast(n)), buf.len - 1)];
}

/// "6" o "2.5" (como `PauseMarker.secondsText`).
pub fn secondsText(buf: []u8, d: f64) []const u8 {
    if (@round(d) == d) return std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(d))}) catch "";
    return oneDecimal(buf, d);
}

/// 75.4 → "1:15"
pub fn formatTime(buf: []u8, seconds: f64) []const u8 {
    const total: u64 = @intFromFloat(@floor(@max(seconds, 0)));
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ total / 60, total % 60 }) catch "";
}

/// "3 s", "1,5 s" (como `formatSeconds` en Swift, con coma decimal en español).
pub fn formatSeconds(buf: []u8, s: f64) []const u8 {
    if (@round(s) == s) return std.fmt.bufPrint(buf, "{d} s", .{@as(i64, @intFromFloat(s))}) catch "";
    var tmp: [32]u8 = undefined;
    const t = oneDecimal(&tmp, s);
    const n = @min(t.len, buf.len - 2);
    @memcpy(buf[0..n], t[0..n]);
    for (buf[0..n]) |*c| if (c.* == '.') {
        c.* = ',';
    };
    buf[n] = ' ';
    buf[n + 1] = 's';
    return buf[0 .. n + 2];
}

/// Número con separador de miles español: 5194 → "5.194".
pub fn thousands(buf: []u8, n: usize) []const u8 {
    var tmp: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch return "";
    if (digits.len <= 3) {
        @memcpy(buf[0..digits.len], digits);
        return buf[0..digits.len];
    }
    var o: usize = 0;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            buf[o] = '.';
            o += 1;
        }
        buf[o] = d;
        o += 1;
    }
    return buf[0..o];
}

test "trimSet y foldUpper" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("hola", trimSet("…hola.»", &.{ '.', '…', '»' }));
    const f = try foldUpper(a, "Título");
    defer a.free(f);
    try std.testing.expectEqualStrings("TITULO", f);
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1,5 s", formatSeconds(&b, 1.5));
    try std.testing.expectEqualStrings("5.194", thousands(&b, 5194));
    try std.testing.expectEqualStrings("0.8", secondsText(&b, 0.85));
}

extern "c" fn localtime_r(t: *const i64, out: *anyopaque) ?*anyopaque;
extern "c" fn strftime(buf: [*]u8, max: usize, format: [*:0]const u8, tm: *const anyopaque) usize;

/// Hora local "14:05" (como `.formatted(date: .omitted, time: .shortened)`).
pub fn clockTime(buf: []u8, unix: f64) []const u8 {
    var tm: [128]u8 align(16) = undefined;
    const t: i64 = @intFromFloat(unix);
    if (localtime_r(&t, &tm) == null) return "";
    const n = strftime(buf.ptr, buf.len, "%H:%M", &tm);
    return buf[0..n];
}
