//! Paneles y vistas nativos de macOS (AppKit/AVKit por mensajes Objective-C):
//! abrir imagen, elegir carpeta, guardar como, mostrar en Finder, reproductor de video
//! integrado en la ventana y arrastrar y soltar archivos.
const std = @import("std");
const dvui = @import("dvui");
const m = @import("objc.zig");
const sdl = dvui.backend.c;
const Obj = m.Obj;
const Sel = m.Sel;

const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const NSRect = extern struct { origin: Point, size: Size };

fn array(items: []const Obj) Obj {
    return m.send(fn (Obj, Sel, [*]const Obj, usize) callconv(.c) Obj)(m.cls("NSArray"), m.sel("arrayWithObjects:count:"), items.ptr, items.len);
}

fn pathOf(a: std.mem.Allocator, url: Obj) ?[]u8 {
    if (url == null) return null;
    const p = m.utf8(m.get(url, "path"));
    if (p.len == 0) return null;
    return a.dupe(u8, p) catch null;
}

fn runModal(panel: Obj) bool {
    return m.send(fn (Obj, Sel) callconv(.c) isize)(panel, m.sel("runModal")) == 1;
}

/// Elegir una imagen (png, jpg, heic…). Devuelve la ruta.
pub fn openImage(a: std.mem.Allocator) ?[]u8 {
    const pool = m.pool();
    defer m.action(pool, "drain");
    const panel = m.get(m.cls("NSOpenPanel"), "openPanel");
    m.setBool(panel, "setCanChooseFiles:", true);
    m.setBool(panel, "setCanChooseDirectories:", false);
    m.setBool(panel, "setAllowsMultipleSelection:", false);
    const types = [_]Obj{ m.str("png"), m.str("jpg"), m.str("jpeg"), m.str("heic"), m.str("heif"), m.str("webp"), m.str("tiff"), m.str("tif"), m.str("gif"), m.str("bmp") };
    m.set(panel, "setAllowedFileTypes:", array(&types));
    if (!runModal(panel)) return null;
    return pathOf(a, m.get(panel, "URL"));
}

/// Elegir una carpeta (Ajustes → Export).
pub fn chooseFolder(a: std.mem.Allocator, prompt: [*:0]const u8) ?[]u8 {
    const pool = m.pool();
    defer m.action(pool, "drain");
    const panel = m.get(m.cls("NSOpenPanel"), "openPanel");
    m.setBool(panel, "setCanChooseFiles:", false);
    m.setBool(panel, "setCanChooseDirectories:", true);
    m.setBool(panel, "setCanCreateDirectories:", true);
    m.setBool(panel, "setAllowsMultipleSelection:", false);
    m.set(panel, "setPrompt:", m.str(prompt));
    if (!runModal(panel)) return null;
    return pathOf(a, m.get(panel, "URL"));
}

/// "Guardar como…" con un nombre y una carpeta propuestos.
pub fn savePanel(a: std.mem.Allocator, directory: ?[]const u8, name: []const u8) ?[]u8 {
    const pool = m.pool();
    defer m.action(pool, "drain");
    const panel = m.get(m.cls("NSSavePanel"), "savePanel");
    const types = [_]Obj{m.str("mp4")};
    m.set(panel, "setAllowedFileTypes:", array(&types));
    if (directory) |d| if (m.url(a, d)) |u| m.set(panel, "setDirectoryURL:", u) else |_| {};
    const z = a.dupeZ(u8, name) catch return null;
    defer a.free(z);
    m.set(panel, "setNameFieldStringValue:", m.str(z));
    if (!runModal(panel)) return null;
    return pathOf(a, m.get(panel, "URL"));
}

/// Abre Finder con el archivo (o la carpeta) seleccionado.
pub fn reveal(a: std.mem.Allocator, path: []const u8) void {
    const pool = m.pool();
    defer m.action(pool, "drain");
    const u = m.url(a, path) catch return;
    const ws = m.get(m.cls("NSWorkspace"), "sharedWorkspace");
    const items = [_]Obj{u};
    m.set(ws, "activateFileViewerSelectingURLs:", array(&items));
}

// MARK: - Arrastrar y soltar

var dropped_buf: [4096]u8 = undefined;
var dropped_len: usize = 0;
var has_drop = false;

fn eventWatch(_: ?*anyopaque, event: [*c]sdl.SDL_Event) callconv(.c) bool {
    if (event.*.type == sdl.SDL_EVENT_DROP_FILE) {
        if (event.*.drop.data) |d| {
            const s = std.mem.span(d);
            dropped_len = @min(s.len, dropped_buf.len);
            @memcpy(dropped_buf[0..dropped_len], s[0..dropped_len]);
            has_drop = true;
        }
    }
    return true;
}

pub fn setup() void {
    _ = sdl.SDL_AddEventWatch(eventWatch, null);
}

/// Archivo soltado sobre la ventana desde el último fotograma (y el punto donde se soltó).
pub fn takeDrop() ?[]const u8 {
    if (!has_drop) return null;
    has_drop = false;
    return dropped_buf[0..dropped_len];
}

// MARK: - Reproductor integrado

/// AVPlayerView colocado sobre la ventana, en el rectángulo que ocupa su sitio en la interfaz.
var player_view: Obj = null;
var player_path: [4096]u8 = undefined;
var player_path_len: usize = 0;
var shown_this_frame = false;

fn contentView(win: *dvui.Window) Obj {
    const window: *sdl.SDL_Window = win.backend.impl.window;
    const props = sdl.SDL_GetWindowProperties(window);
    const ns: Obj = sdl.SDL_GetPointerProperty(props, sdl.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null);
    if (ns == null) return null;
    return m.get(ns, "contentView");
}

/// Muestra (o mueve) el reproductor del video en `r` (coordenadas naturales de la ventana).
pub fn showPlayer(a: std.mem.Allocator, path: []const u8, r: dvui.Rect.Natural) void {
    shown_this_frame = true;
    const win = dvui.currentWindow();
    const content = contentView(win) orelse return;
    if (player_view != null and !std.mem.eql(u8, player_path[0..player_path_len], path)) hidePlayer();
    if (player_view == null) {
        const u = m.url(a, path) catch return;
        const player = m.send(fn (Obj, Sel, Obj) callconv(.c) Obj)(m.cls("AVPlayer"), m.sel("playerWithURL:"), u);
        const view = m.get(m.get(m.cls("AVPlayerView"), "alloc"), "init");
        m.send(fn (Obj, Sel, isize) callconv(.c) void)(view, m.sel("setControlsStyle:"), 1); // inline
        m.set(view, "setPlayer:", player);
        m.setBool(view, "setWantsLayer:", true);
        const layer = m.get(view, "layer");
        m.send(fn (Obj, Sel, f64) callconv(.c) void)(layer, m.sel("setCornerRadius:"), 12);
        m.setBool(layer, "setMasksToBounds:", true);
        m.set(content, "addSubview:", view);
        player_view = view;
        player_path_len = @min(path.len, player_path.len);
        @memcpy(player_path[0..player_path_len], path[0..player_path_len]);
    }
    const bounds = m.send(fn (Obj, Sel) callconv(.c) NSRect)(content, m.sel("bounds"));
    const flipped = m.boolean(content, "isFlipped");
    const y: f64 = if (flipped) r.y else bounds.size.height - r.y - r.h;
    m.send(fn (Obj, Sel, NSRect) callconv(.c) void)(player_view, m.sel("setFrame:"), .{ .origin = .{ .x = r.x, .y = y }, .size = .{ .width = r.w, .height = r.h } });
}

pub fn hidePlayer() void {
    const view = player_view orelse return;
    if (m.get(view, "player")) |p| m.action(p, "pause");
    m.action(view, "removeFromSuperview");
    m.action(view, "release");
    player_view = null;
    player_path_len = 0;
}

pub fn beginFrame() void {
    shown_this_frame = false;
}

/// Si nadie lo ha colocado en este fotograma (se cambió de paso o de proyecto), se quita.
pub fn endFrame() void {
    if (!shown_this_frame) hidePlayer();
}

// MARK: - JPEG

extern "c" fn CGColorSpaceCreateWithName(Obj) Obj;
extern "c" var kCGColorSpaceSRGB: Obj;
extern "c" fn CGColorSpaceRelease(Obj) void;
extern "c" fn CGBitmapContextCreate(?*anyopaque, usize, usize, usize, usize, Obj, u32) Obj;
extern "c" fn CGBitmapContextCreateImage(Obj) Obj;
extern "c" fn CGContextRelease(Obj) void;
extern "c" fn CGImageRelease(Obj) void;
extern "c" fn CGImageDestinationCreateWithURL(Obj, Obj, usize, Obj) Obj;
extern "c" fn CGImageDestinationAddImage(Obj, Obj, Obj) void;
extern "c" fn CGImageDestinationFinalize(Obj) bool;
extern "c" fn CFRelease(Obj) void;

/// Guarda píxeles BGRA premultiplicados como JPEG.
pub fn writeJPEG(a: std.mem.Allocator, pixels: []u8, width: usize, height: usize, path: []const u8) !void {
    const pool = m.pool();
    defer m.action(pool, "drain");
    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse return error.ColorSpace;
    defer CGColorSpaceRelease(space);
    const ctx = CGBitmapContextCreate(pixels.ptr, width, height, 8, width * 4, space, (2 << 12) | 2) orelse return error.BitmapContext;
    defer CGContextRelease(ctx);
    const image = CGBitmapContextCreateImage(ctx) orelse return error.Image;
    defer CGImageRelease(image);
    const dest = CGImageDestinationCreateWithURL(try m.url(a, path), m.str("public.jpeg"), 1, null) orelse return error.Destination;
    defer CFRelease(dest);
    CGImageDestinationAddImage(dest, image, null);
    if (!CGImageDestinationFinalize(dest)) return error.WriteJPEG;
}
