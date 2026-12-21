//! Mensajería Objective-C para los servicios nativos de macOS.
const std = @import("std");
pub const Obj = ?*anyopaque;
pub const Sel = ?*anyopaque;
extern "c" fn objc_getClass([*:0]const u8) Obj;
extern "c" fn sel_registerName([*:0]const u8) Sel;
extern "c" fn objc_msgSend() void;
pub fn send(comptime F: type) *const F {
    return @ptrCast(&objc_msgSend);
}
pub fn cls(name: [*:0]const u8) Obj {
    return objc_getClass(name);
}
pub fn sel(name: [*:0]const u8) Sel {
    return sel_registerName(name);
}
pub fn get(obj: Obj, name: [*:0]const u8) Obj {
    return send(fn (Obj, Sel) callconv(.c) Obj)(obj, sel(name));
}
pub fn action(obj: Obj, name: [*:0]const u8) void {
    send(fn (Obj, Sel) callconv(.c) void)(obj, sel(name));
}
pub fn boolean(obj: Obj, name: [*:0]const u8) bool {
    return send(fn (Obj, Sel) callconv(.c) bool)(obj, sel(name));
}
pub fn integer(obj: Obj, name: [*:0]const u8) isize {
    return send(fn (Obj, Sel) callconv(.c) isize)(obj, sel(name));
}
pub fn set(obj: Obj, name: [*:0]const u8, value: Obj) void {
    send(fn (Obj, Sel, Obj) callconv(.c) void)(obj, sel(name), value);
}
pub fn setBool(obj: Obj, name: [*:0]const u8, value: bool) void {
    send(fn (Obj, Sel, bool) callconv(.c) void)(obj, sel(name), value);
}
pub fn str(value: [*:0]const u8) Obj {
    return send(fn (Obj, Sel, [*:0]const u8) callconv(.c) Obj)(cls("NSString"), sel("stringWithUTF8String:"), value);
}
pub fn utf8(value: Obj) []const u8 {
    const p = send(fn (Obj, Sel) callconv(.c) ?[*:0]const u8)(value, sel("UTF8String")) orelse return "";
    return std.mem.span(p);
}
pub fn number(value: i64) Obj {
    return send(fn (Obj, Sel, i64) callconv(.c) Obj)(cls("NSNumber"), sel("numberWithLongLong:"), value);
}
pub fn dict(keys: []const Obj, values: []const Obj) Obj {
    return send(fn (Obj, Sel, [*]const Obj, [*]const Obj, usize) callconv(.c) Obj)(cls("NSDictionary"), sel("dictionaryWithObjects:forKeys:count:"), values.ptr, keys.ptr, keys.len);
}
pub fn url(a: std.mem.Allocator, path: []const u8) !Obj {
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    return send(fn (Obj, Sel, Obj) callconv(.c) Obj)(cls("NSURL"), sel("fileURLWithPath:"), str(z));
}
pub fn pool() Obj {
    return get(cls("NSAutoreleasePool"), "new");
}

/// Bloque de finalización: la API puede copiarlo; el estado vive hasta que termina.
pub const Completion = struct {
    done: std.atomic.Value(bool) = .init(false),
    const Descriptor = extern struct { reserved: usize = 0, size: usize = @sizeOf(Block) };
    const descriptor: Descriptor = .{};
    extern "c" var _NSConcreteStackBlock: anyopaque;
    pub const Block = extern struct {
        isa: *anyopaque = &_NSConcreteStackBlock,
        flags: i32 = 0,
        reserved: i32 = 0,
        invoke: *const fn (*Block) callconv(.c) void = callback,
        descriptor: *const Descriptor = &descriptor,
        context: *Completion,
        fn callback(b: *Block) callconv(.c) void {
            b.context.done.store(true, .release);
        }
    };
    pub fn block(self: *Completion) Block {
        return .{ .context = self };
    }
};
