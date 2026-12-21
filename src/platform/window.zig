//! Ajustes de la ventana nativa: en macOS la barra de título es transparente (los semáforos quedan
//! sobre el lienzo gris, como en la app Swift) y la franja superior de 36 pt arrastra la ventana.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");

const sdl = dvui.backend.c;

/// Alto de la franja arrastrable y zonas que no arrastran (botones de esa franja).
pub const title_bar_height: f32 = 36;
pub var no_drag: [4]dvui.Rect.Natural = undefined;
pub var no_drag_len: usize = 0;

/// Ancho que ocupan los semáforos (0 si la barra del sistema es normal).
pub var traffic_lights_inset: f32 = 0;

pub fn setup(win: *dvui.Window) void {
    const window: *sdl.SDL_Window = win.backend.impl.window;
    window_ptr = window;
    _ = sdl.SDL_SetWindowHitTest(window, hitTest, null);
    if (builtin.os.tag == .macos) macTransparentTitleBar(window);
}

fn hitTest(_: ?*sdl.SDL_Window, area: [*c]const sdl.SDL_Point, _: ?*anyopaque) callconv(.c) sdl.SDL_HitTestResult {
    const x: f32 = @floatFromInt(area.*.x);
    const y: f32 = @floatFromInt(area.*.y);
    if (y >= title_bar_height) return sdl.SDL_HITTEST_NORMAL;
    for (no_drag[0..no_drag_len]) |r| {
        if (r.contains(.{ .x = x, .y = y })) return sdl.SDL_HITTEST_NORMAL;
    }
    return sdl.SDL_HITTEST_DRAGGABLE;
}

// MARK: - macOS (runtime de Objective-C)

const id = ?*anyopaque;
const SEL = ?*anyopaque;
extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
extern "c" fn objc_msgSend() void;

fn send(comptime Fn: type) *const Fn {
    return @ptrCast(&objc_msgSend);
}

fn macTransparentTitleBar(window: *sdl.SDL_Window) void {
    const props = sdl.SDL_GetWindowProperties(window);
    const ns: id = sdl.SDL_GetPointerProperty(props, sdl.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null);
    if (ns == null) return;
    send(fn (id, SEL, bool) callconv(.c) void)(ns, sel_registerName("setTitlebarAppearsTransparent:"), true);
    send(fn (id, SEL, isize) callconv(.c) void)(ns, sel_registerName("setTitleVisibility:"), 1);
    const mask = send(fn (id, SEL) callconv(.c) usize)(ns, sel_registerName("styleMask"));
    send(fn (id, SEL, usize) callconv(.c) void)(ns, sel_registerName("setStyleMask:"), mask | (1 << 15));
    traffic_lights_inset = 84;
}

/// Marca una zona de la franja superior que no debe arrastrar la ventana (coordenadas naturales).
pub fn markNoDrag(r: dvui.Rect.Natural) void {
    if (no_drag_len < no_drag.len) {
        no_drag[no_drag_len] = r;
        no_drag_len += 1;
    }
}

var frames: u8 = 0;
var window_ptr: ?*sdl.SDL_Window = null;

pub fn beginFrame() void {
    no_drag_len = 0;
    // La ventana se crea oculta: se muestra cuando ya hay un frame dibujado con el estilo final.
    if (frames == 1) {
        if (window_ptr) |w| _ = sdl.SDL_ShowWindow(w);
    }
}

pub fn endFrame() void {
    if (frames < 2) {
        frames += 1;
        dvui.refresh(null, @src(), null);
    }
}
