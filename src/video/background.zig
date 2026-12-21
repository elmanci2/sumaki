//! Puente directo desde Zig a CoreImage/CoreGraphics: mismo fondo y barras que Swift.
const std = @import("std");
const visualizer = @import("visualizer.zig");
const Style = visualizer.Style;
const Obj = ?*anyopaque;
const Sel = ?*anyopaque;
extern "c" fn objc_getClass([*:0]const u8) Obj;
extern "c" fn sel_registerName([*:0]const u8) Sel;
extern "c" fn objc_msgSend() void;
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };
const Transform = extern struct { a: f64, b: f64, c: f64, d: f64, tx: f64, ty: f64 };
extern "c" fn CGColorSpaceCreateWithName(Obj) Obj;
extern "c" var kCGColorSpaceSRGB: Obj;
extern "c" var kCIImageApplyOrientationProperty: Obj;
extern "c" fn CGColorSpaceRelease(Obj) void;
extern "c" fn CGBitmapContextCreate(?*anyopaque, usize, usize, usize, usize, Obj, u32) Obj;
extern "c" fn CGContextRelease(Obj) void;
extern "c" fn CGContextDrawImage(Obj, Rect, Obj) void;
extern "c" fn CGImageRelease(Obj) void;
extern "c" fn CGPathCreateMutable() Obj;
extern "c" fn CGPathAddRoundedRect(Obj, ?*const Transform, Rect, f64, f64) void;
extern "c" fn CGPathRelease(Obj) void;
extern "c" fn CGContextSetRGBFillColor(Obj, f64, f64, f64, f64) void;
extern "c" fn CGContextAddPath(Obj, Obj) void;
extern "c" fn CGContextFillPath(Obj) void;

fn send(comptime F: type) *const F {
    return @ptrCast(&objc_msgSend);
}
fn sel(name: [*:0]const u8) Sel {
    return sel_registerName(name);
}
fn str(value: [*:0]const u8) Obj {
    return send(fn (Obj, Sel, [*:0]const u8) callconv(.c) Obj)(objc_getClass("NSString"), sel("stringWithUTF8String:"), value);
}
fn dictionary(keys: []const Obj, values: []const Obj) Obj {
    return send(fn (Obj, Sel, [*]const Obj, [*]const Obj, usize) callconv(.c) Obj)(objc_getClass("NSDictionary"), sel("dictionaryWithObjects:forKeys:count:"), values.ptr, keys.ptr, keys.len);
}
fn transformed(image: Obj, transform: Transform) Obj {
    return send(fn (Obj, Sel, Transform) callconv(.c) Obj)(image, sel("imageByApplyingTransform:"), transform);
}
fn extent(image: Obj) Rect {
    return send(fn (Obj, Sel) callconv(.c) Rect)(image, sel("extent"));
}
fn vector(x: f64, y: f64, z: f64) Obj {
    return send(fn (Obj, Sel, f64, f64, f64, f64) callconv(.c) Obj)(objc_getClass("CIVector"), sel("vectorWithX:Y:Z:W:"), x, y, z, 0);
}
fn bounds(style: Style) Rect {
    return .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(style.width), .height = @floatFromInt(style.height) } };
}

pub const Image = struct {
    allocator: std.mem.Allocator,
    style: Style,
    /// BGRA premultiplicado, como el búfer de AVAssetWriter del original.
    pixels: []u8,
    pub fn deinit(image: *Image) void {
        image.allocator.free(image.pixels);
    }
};

fn context(pixels: []u8, style: Style) !Obj {
    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse return error.ColorSpace;
    defer CGColorSpaceRelease(space);
    // byteOrder32Little | premultipliedFirst = BGRA.
    return CGBitmapContextCreate(pixels.ptr, style.width, style.height, 8, @as(usize, style.width) * 4, space, (2 << 12) | 2) orelse error.BitmapContext;
}

pub fn load(a: std.mem.Allocator, bytes: []const u8, style: Style) !Image {
    if (style.width == 0 or style.height == 0) return error.InvalidSize;
    const pool = send(fn (Obj, Sel) callconv(.c) Obj)(objc_getClass("NSAutoreleasePool"), sel("new"));
    defer send(fn (Obj, Sel) callconv(.c) void)(pool, sel("drain"));
    const data = send(fn (Obj, Sel, [*]const u8, usize) callconv(.c) Obj)(objc_getClass("NSData"), sel("dataWithBytes:length:"), bytes.ptr, bytes.len);
    const yes = send(fn (Obj, Sel, bool) callconv(.c) Obj)(objc_getClass("NSNumber"), sel("numberWithBool:"), true);
    var image = send(fn (Obj, Sel, Obj, Obj) callconv(.c) Obj)(objc_getClass("CIImage"), sel("imageWithData:options:"), data, dictionary(&.{kCIImageApplyOrientationProperty}, &.{yes}));
    if (image == null) return error.InvalidImage;
    const original = extent(image);
    if (original.size.width <= 0 or original.size.height <= 0) return error.InvalidImage;
    const rect = bounds(style);
    const scale = @max(rect.size.width / original.size.width, rect.size.height / original.size.height);
    image = transformed(image, .{ .a = scale, .b = 0, .c = 0, .d = scale, .tx = 0, .ty = 0 });
    const scaled = extent(image);
    image = transformed(image, .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = (rect.size.width - scaled.size.width) / 2 - scaled.origin.x, .ty = (rect.size.height - scaled.size.height) / 2 - scaled.origin.y });
    image = send(fn (Obj, Sel) callconv(.c) Obj)(image, sel("imageByClampingToExtent"));
    image = send(fn (Obj, Sel, f64) callconv(.c) Obj)(image, sel("imageByApplyingGaussianBlurWithSigma:"), style.blur);
    const keep = 1 - style.dim;
    const params = dictionary(&.{ str("inputRVector"), str("inputGVector"), str("inputBVector") }, &.{ vector(keep, 0, 0), vector(0, keep, 0), vector(0, 0, keep) });
    image = send(fn (Obj, Sel, Obj, Obj) callconv(.c) Obj)(image, sel("imageByApplyingFilter:withInputParameters:"), str("CIColorMatrix"), params);
    image = send(fn (Obj, Sel, Rect) callconv(.c) Obj)(image, sel("imageByCroppingToRect:"), rect);
    const ci = send(fn (Obj, Sel, Obj) callconv(.c) Obj)(objc_getClass("CIContext"), sel("contextWithOptions:"), null);
    const cg = send(fn (Obj, Sel, Obj, Rect) callconv(.c) Obj)(ci, sel("createCGImage:fromRect:"), image, rect) orelse return error.InvalidImage;
    defer CGImageRelease(cg);
    const pixels = try a.alloc(u8, try std.math.mul(usize, try std.math.mul(usize, style.width, style.height), 4));
    errdefer a.free(pixels);
    @memset(pixels, 0);
    const ctx = try context(pixels, style);
    defer CGContextRelease(ctx);
    CGContextDrawImage(ctx, rect, cg);
    return .{ .allocator = a, .style = style, .pixels = pixels };
}

/// Copia el fondo y dibuja las cápsulas blancas con antialiasing nativo de CoreGraphics.
pub fn frame(a: std.mem.Allocator, background: Image, bands: []const f32) !Image {
    const pixels = try a.dupe(u8, background.pixels);
    errdefer a.free(pixels);
    const ctx = try context(pixels, background.style);
    defer CGContextRelease(ctx);
    const path = CGPathCreateMutable() orelse return error.Path;
    defer CGPathRelease(path);
    for (0..bands.len * 2) |i| {
        const b = visualizer.bar(background.style, bands, i);
        CGPathAddRoundedRect(path, null, .{ .origin = .{ .x = b.x, .y = b.y }, .size = .{ .width = b.width, .height = b.height } }, b.radius, b.radius);
    }
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 0.95);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    return .{ .allocator = a, .style = background.style, .pixels = pixels };
}
