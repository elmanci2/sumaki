//! Trabajo en segundo plano: hilos que hablan con la IA o con ElevenLabs y entregan sus resultados al
//! hilo de la interfaz (que es el único que toca la biblioteca). Cada tarea tiene un `Token` para
//! pausarla o detenerla: al pausar, la interfaz deja de esperarla al momento y su resultado se descarta.
const std = @import("std");
const dvui = @import("dvui");

/// Señal compartida entre la interfaz y un hilo (con recuento de referencias).
pub const Token = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),

    pub fn create() *Token {
        const t = gpa.create(Token) catch @panic("sin memoria");
        t.* = .{};
        return t;
    }

    pub fn retain(t: *Token) *Token {
        _ = t.refs.fetchAdd(1, .monotonic);
        return t;
    }

    pub fn release(t: *Token) void {
        if (t.refs.fetchSub(1, .acq_rel) == 1) gpa.destroy(t);
    }

    pub fn cancel(t: *Token) void {
        t.cancelled.store(true, .release);
    }

    pub fn isCancelled(t: *Token) bool {
        return t.cancelled.load(.acquire);
    }
};

const Msg = struct {
    apply: *const fn (*anyopaque) void,
    destroy: *const fn (*anyopaque) void,
    data: *anyopaque,
};

var gpa: std.mem.Allocator = std.heap.page_allocator;
var mutex: std.Thread.Mutex = .{};
var queue: std.ArrayList(Msg) = .empty;
var window: ?*dvui.Window = null;

pub fn init(alloc: std.mem.Allocator, win: *dvui.Window) void {
    gpa = alloc;
    window = win;
}

pub fn allocator() std.mem.Allocator {
    return gpa;
}

/// Entrega `value` al hilo de la interfaz: allí se llama `value.apply()` y luego `value.deinit()`.
/// T debe tener `fn apply(*T) void` y `fn deinit(*T) void`.
pub fn post(comptime T: type, value: T) void {
    const p = gpa.create(T) catch return;
    p.* = value;
    const W = struct {
        fn apply(d: *anyopaque) void {
            const x: *T = @ptrCast(@alignCast(d));
            x.apply();
        }
        fn destroy(d: *anyopaque) void {
            const x: *T = @ptrCast(@alignCast(d));
            x.deinit();
            gpa.destroy(x);
        }
    };
    mutex.lock();
    queue.append(gpa, .{ .apply = W.apply, .destroy = W.destroy, .data = p }) catch {
        mutex.unlock();
        W.destroy(p);
        return;
    };
    mutex.unlock();
    wake();
}

/// Despierta la interfaz desde otro hilo.
pub fn wake() void {
    if (window) |w| dvui.refresh(w, @src(), null);
}

/// Aplica en el hilo de la interfaz lo que han entregado los hilos (una vez por fotograma).
pub fn drain() void {
    mutex.lock();
    const items = queue.toOwnedSlice(gpa) catch {
        mutex.unlock();
        return;
    };
    mutex.unlock();
    defer gpa.free(items);
    for (items) |m| {
        m.apply(m.data);
        m.destroy(m.data);
    }
}

/// Lanza `func(args…)` en un hilo nuevo.
pub fn spawn(comptime func: anytype, args: anytype) void {
    const th = std.Thread.spawn(.{ .stack_size = 8 << 20 }, func, args) catch |e| {
        std.log.err("no se pudo crear el hilo: {}", .{e});
        return;
    };
    th.detach();
}

/// Copia de una cadena en la memoria general (para pasarla entre hilos).
pub fn dupe(s: []const u8) []u8 {
    return gpa.dupe(u8, s) catch &.{};
}
