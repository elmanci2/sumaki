//! Emojis en color (Apple Color Emoji vía CoreText) para el texto de dvui.
//! Inter no tiene emojis; dvui pide aquí los que le faltan (parche en vendor/dvui, ver SUMAKI.md).
const std = @import("std");
const dvui = @import("dvui");

const CFRef = ?*anyopaque;
const CGFloat = f64;
const CGPoint = extern struct { x: CGFloat, y: CGFloat };
const CGSize = extern struct { w: CGFloat, h: CGFloat };
const CGRect = extern struct { origin: CGPoint, size: CGSize };

extern "c" fn CFStringCreateWithCString(CFRef, [*:0]const u8, u32) CFRef;
extern "c" fn CFRelease(CFRef) void;
extern "c" fn CTFontCreateWithName(CFRef, CGFloat, ?*const anyopaque) CFRef;
extern "c" fn CTFontGetGlyphsForCharacters(CFRef, [*]const u16, [*]u16, isize) bool;
extern "c" fn CTFontGetBoundingRectsForGlyphs(CFRef, u32, [*]const u16, ?[*]CGRect, isize) CGRect;
extern "c" fn CTFontGetAdvancesForGlyphs(CFRef, u32, [*]const u16, ?[*]CGSize, isize) f64;
extern "c" fn CTFontDrawGlyphs(CFRef, [*]const u16, [*]const CGPoint, usize, CFRef) void;
extern "c" fn CGColorSpaceCreateWithName(CFRef) CFRef;
extern "c" fn CGColorSpaceRelease(CFRef) void;
extern "c" fn CGBitmapContextCreate(?*anyopaque, usize, usize, usize, usize, CFRef, u32) CFRef;
extern "c" fn CGContextRelease(CFRef) void;
extern "c" const kCGColorSpaceSRGB: CFRef;

const kCFStringEncodingUTF8: u32 = 0x08000100;
const kCGImageAlphaPremultipliedLast: u32 = 1;

/// Una fuente por tamaño (pocos tamaños distintos en la app). Solo desde el hilo de la interfaz.
var fonts: [16]struct { px: f32, font: CFRef } = undefined;
var font_count: usize = 0;

fn emojiFont(px: f32) CFRef {
    for (fonts[0..font_count]) |f| if (f.px == px) return f.font;
    const name = CFStringCreateWithCString(null, "AppleColorEmoji", kCFStringEncodingUTF8) orelse return null;
    defer CFRelease(name);
    const font = CTFontCreateWithName(name, px, null) orelse return null;
    if (font_count == fonts.len) {
        CFRelease(fonts[0].font);
        std.mem.copyForwards(@TypeOf(fonts[0]), fonts[0 .. fonts.len - 1], fonts[1..]);
        font_count -= 1;
    }
    fonts[font_count] = .{ .px = px, .font = font };
    font_count += 1;
    return font;
}

fn glyph(font: CFRef, codepoint: u32) ?u16 {
    var units: [2]u16 = undefined;
    const n: usize = if (codepoint >= 0x10000) blk: {
        const v = codepoint - 0x10000;
        units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
        break :blk 2;
    } else blk: {
        units[0] = @intCast(codepoint);
        break :blk 1;
    };
    var glyphs: [2]u16 = .{ 0, 0 };
    if (!CTFontGetGlyphsForCharacters(font, &units, &glyphs, @intCast(n)) or glyphs[0] == 0) return null;
    return glyphs[0];
}

const Box = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

fn box(font: CFRef, g: u16) Box {
    var r: CGRect = undefined;
    _ = CTFontGetBoundingRectsForGlyphs(font, 0, &[_]u16{g}, @ptrCast(&r), 1);
    return .{ .x0 = @floor(r.origin.x), .y0 = @floor(r.origin.y), .x1 = @ceil(r.origin.x + r.size.w), .y1 = @ceil(r.origin.y + r.size.h) };
}

fn metrics(codepoint: u32, px: f32) ?dvui.Font.ColorGlyphs.Metrics {
    const font = emojiFont(px) orelse return null;
    const g = glyph(font, codepoint) orelse return null;
    const b = box(font, g);
    if (b.x1 <= b.x0 or b.y1 <= b.y0) return null;
    var adv: CGSize = undefined;
    _ = CTFontGetAdvancesForGlyphs(font, 0, &[_]u16{g}, @ptrCast(&adv), 1);
    return .{
        .advance = @floatCast(adv.w),
        .leftBearing = @floatCast(b.x0),
        .topBearing = @floatCast(b.y1),
        .w = @floatCast(b.x1 - b.x0),
        .h = @floatCast(b.y1 - b.y0),
    };
}

fn render(codepoint: u32, px: f32, w: u32, h: u32, out: [*]dvui.Color.PMA, stride: usize) void {
    const font = emojiFont(px) orelse return;
    const g = glyph(font, codepoint) orelse return;
    const b = box(font, g);
    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse return;
    defer CGColorSpaceRelease(space);
    // La primera fila en memoria es la de arriba; CoreGraphics dibuja con el origen abajo.
    const ctx = CGBitmapContextCreate(out, w, h, 8, stride * 4, space, kCGImageAlphaPremultipliedLast) orelse return;
    defer CGContextRelease(ctx);
    CTFontDrawGlyphs(font, &[_]u16{g}, &[_]CGPoint{.{ .x = -b.x0, .y = -b.y0 }}, 1, ctx);
}

pub fn setup() void {
    dvui.Font.color_glyphs = .{ .metrics = metrics, .render = render };
}
