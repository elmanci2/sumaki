//! Cierre ordenado con SIGTERM / SIGINT (pkill, apagado, Ctrl+C).
//! SDL solo anota la señal y la app, dormida esperando eventos, no se enteraba: seguía abierta
//! con la biblioteca en memoria y podía guardarla encima de cambios más nuevos.
//! El manejador escribe en una tubería; un hilo la lee y despierta la interfaz, que se cierra
//! guardando (deinit).
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");

var requested = std.atomic.Value(bool).init(false);
var pipe_fds: [2]std.posix.fd_t = .{ -1, -1 };
var window: ?*dvui.Window = null;

fn onSignal(_: c_int) callconv(.c) void {
    _ = std.posix.write(pipe_fds[1], "x") catch {};
}

fn watcher() void {
    var b: [1]u8 = undefined;
    _ = std.posix.read(pipe_fds[0], &b) catch return;
    requested.store(true, .release);
    if (window) |w| dvui.refresh(w, @src(), null);
}

pub fn setup(win: *dvui.Window) void {
    if (builtin.os.tag == .windows) return;
    window = win;
    pipe_fds = std.posix.pipe() catch return;
    const t = std.Thread.spawn(.{}, watcher, .{}) catch return;
    t.detach();
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

/// La interfaz debe cerrarse (se consulta al empezar cada fotograma).
pub fn quitRequested() bool {
    return requested.load(.acquire);
}
